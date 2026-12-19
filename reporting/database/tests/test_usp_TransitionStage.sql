/*
    tests\test_usp_TransitionStage.sql
    Verifies hk.usp_TransitionStage: valid transitions succeed (with ArchiveRecord on
    Archived) and invalid transitions are rejected with error 50001 without side effects.
    Uses dedicated test rows (ObjectId prefix '__HKTEST_') that are removed before and
    after the run. Fails (THROW 50999) on the first broken expectation.

    Run: sqlcmd -S reporting-sql.example\INSTANCE -E -C -b -I -i tests\test_usp_TransitionStage.sql
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;
USE [ConfigMgrHousekeeping];
GO

CREATE OR ALTER PROCEDURE #cleanup AS
BEGIN
    DELETE a FROM hk.ArchiveRecord a  WHERE a.ObjectKey LIKE N'Package:[_][_]HKTEST[_]%';
    DELETE e FROM hk.LifecycleEvent e WHERE e.ObjectKey LIKE N'Package:[_][_]HKTEST[_]%';
    DELETE m FROM hk.ManagedObject m  WHERE m.ObjectKey LIKE N'Package:[_][_]HKTEST[_]%';
END
GO

-- Expect a call to fail with @Expected error number; verifies stage and event count unchanged.
CREATE OR ALTER PROCEDURE #expect_error
    @Key nvarchar(200), @ToStage nvarchar(20), @Source nvarchar(20), @Expected int, @Label nvarchar(200)
AS
BEGIN
    DECLARE @stageBefore nvarchar(20) = (SELECT LifecycleStage FROM hk.ManagedObject WHERE ObjectKey = @Key);
    DECLARE @eventsBefore int = (SELECT COUNT(*) FROM hk.LifecycleEvent WHERE ObjectKey = @Key);
    DECLARE @archBefore int = (SELECT COUNT(*) FROM hk.ArchiveRecord WHERE ObjectKey = @Key);
    DECLARE @err int = 0, @msg nvarchar(2048);
    BEGIN TRY
        EXEC hk.usp_TransitionStage @ObjectKey = @Key, @ToStage = @ToStage, @Actor = N'sql-test', @Source = @Source;
    END TRY
    BEGIN CATCH
        SELECT @err = ERROR_NUMBER(), @msg = ERROR_MESSAGE();
    END CATCH
    IF @err <> @Expected
    BEGIN
        SET @msg = CONCAT(N'FAIL ', @Label, N': expected error ', @Expected, N', got ', @err, N' ', @msg);
        THROW 50999, @msg, 1;
    END
    IF ISNULL((SELECT LifecycleStage FROM hk.ManagedObject WHERE ObjectKey = @Key), N'') <> ISNULL(@stageBefore, N'')
       OR (SELECT COUNT(*) FROM hk.LifecycleEvent WHERE ObjectKey = @Key) <> @eventsBefore
       OR (SELECT COUNT(*) FROM hk.ArchiveRecord WHERE ObjectKey = @Key) <> @archBefore
    BEGIN
        SET @msg = CONCAT(N'FAIL ', @Label, N': rejected call had side effects');
        THROW 50999, @msg, 1;
    END
    PRINT CONCAT(N'PASS ', @Label, N' (error ', @err, N')');
END
GO

CREATE OR ALTER PROCEDURE #expect_ok
    @Key nvarchar(200), @ToStage nvarchar(20), @Source nvarchar(20), @Label nvarchar(200), @MetadataJson nvarchar(max) = NULL
AS
BEGIN
    DECLARE @from nvarchar(20) = (SELECT LifecycleStage FROM hk.ManagedObject WHERE ObjectKey = @Key);
    DECLARE @msg nvarchar(2048);
    DECLARE @r TABLE (ObjectKey nvarchar(200), FromStage nvarchar(20), ToStage nvarchar(20), EventId bigint, ArchiveId bigint);
    BEGIN TRY
        INSERT @r EXEC hk.usp_TransitionStage @ObjectKey = @Key, @ToStage = @ToStage, @Actor = N'sql-test', @Source = @Source,
             @Notes = @Label, @MetadataJson = @MetadataJson;
    END TRY
    BEGIN CATCH
        SET @msg = CONCAT(N'FAIL ', @Label, N': unexpected error ', ERROR_NUMBER(), N' ', ERROR_MESSAGE());
        THROW 50999, @msg, 1;
    END CATCH
    IF (SELECT LifecycleStage FROM hk.ManagedObject WHERE ObjectKey = @Key) <> @ToStage
       OR NOT EXISTS (SELECT 1 FROM hk.LifecycleEvent WHERE ObjectKey = @Key AND FromStage = @from AND ToStage = @ToStage
                      AND Actor = N'sql-test' AND Source = @Source AND Notes = @Label)
       OR NOT EXISTS (SELECT 1 FROM @r WHERE FromStage = @from AND ToStage = @ToStage AND EventId IS NOT NULL
                      AND (ArchiveId IS NOT NULL OR @ToStage <> N'Archived'))
    BEGIN
        SET @msg = CONCAT(N'FAIL ', @Label, N': stage/event not recorded');
        THROW 50999, @msg, 1;
    END
    PRINT CONCAT(N'PASS ', @Label);
END
GO

EXEC #cleanup;
INSERT hk.ManagedObject (ObjectKey, ObjectType, ObjectId, ObjectName, SiteCode, ContentSource, SizeBytes, LifecycleStage)
VALUES (N'Package:__HKTEST_1', N'Package', N'__HKTEST_1', N'HK test package 1', N'CAS', N'\\test\src\one', 1024, N'Discovered'),
       (N'Package:__HKTEST_2', N'Package', N'__HKTEST_2', N'HK test package 2', N'CAS', NULL, NULL, N'Discovered');
GO

BEGIN TRY
    DECLARE @k1 nvarchar(200) = N'Package:__HKTEST_1', @k2 nvarchar(200) = N'Package:__HKTEST_2';

    -- Invalid transitions from Discovered
    EXEC #expect_error @k1, N'Archived',   N'Archive',  50001, N'Discovered -> Archived rejected';
    EXEC #expect_error @k1, N'Deleted',    N'Deletion', 50001, N'Discovered -> Deleted rejected';
    EXEC #expect_error @k1, N'Discovered', N'Manual',   50001, N'Discovered -> Discovered rejected';
    EXEC #expect_error @k1, N'Purged',     N'Manual',   50001, N'Discovered -> unknown stage rejected';
    EXEC #expect_error @k1, NULL,          N'Manual',   50001, N'Discovered -> NULL rejected';
    -- Argument / existence errors
    EXEC #expect_error @k1, N'UnderReview', N'Website', 50003, N'unknown Source rejected';
    EXEC #expect_error N'Package:__HKTEST_404', N'UnderReview', N'Review', 50002, N'missing object rejected';

    -- Happy path with automatic metadata snapshot
    EXEC #expect_ok @k1, N'UnderReview', N'Review',  N'Discovered -> UnderReview';
    EXEC #expect_error @k1, N'Discovered', N'Review', 50001, N'UnderReview -> Discovered rejected';
    EXEC #expect_error @k1, N'Deleted',    N'Deletion', 50001, N'UnderReview -> Deleted rejected';
    EXEC #expect_ok @k1, N'Archived',    N'Archive', N'UnderReview -> Archived';
    IF NOT EXISTS (SELECT 1 FROM hk.ArchiveRecord WHERE ObjectKey = @k1 AND ArchivedBy = N'sql-test'
                   AND ContentSourcePath = N'\\test\src\one' AND ISJSON(MetadataJson) = 1
                   AND JSON_VALUE(MetadataJson, '$.ObjectKey') = @k1)
        THROW 50999, N'FAIL ArchiveRecord with FOR JSON snapshot not written', 1;
    PRINT N'PASS ArchiveRecord snapshot written';
    EXEC #expect_error @k1, N'UnderReview', N'Review', 50001, N'Archived -> UnderReview rejected';
    EXEC #expect_error @k1, N'Archived',    N'Archive', 50001, N'Archived -> Archived rejected';
    EXEC #expect_ok @k1, N'Deleted',     N'Deletion', N'Archived -> Deleted';
    EXEC #expect_error @k1, N'Discovered', N'Manual', 50001, N'Deleted -> Discovered rejected';
    EXEC #expect_error @k1, N'Excluded',   N'Manual', 50001, N'Deleted -> Excluded rejected';

    -- Exclusion path + supplied metadata
    EXEC #expect_ok @k2, N'Excluded',    N'Manual', N'Discovered -> Excluded';
    EXEC #expect_error @k2, N'Archived',    N'Archive', 50001, N'Excluded -> Archived rejected';
    EXEC #expect_error @k2, N'UnderReview', N'Review',  50001, N'Excluded -> UnderReview rejected';
    EXEC #expect_ok @k2, N'Discovered',  N'Manual', N'Excluded -> Discovered';
    EXEC #expect_ok @k2, N'UnderReview', N'Review', N'Discovered -> UnderReview (2)';
    EXEC #expect_ok @k2, N'Archived',    N'Archive', N'UnderReview -> Archived (supplied JSON)', N'{"snapshot":"supplied"}';
    IF NOT EXISTS (SELECT 1 FROM hk.ArchiveRecord WHERE ObjectKey = @k2 AND JSON_VALUE(MetadataJson, '$.snapshot') = N'supplied')
        THROW 50999, N'FAIL supplied MetadataJson not stored', 1;
    PRINT N'PASS supplied MetadataJson stored';
    EXEC #expect_ok @k2, N'Excluded',    N'Manual', N'Archived -> Excluded';

    -- Invalid JSON rejected
    EXEC #expect_ok @k2, N'Discovered',  N'Manual', N'Excluded -> Discovered (2)';
    EXEC #expect_ok @k2, N'UnderReview', N'Review', N'Discovered -> UnderReview (3)';
    DECLARE @e int = 0;
    BEGIN TRY
        EXEC hk.usp_TransitionStage @k2, N'Archived', N'sql-test', N'Archive', NULL, N'{not json';
    END TRY
    BEGIN CATCH SET @e = ERROR_NUMBER(); END CATCH
    IF @e <> 50003 THROW 50999, N'FAIL invalid MetadataJson not rejected with 50003', 1;
    PRINT N'PASS invalid MetadataJson rejected (error 50003)';

    EXEC #cleanup;
    PRINT N'ALL usp_TransitionStage TESTS PASSED';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    EXEC #cleanup;
    THROW;
END CATCH
GO
