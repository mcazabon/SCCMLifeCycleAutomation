/*
    030_procedures.sql
    Write-side contract. Idempotent (CREATE OR ALTER).

    Error numbers:
      50001  invalid lifecycle transition (incl. unknown target stage)
      50002  object / run not found
      50003  invalid argument (actor, source, JSON, status)
      50004  object is Protected (SkipAutomationRemoval) and cannot be reviewed/archived
*/
SET NOCOUNT ON;
USE [ConfigMgrHousekeeping];
GO

/* ---------------------------------------------------------------------------
   hk.usp_TransitionStage
--------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE hk.usp_TransitionStage
    @ObjectKey    nvarchar(200),
    @ToStage      nvarchar(20),
    @Actor        nvarchar(256),
    @Source       nvarchar(20),
    @Notes        nvarchar(max) = NULL,
    @MetadataJson nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @msg nvarchar(2048);

    IF NULLIF(LTRIM(RTRIM(@Actor)), N'') IS NULL
        THROW 50003, N'usp_TransitionStage: @Actor is required.', 1;

    IF @Source IS NULL OR @Source NOT IN (N'Discovery', N'Review', N'Archive', N'Deletion', N'Manual')
    BEGIN
        SET @msg = CONCAT(N'usp_TransitionStage: invalid @Source ''', @Source, N'''. Allowed: Discovery, Review, Archive, Deletion, Manual.');
        THROW 50003, @msg, 1;
    END

    IF @MetadataJson IS NOT NULL AND ISJSON(@MetadataJson) <> 1
        THROW 50003, N'usp_TransitionStage: @MetadataJson is not valid JSON.', 1;

    DECLARE @now datetime2(3) = SYSUTCDATETIME();
    DECLARE @FromStage nvarchar(20), @ContentSource nvarchar(1000);
    DECLARE @EventId bigint, @ArchiveId bigint = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        SELECT @FromStage = m.LifecycleStage, @ContentSource = m.ContentSource
        FROM hk.ManagedObject m WITH (UPDLOCK, HOLDLOCK)
        WHERE m.ObjectKey = @ObjectKey;

        IF @FromStage IS NULL
        BEGIN
            SET @msg = CONCAT(N'usp_TransitionStage: object ''', @ObjectKey, N''' not found.');
            THROW 50002, @msg, 1;
        END

        IF NOT EXISTS (SELECT 1 FROM hk.StageTransition t WHERE t.FromStage = @FromStage AND t.ToStage = @ToStage)
        BEGIN
            SET @msg = CONCAT(N'usp_TransitionStage: invalid transition ', @FromStage, N' -> ', ISNULL(@ToStage, N'(null)'),
                              N' for ''', @ObjectKey, N'''. Allowed: Discovered->UnderReview, UnderReview->Archived, ',
                              N'Archived->Deleted, Discovered/UnderReview/Archived->Excluded, Excluded->Discovered.');
            THROW 50001, @msg, 1;
        END

        IF @ToStage = N'Archived' AND @MetadataJson IS NULL
            SET @MetadataJson = (
                SELECT m.*
                FROM hk.ManagedObject m
                WHERE m.ObjectKey = @ObjectKey
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES);

        UPDATE hk.ManagedObject
           SET LifecycleStage = @ToStage,
               StageChangedUtc = @now
         WHERE ObjectKey = @ObjectKey;

        INSERT hk.LifecycleEvent (ObjectKey, FromStage, ToStage, EventUtc, Actor, Source, Notes)
        VALUES (@ObjectKey, @FromStage, @ToStage, @now, @Actor, @Source, @Notes);
        SET @EventId = SCOPE_IDENTITY();

        IF @ToStage = N'Archived'
        BEGIN
            INSERT hk.ArchiveRecord (ObjectKey, ArchivedUtc, ArchivedBy, ContentSourcePath, MetadataJson)
            VALUES (@ObjectKey, @now, @Actor, @ContentSource, @MetadataJson);
            SET @ArchiveId = SCOPE_IDENTITY();
        END

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    SELECT @ObjectKey AS ObjectKey, @FromStage AS FromStage, @ToStage AS ToStage,
           @EventId AS EventId, @ArchiveId AS ArchiveId;
END
GO

/* ---------------------------------------------------------------------------
   hk.usp_StartRun  -> RunId (result set + OUTPUT parameter)
--------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE hk.usp_StartRun
    @SiteCode     nvarchar(3),
    @SourceServer nvarchar(255),
    @RunId        int = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    INSERT hk.CollectionRun (SiteCode, SourceServer, StartedUtc, Status, RulesSucceeded, RulesFailed)
    VALUES (@SiteCode, @SourceServer, SYSUTCDATETIME(), N'Running', 0, 0);

    SET @RunId = SCOPE_IDENTITY();
    SELECT @RunId AS RunId;
END
GO

/* ---------------------------------------------------------------------------
   hk.usp_CompleteRun
--------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE hk.usp_CompleteRun
    @RunId          int,
    @Status         nvarchar(20),
    @RulesSucceeded int,
    @RulesFailed    int,
    @Notes          nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @msg nvarchar(2048);

    IF @Status IS NULL OR @Status NOT IN (N'Succeeded', N'PartiallySucceeded', N'Failed')
    BEGIN
        SET @msg = CONCAT(N'usp_CompleteRun: invalid @Status ''', @Status, N'''. Allowed: Succeeded, PartiallySucceeded, Failed.');
        THROW 50003, @msg, 1;
    END

    UPDATE hk.CollectionRun
       SET CompletedUtc   = SYSUTCDATETIME(),
           Status         = @Status,
           RulesSucceeded = ISNULL(@RulesSucceeded, 0),
           RulesFailed    = ISNULL(@RulesFailed, 0),
           Notes          = @Notes
     WHERE RunId = @RunId;

    IF @@ROWCOUNT = 0
    BEGIN
        SET @msg = CONCAT(N'usp_CompleteRun: run ', @RunId, N' not found.');
        THROW 50002, @msg, 1;
    END
END
GO

/* ---------------------------------------------------------------------------
   hk.usp_RecordStageRun  (additive) -> StageRunId
   Records one completed execution of a lifecycle stage process.
--------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE hk.usp_RecordStageRun
    @Stage            nvarchar(20),
    @ProcessName      nvarchar(100),
    @Actor            nvarchar(256),
    @StartedUtc       datetime2(3),
    @Status           nvarchar(20),
    @ObjectsProcessed int = 0,
    @ObjectsFailed    int = 0,
    @CollectionRunId  int = NULL,
    @Notes            nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @msg nvarchar(2048);

    IF @Stage IS NULL OR @Stage NOT IN (N'Discovered', N'UnderReview', N'Archived', N'Deleted', N'Excluded')
    BEGIN
        SET @msg = CONCAT(N'usp_RecordStageRun: invalid @Stage ''', @Stage, N'''.');
        THROW 50003, @msg, 1;
    END
    IF @Status IS NULL OR @Status NOT IN (N'Succeeded', N'PartiallySucceeded', N'Failed')
    BEGIN
        SET @msg = CONCAT(N'usp_RecordStageRun: invalid @Status ''', @Status, N'''. Allowed: Succeeded, PartiallySucceeded, Failed.');
        THROW 50003, @msg, 1;
    END
    IF NULLIF(LTRIM(RTRIM(@Actor)), N'') IS NULL OR NULLIF(LTRIM(RTRIM(@ProcessName)), N'') IS NULL
        THROW 50003, N'usp_RecordStageRun: @Actor and @ProcessName are required.', 1;

    DECLARE @now datetime2(3) = SYSUTCDATETIME();

    INSERT hk.StageProcessRun (Stage, ProcessName, CollectionRunId, StartedUtc, CompletedUtc, Status, Actor,
                               ObjectsProcessed, ObjectsFailed, Notes)
    VALUES (@Stage, @ProcessName, @CollectionRunId, ISNULL(@StartedUtc, @now), @now, @Status, @Actor,
            ISNULL(@ObjectsProcessed, 0), ISNULL(@ObjectsFailed, 0), @Notes);

    SELECT CAST(SCOPE_IDENTITY() AS int) AS StageRunId;
END
GO

/* ---------------------------------------------------------------------------
   hk.usp_UpsertDiscoveredObject  (additive; used by the collector)
   New objects start in Discovered with a NULL -> Discovered lifecycle event.
   Existing objects get LastSeenUtc/name/source/size refreshed; stage untouched.
   @IsProtected NULL leaves the protection flag unchanged (lookup unavailable).
   @FolderPath NULL leaves the recorded console folder unchanged.
--------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE hk.usp_UpsertDiscoveredObject
    @ObjectType    nvarchar(50),
    @ObjectId      nvarchar(100),
    @ObjectName    nvarchar(400),
    @SiteCode      nvarchar(3),
    @ContentSource nvarchar(1000) = NULL,
    @SizeBytes     bigint = NULL,
    @SeenUtc       datetime2(3) = NULL,
    @Actor         nvarchar(256) = N'collector',
    @RuleName      nvarchar(200) = NULL,
    @IsProtected   bit = NULL,
    @ProtectionNote nvarchar(400) = NULL,
    @FolderPath    nvarchar(1000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @ObjectKey nvarchar(200) = CONCAT(@ObjectType, N':', @ObjectId);
    DECLARE @IsNew bit = 0;
    SET @SeenUtc = ISNULL(@SeenUtc, SYSUTCDATETIME());

    BEGIN TRANSACTION;

    UPDATE hk.ManagedObject WITH (UPDLOCK, HOLDLOCK)
       SET ObjectName    = ISNULL(NULLIF(@ObjectName, N''), ObjectName),
           SiteCode      = ISNULL(@SiteCode, SiteCode),
           ContentSource = ISNULL(@ContentSource, ContentSource),
           SizeBytes     = ISNULL(@SizeBytes, SizeBytes),
           LastSeenUtc   = CASE WHEN @SeenUtc > LastSeenUtc THEN @SeenUtc ELSE LastSeenUtc END,
           IsProtected   = ISNULL(@IsProtected, IsProtected),
           ProtectionNote = CASE WHEN @IsProtected IS NULL THEN ProtectionNote
                                 WHEN @IsProtected = 1 THEN @ProtectionNote END,
           ProtectionCheckedUtc = CASE WHEN @IsProtected IS NULL THEN ProtectionCheckedUtc ELSE @SeenUtc END,
           FolderPath    = ISNULL(@FolderPath, FolderPath)
     WHERE ObjectKey = @ObjectKey;

    IF @@ROWCOUNT = 0
    BEGIN
        INSERT hk.ManagedObject (ObjectKey, ObjectType, ObjectId, ObjectName, SiteCode, ContentSource, SizeBytes,
                                 FirstDiscoveredUtc, LastSeenUtc, LifecycleStage, StageChangedUtc,
                                 IsProtected, ProtectionNote, ProtectionCheckedUtc, FolderPath)
        VALUES (@ObjectKey, @ObjectType, @ObjectId, ISNULL(NULLIF(@ObjectName, N''), @ObjectId), @SiteCode,
                @ContentSource, @SizeBytes, @SeenUtc, @SeenUtc, N'Discovered', @SeenUtc,
                ISNULL(@IsProtected, 0), CASE WHEN @IsProtected = 1 THEN @ProtectionNote END,
                CASE WHEN @IsProtected IS NOT NULL THEN @SeenUtc END, @FolderPath);

        INSERT hk.LifecycleEvent (ObjectKey, FromStage, ToStage, EventUtc, Actor, Source, Notes)
        VALUES (@ObjectKey, NULL, N'Discovered', @SeenUtc, @Actor, N'Discovery',
                CONCAT(N'First discovered by rule: ', ISNULL(@RuleName, N'(unknown)')));
        SET @IsNew = 1;
    END

    COMMIT TRANSACTION;

    SELECT @ObjectKey AS ObjectKey, @IsNew AS IsNew;
END
GO
