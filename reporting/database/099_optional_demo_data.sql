/*
    099_optional_demo_data.sql   ***  NOT applied by default  ***
    Adds clearly-labelled demo objects (ObjectId prefix 'DEMO-', run SourceServer 'DEMO')
    so the website can be shown with every lifecycle stage populated.
    Apply only with:  .\Deploy-ReportingDatabase.ps1 -IncludeDemoData
    Remove with:      sqlcmd -S reporting-sql.example\INSTANCE -E -C -v DemoAction=remove -i 099_optional_demo_data.sql
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
USE [ConfigMgrHousekeeping];
GO

-- Always remove previous demo rows first (idempotent).
DELETE f FROM hk.DiscoveryFinding f WHERE f.ObjectKey LIKE N'%:DEMO-%';
DELETE r FROM hk.RuleRunResult r JOIN hk.CollectionRun c ON c.RunId = r.RunId WHERE c.SourceServer = N'DEMO';
DELETE f FROM hk.DiscoveryFinding f JOIN hk.CollectionRun c ON c.RunId = f.RunId WHERE c.SourceServer = N'DEMO';
DELETE s FROM hk.StageProcessRun s JOIN hk.CollectionRun c ON c.RunId = s.CollectionRunId WHERE c.SourceServer = N'DEMO';
DELETE FROM hk.CollectionRun WHERE SourceServer = N'DEMO';
DELETE FROM hk.ArchiveRecord  WHERE ObjectKey LIKE N'%:DEMO-%';
DELETE FROM hk.LifecycleEvent WHERE ObjectKey LIKE N'%:DEMO-%';
DELETE FROM hk.ManagedObject  WHERE ObjectKey LIKE N'%:DEMO-%';
GO

IF N'$(DemoAction)' = N'remove'
BEGIN
    PRINT 'Demo data removed.';
    SET NOEXEC ON;
END
GO

DECLARE @RunId int;
EXEC hk.usp_StartRun @SiteCode = N'CAS', @SourceServer = N'DEMO', @RunId = @RunId OUTPUT;

DECLARE @o TABLE (ObjectType nvarchar(50), ObjectId nvarchar(100), ObjectName nvarchar(400), ContentSource nvarchar(1000), SizeBytes bigint, Rule nvarchar(200), Target nvarchar(20));
INSERT @o VALUES
 (N'Package',       N'DEMO-PKG1', N'[DEMO] Adobe Reader 9',          N'\\demo\src$\Adobe\Reader9', 524288000, N'Standard Packages not deployed or referenced in a Task Sequence', N'Discovered'),
 (N'Package',       N'DEMO-PKG2', N'[DEMO] Java 6 Update 45',        N'\\demo\src$\Java\6u45',     157286400, N'Standard Packages not deployed or referenced in a Task Sequence', N'UnderReview'),
 (N'DriverPackage', N'DEMO-DRV1', N'[DEMO] HP EliteBook 840 G1 Win7', N'\\demo\src$\Drivers\840G1', 1073741824, N'Driver Packages not referenced in a Task Sequence', N'Archived'),
 (N'BootImage',     N'DEMO-BOOT', N'[DEMO] Boot image x86 (legacy)', N'\\demo\src$\Boot\x86',      314572800, N'Boot images not referenced by a Task Sequence', N'Deleted'),
 (N'Collection',    N'DEMO-COL1', N'[DEMO] Pilot - Windows XP',      NULL, NULL, N'Collections with 0 members', N'Excluded');

DECLARE @t nvarchar(50), @id nvarchar(100), @n nvarchar(400), @cs nvarchar(1000), @sz bigint, @rule nvarchar(200), @target nvarchar(20), @key nvarchar(200);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT * FROM @o;
OPEN c;
FETCH NEXT FROM c INTO @t, @id, @n, @cs, @sz, @rule, @target;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @key = @t + N':' + @id;
    EXEC hk.usp_UpsertDiscoveredObject @ObjectType = @t, @ObjectId = @id, @ObjectName = @n, @SiteCode = N'CAS',
         @ContentSource = @cs, @SizeBytes = @sz, @Actor = N'demo-data', @RuleName = @rule;
    INSERT hk.DiscoveryFinding (RunId, RuleId, ObjectKey, DetailsJson)
    SELECT @RunId, RuleId, @key, N'{"demo":true}' FROM hk.RuleDefinition WHERE RuleName = @rule;

    IF @target IN (N'UnderReview', N'Archived', N'Deleted')
        EXEC hk.usp_TransitionStage @key, N'UnderReview', N'demo-data', N'Review', N'Demo review';
    IF @target IN (N'Archived', N'Deleted')
        EXEC hk.usp_TransitionStage @key, N'Archived', N'demo-data', N'Archive', N'Demo archive';
    IF @target = N'Deleted'
        EXEC hk.usp_TransitionStage @key, N'Deleted', N'collector-reconciliation', N'Deletion', N'Demo deletion';
    IF @target = N'Excluded'
        EXEC hk.usp_TransitionStage @key, N'Excluded', N'demo-data', N'Manual', N'Demo exclusion';
    FETCH NEXT FROM c INTO @t, @id, @n, @cs, @sz, @rule, @target;
END
CLOSE c; DEALLOCATE c;

EXEC hk.usp_CompleteRun @RunId, N'Succeeded', 0, 0, N'DEMO data run (099_optional_demo_data.sql)';
PRINT 'Demo data applied.';
GO

SET NOEXEC OFF;
GO
