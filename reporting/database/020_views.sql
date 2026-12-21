/*
    020_views.sql
    Read-side contract for the website (see CONTRACT.md). Idempotent (CREATE OR ALTER).
*/
SET NOCOUNT ON;
USE [ConfigMgrHousekeeping];
GO

/* ---------------------------------------------------------------------------
   Helper (additive): latest run in which each rule succeeded.
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_RuleLatestSuccess
AS
SELECT x.RuleId, x.RunId, x.CompletedUtc
FROM (
    SELECT rr.RuleId, rr.RunId, rr.CompletedUtc,
           ROW_NUMBER() OVER (PARTITION BY rr.RuleId ORDER BY rr.RunId DESC) AS rn
    FROM hk.RuleRunResult rr
    WHERE rr.Status = N'Succeeded'
) x
WHERE x.rn = 1;
GO

/* ---------------------------------------------------------------------------
   Helper (additive): findings produced by each rule's latest successful run.
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_CurrentFinding
AS
SELECT f.FindingId, f.RunId, f.RuleId, f.ObjectKey, f.FoundUtc, f.DetailsJson
FROM hk.DiscoveryFinding f
JOIN hk.vw_RuleLatestSuccess ls ON ls.RuleId = f.RuleId AND ls.RunId = f.RunId;
GO

/* ---------------------------------------------------------------------------
   hk.vw_LifecycleSummary
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_LifecycleSummary
AS
SELECT
    m.LifecycleStage,
    m.ObjectType,
    CAST(COUNT(*) AS int)                          AS ObjectCount,
    CAST(ISNULL(SUM(m.SizeBytes), 0) AS bigint)    AS TotalSizeBytes,
    CAST(SUM(CASE WHEN m.IsProtected = 1 THEN 1 ELSE 0 END) AS int) AS ProtectedCount
FROM hk.ManagedObject m
GROUP BY m.LifecycleStage, m.ObjectType;
GO

/* ---------------------------------------------------------------------------
   hk.vw_ObjectCurrentState
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_ObjectCurrentState
AS
SELECT
    m.ObjectKey,
    m.ObjectType,
    m.ObjectId,
    m.ObjectName,
    m.SiteCode,
    m.ContentSource,
    m.SizeBytes,
    m.FirstDiscoveredUtc,
    m.LastSeenUtc,
    m.LifecycleStage,
    m.StageChangedUtc,
    CAST(CASE WHEN m.LifecycleStage IN (N'Deleted', N'Excluded') THEN 0
              ELSE ISNULL(cf.OpenFindingCount, 0) END AS int)       AS OpenFindingCount,
    rn.RuleNames,
    la.LastArchivedUtc,
    CAST(CASE WHEN m.LifecycleStage <> N'Deleted'
               AND lr.StartedUtc IS NOT NULL
               AND m.LastSeenUtc < lr.StartedUtc THEN 1 ELSE 0 END AS bit) AS IsMissingFromSource,
    m.IsProtected,
    m.ProtectionNote,
    m.ProtectionCheckedUtc,
    m.FolderPath
FROM hk.ManagedObject m
OUTER APPLY (
    SELECT COUNT(DISTINCT c.RuleId) AS OpenFindingCount
    FROM hk.vw_CurrentFinding c
    WHERE c.ObjectKey = m.ObjectKey
) cf
OUTER APPLY (
    -- Rules that flagged the object in the most recent run in which it was found.
    SELECT STRING_AGG(CAST(d.RuleName AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY d.RuleName) AS RuleNames
    FROM (
        SELECT DISTINCT r.RuleName
        FROM hk.DiscoveryFinding f
        JOIN hk.RuleDefinition r ON r.RuleId = f.RuleId
        WHERE f.ObjectKey = m.ObjectKey
          AND f.RunId = (SELECT MAX(f2.RunId) FROM hk.DiscoveryFinding f2 WHERE f2.ObjectKey = m.ObjectKey)
    ) d
) rn
OUTER APPLY (
    SELECT MAX(a.ArchivedUtc) AS LastArchivedUtc
    FROM hk.ArchiveRecord a
    WHERE a.ObjectKey = m.ObjectKey
) la
OUTER APPLY (
    SELECT MAX(r.StartedUtc) AS StartedUtc
    FROM hk.CollectionRun r
    WHERE r.Status = N'Succeeded'
) lr;
GO

/* ---------------------------------------------------------------------------
   hk.vw_RunHistory
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_RunHistory
AS
SELECT
    r.RunId,
    r.SiteCode,
    r.SourceServer,
    r.StartedUtc,
    r.CompletedUtc,
    CASE WHEN r.CompletedUtc IS NULL THEN NULL
         ELSE DATEDIFF(second, r.StartedUtc, r.CompletedUtc) END AS DurationSeconds,
    r.Status,
    r.RulesSucceeded,
    r.RulesFailed,
    CAST(ISNULL(fc.FindingCount, 0) AS int) AS FindingCount,
    r.Notes
FROM hk.CollectionRun r
OUTER APPLY (
    SELECT COUNT(*) AS FindingCount FROM hk.DiscoveryFinding f WHERE f.RunId = r.RunId
) fc;
GO

/* ---------------------------------------------------------------------------
   hk.vw_LifecycleTimeline  (daily transition counts)
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_LifecycleTimeline
AS
SELECT
    CAST(e.EventUtc AS date) AS EventDate,
    e.ToStage,
    CAST(COUNT(*) AS int)    AS EventCount
FROM hk.LifecycleEvent e
GROUP BY CAST(e.EventUtc AS date), e.ToStage;
GO

/* ---------------------------------------------------------------------------
   hk.vw_RuleFindings
   OpenFindingCount = objects found by the rule's latest successful run whose
   stage is not Deleted/Excluded. LastRunUtc/LastRunStatus = latest attempt.
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_RuleFindings
AS
SELECT
    r.RuleId,
    r.RuleName,
    r.ObjectType,
    r.Category,
    r.IsEnabled,
    CAST(ISNULL(o.OpenFindingCount, 0) AS int) AS OpenFindingCount,
    lr.CompletedUtc  AS LastRunUtc,
    lr.Status        AS LastRunStatus,
    lr.RunId         AS LastRunId,
    lr.ObjectCount   AS LastObjectCount,
    lr.ErrorMessage  AS LastErrorMessage,
    r.SqlFileName,
    r.Description
FROM hk.RuleDefinition r
OUTER APPLY (
    SELECT COUNT(DISTINCT c.ObjectKey) AS OpenFindingCount
    FROM hk.vw_CurrentFinding c
    JOIN hk.ManagedObject m ON m.ObjectKey = c.ObjectKey
    WHERE c.RuleId = r.RuleId
      AND m.LifecycleStage NOT IN (N'Deleted', N'Excluded')
) o
OUTER APPLY (
    SELECT TOP (1) rr.RunId, rr.CompletedUtc, rr.Status, rr.ObjectCount, rr.ErrorMessage
    FROM hk.RuleRunResult rr
    WHERE rr.RuleId = r.RuleId
    ORDER BY rr.RunId DESC
) lr;
GO

/* ---------------------------------------------------------------------------
   hk.vw_ObjectHistory
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_ObjectHistory
AS
SELECT
    e.ObjectKey,
    e.EventId,
    e.EventUtc,
    e.FromStage,
    e.ToStage,
    e.Actor,
    e.Source,
    e.Notes,
    m.FolderPath
FROM hk.LifecycleEvent e
LEFT JOIN hk.ManagedObject m ON m.ObjectKey = e.ObjectKey;
GO

/* ---------------------------------------------------------------------------
   hk.vw_ScriptTestSummary  (latest import batch only)
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_ScriptTestSummary
AS
SELECT
    t.ScriptName,
    t.Category,
    SUM(CASE WHEN t.Outcome = N'Passed'  THEN 1 ELSE 0 END) AS Passed,
    SUM(CASE WHEN t.Outcome = N'Failed'  THEN 1 ELSE 0 END) AS Failed,
    SUM(CASE WHEN t.Outcome = N'Skipped' THEN 1 ELSE 0 END) AS Skipped,
    MAX(t.ExecutedUtc) AS LastExecutedUtc,
    MAX(t.ImportBatchUtc) AS ImportBatchUtc
FROM hk.ScriptTestResult t
WHERE t.ImportBatchUtc = (SELECT MAX(b.ImportBatchUtc) FROM hk.ScriptTestResult b)
GROUP BY t.ScriptName, t.Category;
GO

/* ---------------------------------------------------------------------------
   Additive: per-run rule results (for run drill-down pages).
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_RuleRunResult
AS
SELECT
    rr.RunId,
    rr.RuleId,
    r.RuleName,
    r.ObjectType,
    rr.Status,
    rr.RawRowCount,
    rr.ObjectCount,
    rr.DurationMs,
    rr.ErrorMessage,
    rr.CompletedUtc
FROM hk.RuleRunResult rr
JOIN hk.RuleDefinition r ON r.RuleId = rr.RuleId;
GO

/* ---------------------------------------------------------------------------
   Additive: archive records (metadata snapshots).
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_ArchiveRecord
AS
SELECT a.ArchiveId, a.ObjectKey, a.ArchivedUtc, a.ArchivedBy, a.ContentSourcePath, a.MetadataJson, m.FolderPath
FROM hk.ArchiveRecord a
LEFT JOIN hk.ManagedObject m ON m.ObjectKey = a.ObjectKey;
GO

/* ---------------------------------------------------------------------------
   Additive: lifecycle stage process runs (Work Queue).
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_StageProcessRun
AS
SELECT
    s.StageRunId,
    s.Stage,
    s.ProcessName,
    s.CollectionRunId,
    s.StartedUtc,
    s.CompletedUtc,
    DATEDIFF(second, s.StartedUtc, s.CompletedUtc) AS DurationSeconds,
    s.Status,
    s.Actor,
    s.ObjectsProcessed,
    s.ObjectsFailed,
    s.Notes
FROM hk.StageProcessRun s;
GO

/* ---------------------------------------------------------------------------
   Additive: findings with rule names (object drill-down).
--------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hk.vw_ObjectFindings
AS
SELECT f.FindingId, f.RunId, f.RuleId, r.RuleName, f.ObjectKey, f.FoundUtc, f.DetailsJson,
       CAST(CASE WHEN c.FindingId IS NULL THEN 0 ELSE 1 END AS bit) AS IsCurrent
FROM hk.DiscoveryFinding f
JOIN hk.RuleDefinition r ON r.RuleId = f.RuleId
LEFT JOIN hk.vw_CurrentFinding c ON c.FindingId = f.FindingId;
GO
