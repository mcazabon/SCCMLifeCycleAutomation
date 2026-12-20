/*
    Reset-ToBaseline.sql
    Empties every SCCM Lifecycle Automation table in ConfigMgrHousekeeping so the lifecycle
    starts greenfield: no runs, objects, findings, lifecycle events, archives, stage process
    runs, test results or rules. hk.StageTransition is restored to the baseline lifecycle:
    Discovered -> UnderReview -> Archived -> Deleted, with Excluded reachable from the first
    three stages and Excluded -> Discovered. Identity columns restart at 1.

    The schema, views, procedures and security are not changed. Touches no other database.

    DESTRUCTIVE: all reporting history is deleted. Take a backup first if it may be needed.

    Recommended:
        .\Deploy-ReportingDatabase.ps1 -ResetToBaseline
    which confirms, runs this script, then redeploys 000-050 (re-seeding hk.RuleDefinition).

    Standalone (SSMS / sqlcmd): run this line in the same session, before this script,
        EXEC sys.sp_set_session_context @key = N'hk.ConfirmReset', @value = N'RESET ConfigMgrHousekeeping';
    then run 050_seed_rules.sql to re-seed the discovery rules. The next collector Discover
    run brings objects back in at the Discovered stage.
*/
SET NOCOUNT ON;
USE [ConfigMgrHousekeeping];
GO

SET XACT_ABORT ON;

IF CAST(SESSION_CONTEXT(N'hk.ConfirmReset') AS nvarchar(100)) IS NULL
   OR CAST(SESSION_CONTEXT(N'hk.ConfirmReset') AS nvarchar(100)) <> N'RESET ConfigMgrHousekeeping'
    THROW 50010, N'Reset not confirmed. Run EXEC sys.sp_set_session_context @key = N''hk.ConfirmReset'', @value = N''RESET ConfigMgrHousekeeping''; in this session first.', 1;

BEGIN TRANSACTION;

DECLARE @counts TABLE (TableName sysname NOT NULL, RowsDeleted bigint NOT NULL);

-- Children first: foreign keys prevent TRUNCATE, so DELETE in dependency order.
DELETE FROM hk.DiscoveryFinding;  INSERT @counts VALUES (N'hk.DiscoveryFinding', @@ROWCOUNT);
DELETE FROM hk.RuleRunResult;     INSERT @counts VALUES (N'hk.RuleRunResult', @@ROWCOUNT);
DELETE FROM hk.LifecycleEvent;    INSERT @counts VALUES (N'hk.LifecycleEvent', @@ROWCOUNT);
DELETE FROM hk.ArchiveRecord;     INSERT @counts VALUES (N'hk.ArchiveRecord', @@ROWCOUNT);
DELETE FROM hk.StageProcessRun;   INSERT @counts VALUES (N'hk.StageProcessRun', @@ROWCOUNT);
DELETE FROM hk.ManagedObject;     INSERT @counts VALUES (N'hk.ManagedObject', @@ROWCOUNT);
DELETE FROM hk.CollectionRun;     INSERT @counts VALUES (N'hk.CollectionRun', @@ROWCOUNT);
DELETE FROM hk.ScriptTestResult;  INSERT @counts VALUES (N'hk.ScriptTestResult', @@ROWCOUNT);
DELETE FROM hk.RuleDefinition;    INSERT @counts VALUES (N'hk.RuleDefinition', @@ROWCOUNT);

-- Restart identities at 1. RESEED 0 only on tables that have issued a value; on a table that
-- never had rows the next value would otherwise be 0.
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'hk.CollectionRun') AND last_value IS NOT NULL)
    DBCC CHECKIDENT (N'hk.CollectionRun', RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'hk.RuleDefinition') AND last_value IS NOT NULL)
    DBCC CHECKIDENT (N'hk.RuleDefinition', RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'hk.DiscoveryFinding') AND last_value IS NOT NULL)
    DBCC CHECKIDENT (N'hk.DiscoveryFinding', RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'hk.LifecycleEvent') AND last_value IS NOT NULL)
    DBCC CHECKIDENT (N'hk.LifecycleEvent', RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'hk.ArchiveRecord') AND last_value IS NOT NULL)
    DBCC CHECKIDENT (N'hk.ArchiveRecord', RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'hk.ScriptTestResult') AND last_value IS NOT NULL)
    DBCC CHECKIDENT (N'hk.ScriptTestResult', RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'hk.StageProcessRun') AND last_value IS NOT NULL)
    DBCC CHECKIDENT (N'hk.StageProcessRun', RESEED, 0) WITH NO_INFOMSGS;

-- Baseline lifecycle stages (same rows as 010_tables.sql).
MERGE hk.StageTransition AS t
USING (VALUES
    (N'Discovered',  N'UnderReview'),
    (N'UnderReview', N'Archived'),
    (N'Archived',    N'Deleted'),
    (N'Discovered',  N'Excluded'),
    (N'UnderReview', N'Excluded'),
    (N'Archived',    N'Excluded'),
    (N'Excluded',    N'Discovered')
) AS s (FromStage, ToStage)
ON t.FromStage = s.FromStage AND t.ToStage = s.ToStage
WHEN NOT MATCHED BY TARGET THEN INSERT (FromStage, ToStage) VALUES (s.FromStage, s.ToStage)
WHEN NOT MATCHED BY SOURCE THEN DELETE;

COMMIT TRANSACTION;

EXEC sys.sp_set_session_context @key = N'hk.ConfirmReset', @value = NULL;

DECLARE @report nvarchar(max) = N'';
SELECT @report += N'  ' + TableName + N': ' + CAST(RowsDeleted AS nvarchar(20)) + N' row(s) deleted' + NCHAR(10)
FROM @counts;
DECLARE @transitions int = (SELECT COUNT(*) FROM hk.StageTransition);
PRINT N'ConfigMgrHousekeeping reset to baseline.' + NCHAR(10) + @report
    + N'  hk.StageTransition: ' + CAST(@transitions AS nvarchar(10)) + N' baseline transition(s)' + NCHAR(10)
    + N'Run 050_seed_rules.sql (or Deploy-ReportingDatabase.ps1) to re-seed the discovery rules.';
GO
