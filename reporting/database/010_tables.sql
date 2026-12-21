/*
    010_tables.sql
    hk schema + tables (idempotent). Contract tables must not be renamed;
    additive columns/tables are allowed.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
USE [ConfigMgrHousekeeping];
GO

IF SCHEMA_ID(N'hk') IS NULL
    EXEC (N'CREATE SCHEMA [hk] AUTHORIZATION [dbo];');
GO

/* ---------------------------------------------------------------------------
   hk.CollectionRun
--------------------------------------------------------------------------- */
IF OBJECT_ID(N'hk.CollectionRun', N'U') IS NULL
BEGIN
    CREATE TABLE hk.CollectionRun
    (
        RunId           int IDENTITY(1,1) NOT NULL CONSTRAINT PK_CollectionRun PRIMARY KEY,
        SiteCode        nvarchar(3)    NOT NULL,
        SourceServer    nvarchar(255)  NOT NULL,
        StartedUtc      datetime2(3)   NOT NULL CONSTRAINT DF_CollectionRun_StartedUtc DEFAULT (SYSUTCDATETIME()),
        CompletedUtc    datetime2(3)   NULL,
        Status          nvarchar(20)   NOT NULL CONSTRAINT DF_CollectionRun_Status DEFAULT (N'Running'),
        RulesSucceeded  int            NOT NULL CONSTRAINT DF_CollectionRun_RulesSucceeded DEFAULT (0),
        RulesFailed     int            NOT NULL CONSTRAINT DF_CollectionRun_RulesFailed DEFAULT (0),
        Notes           nvarchar(max)  NULL,
        CONSTRAINT CK_CollectionRun_Status CHECK (Status IN (N'Running', N'Succeeded', N'PartiallySucceeded', N'Failed'))
    );
END
GO

/* ---------------------------------------------------------------------------
   hk.RuleDefinition
--------------------------------------------------------------------------- */
IF OBJECT_ID(N'hk.RuleDefinition', N'U') IS NULL
BEGIN
    CREATE TABLE hk.RuleDefinition
    (
        RuleId       int IDENTITY(1,1) NOT NULL CONSTRAINT PK_RuleDefinition PRIMARY KEY,
        RuleName     nvarchar(200)  NOT NULL CONSTRAINT UQ_RuleDefinition_RuleName UNIQUE,
        ObjectType   nvarchar(50)   NOT NULL,
        Category     nvarchar(50)   NOT NULL,
        SqlFileName  nvarchar(260)  NOT NULL,
        Description  nvarchar(max)  NULL,
        IsEnabled    bit            NOT NULL CONSTRAINT DF_RuleDefinition_IsEnabled DEFAULT (1)
    );
END
GO

/* ---------------------------------------------------------------------------
   hk.ManagedObject
--------------------------------------------------------------------------- */
IF OBJECT_ID(N'hk.ManagedObject', N'U') IS NULL
BEGIN
    CREATE TABLE hk.ManagedObject
    (
        ObjectKey           nvarchar(200)  NOT NULL CONSTRAINT PK_ManagedObject PRIMARY KEY,
        ObjectType          nvarchar(50)   NOT NULL,
        ObjectId            nvarchar(100)  NOT NULL,
        ObjectName          nvarchar(400)  NOT NULL,
        SiteCode            nvarchar(3)    NOT NULL,
        ContentSource       nvarchar(1000) NULL,
        SizeBytes           bigint         NULL,
        FirstDiscoveredUtc  datetime2(3)   NOT NULL CONSTRAINT DF_ManagedObject_FirstDiscoveredUtc DEFAULT (SYSUTCDATETIME()),
        LastSeenUtc         datetime2(3)   NOT NULL CONSTRAINT DF_ManagedObject_LastSeenUtc DEFAULT (SYSUTCDATETIME()),
        LifecycleStage      nvarchar(20)   NOT NULL CONSTRAINT DF_ManagedObject_LifecycleStage DEFAULT (N'Discovered'),
        StageChangedUtc     datetime2(3)   NOT NULL CONSTRAINT DF_ManagedObject_StageChangedUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT CK_ManagedObject_ObjectType CHECK (ObjectType IN (
            N'Application', N'Package', N'DriverPackage', N'TaskSequence', N'BootImage', N'OSImage',
            N'OSUpgradePackage', N'Collection', N'ConfigurationItem', N'ConfigurationBaseline',
            N'SoftwareUpdateGroup', N'UpdatePackage', N'Deployment')),
        CONSTRAINT CK_ManagedObject_LifecycleStage CHECK (LifecycleStage IN (
            N'Discovered', N'UnderReview', N'Archived', N'Deleted', N'Excluded')),
        CONSTRAINT CK_ManagedObject_ObjectKey CHECK (ObjectKey = ObjectType + N':' + ObjectId)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ManagedObject_Stage_Type' AND object_id = OBJECT_ID(N'hk.ManagedObject'))
    CREATE INDEX IX_ManagedObject_Stage_Type ON hk.ManagedObject (LifecycleStage, ObjectType) INCLUDE (SizeBytes);
GO

/* Automation bypass (additive, reporting only): objects whose ConfigMgr comment/description
   contains 'SkipAutomationRemoval' are captured by the collector and reported as Protected. */
IF COL_LENGTH(N'hk.ManagedObject', N'IsProtected') IS NULL
    ALTER TABLE hk.ManagedObject ADD IsProtected bit NOT NULL
        CONSTRAINT DF_ManagedObject_IsProtected DEFAULT (0);
GO
IF COL_LENGTH(N'hk.ManagedObject', N'ProtectionNote') IS NULL
    ALTER TABLE hk.ManagedObject ADD ProtectionNote nvarchar(400) NULL;
GO
IF COL_LENGTH(N'hk.ManagedObject', N'ProtectionCheckedUtc') IS NULL
    ALTER TABLE hk.ManagedObject ADD ProtectionCheckedUtc datetime2(3) NULL;
GO

/* ConfigMgr console folder (additive, reporting only): the object's ObjectPath within its
   console node, e.g. /Retired or /SCANTEST/Production; '/' is the node root. NULL = unknown. */
IF COL_LENGTH(N'hk.ManagedObject', N'FolderPath') IS NULL
    ALTER TABLE hk.ManagedObject ADD FolderPath nvarchar(1000) NULL;
GO

/* ---------------------------------------------------------------------------
   hk.DiscoveryFinding
--------------------------------------------------------------------------- */
IF OBJECT_ID(N'hk.DiscoveryFinding', N'U') IS NULL
BEGIN
    CREATE TABLE hk.DiscoveryFinding
    (
        FindingId    bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_DiscoveryFinding PRIMARY KEY,
        RunId        int            NOT NULL CONSTRAINT FK_DiscoveryFinding_Run REFERENCES hk.CollectionRun (RunId),
        RuleId       int            NOT NULL CONSTRAINT FK_DiscoveryFinding_Rule REFERENCES hk.RuleDefinition (RuleId),
        ObjectKey    nvarchar(200)  NOT NULL CONSTRAINT FK_DiscoveryFinding_Object REFERENCES hk.ManagedObject (ObjectKey),
        FoundUtc     datetime2(3)   NOT NULL CONSTRAINT DF_DiscoveryFinding_FoundUtc DEFAULT (SYSUTCDATETIME()),
        DetailsJson  nvarchar(max)  NULL,
        CONSTRAINT CK_DiscoveryFinding_DetailsJson CHECK (DetailsJson IS NULL OR ISJSON(DetailsJson) = 1)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_DiscoveryFinding_Run_Rule' AND object_id = OBJECT_ID(N'hk.DiscoveryFinding'))
    CREATE INDEX IX_DiscoveryFinding_Run_Rule ON hk.DiscoveryFinding (RunId, RuleId) INCLUDE (ObjectKey);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_DiscoveryFinding_Object' AND object_id = OBJECT_ID(N'hk.DiscoveryFinding'))
    CREATE INDEX IX_DiscoveryFinding_Object ON hk.DiscoveryFinding (ObjectKey, RunId) INCLUDE (RuleId);
GO

/* ---------------------------------------------------------------------------
   hk.LifecycleEvent
--------------------------------------------------------------------------- */
IF OBJECT_ID(N'hk.LifecycleEvent', N'U') IS NULL
BEGIN
    CREATE TABLE hk.LifecycleEvent
    (
        EventId    bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_LifecycleEvent PRIMARY KEY,
        ObjectKey  nvarchar(200)  NOT NULL CONSTRAINT FK_LifecycleEvent_Object REFERENCES hk.ManagedObject (ObjectKey),
        FromStage  nvarchar(20)   NULL,
        ToStage    nvarchar(20)   NOT NULL,
        EventUtc   datetime2(3)   NOT NULL CONSTRAINT DF_LifecycleEvent_EventUtc DEFAULT (SYSUTCDATETIME()),
        Actor      nvarchar(256)  NOT NULL,
        Source     nvarchar(20)   NOT NULL,
        Notes      nvarchar(max)  NULL,
        CONSTRAINT CK_LifecycleEvent_Source CHECK (Source IN (N'Discovery', N'Review', N'Archive', N'Deletion', N'Manual')),
        CONSTRAINT CK_LifecycleEvent_ToStage CHECK (ToStage IN (N'Discovered', N'UnderReview', N'Archived', N'Deleted', N'Excluded'))
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_LifecycleEvent_Object' AND object_id = OBJECT_ID(N'hk.LifecycleEvent'))
    CREATE INDEX IX_LifecycleEvent_Object ON hk.LifecycleEvent (ObjectKey, EventUtc);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_LifecycleEvent_EventUtc' AND object_id = OBJECT_ID(N'hk.LifecycleEvent'))
    CREATE INDEX IX_LifecycleEvent_EventUtc ON hk.LifecycleEvent (EventUtc) INCLUDE (ToStage);
GO

/* ---------------------------------------------------------------------------
   hk.ArchiveRecord  (metadata archive only - content is never moved/copied)
--------------------------------------------------------------------------- */
IF OBJECT_ID(N'hk.ArchiveRecord', N'U') IS NULL
BEGIN
    CREATE TABLE hk.ArchiveRecord
    (
        ArchiveId          bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_ArchiveRecord PRIMARY KEY,
        ObjectKey          nvarchar(200)  NOT NULL CONSTRAINT FK_ArchiveRecord_Object REFERENCES hk.ManagedObject (ObjectKey),
        ArchivedUtc        datetime2(3)   NOT NULL CONSTRAINT DF_ArchiveRecord_ArchivedUtc DEFAULT (SYSUTCDATETIME()),
        ArchivedBy         nvarchar(256)  NOT NULL,
        ContentSourcePath  nvarchar(1000) NULL,
        MetadataJson       nvarchar(max)  NOT NULL,
        CONSTRAINT CK_ArchiveRecord_MetadataJson CHECK (ISJSON(MetadataJson) = 1)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ArchiveRecord_Object' AND object_id = OBJECT_ID(N'hk.ArchiveRecord'))
    CREATE INDEX IX_ArchiveRecord_Object ON hk.ArchiveRecord (ObjectKey, ArchivedUtc);
GO

/* ---------------------------------------------------------------------------
   hk.ScriptTestResult  (imported from tests\results\latest.json)
--------------------------------------------------------------------------- */
IF OBJECT_ID(N'hk.ScriptTestResult', N'U') IS NULL
BEGIN
    CREATE TABLE hk.ScriptTestResult
    (
        ResultId        bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_ScriptTestResult PRIMARY KEY,
        ImportBatchUtc  datetime2(3)   NOT NULL,
        ScriptName      nvarchar(260)  NOT NULL,
        TestName        nvarchar(400)  NOT NULL,
        Category        nvarchar(20)   NULL,
        Outcome         nvarchar(10)   NOT NULL,
        DurationMs      int            NULL,
        Message         nvarchar(max)  NULL,
        [RowCount]      int            NULL,
        ExecutedUtc     datetime2(3)   NULL
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ScriptTestResult_Batch' AND object_id = OBJECT_ID(N'hk.ScriptTestResult'))
    CREATE INDEX IX_ScriptTestResult_Batch ON hk.ScriptTestResult (ImportBatchUtc, ScriptName);
GO

/* ---------------------------------------------------------------------------
   Additive (non-contract) tables
--------------------------------------------------------------------------- */

-- Per-run, per-rule outcome (rule failures are recorded here, never fatal).
IF OBJECT_ID(N'hk.RuleRunResult', N'U') IS NULL
BEGIN
    CREATE TABLE hk.RuleRunResult
    (
        RunId         int            NOT NULL CONSTRAINT FK_RuleRunResult_Run REFERENCES hk.CollectionRun (RunId),
        RuleId        int            NOT NULL CONSTRAINT FK_RuleRunResult_Rule REFERENCES hk.RuleDefinition (RuleId),
        Status        nvarchar(20)   NOT NULL,
        RawRowCount   int            NULL,
        ObjectCount   int            NULL,
        DurationMs    int            NULL,
        ErrorMessage  nvarchar(max)  NULL,
        CompletedUtc  datetime2(3)   NOT NULL CONSTRAINT DF_RuleRunResult_CompletedUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_RuleRunResult PRIMARY KEY (RunId, RuleId),
        CONSTRAINT CK_RuleRunResult_Status CHECK (Status IN (N'Succeeded', N'Failed'))
    );
END
GO

-- One row per execution of a lifecycle stage process (discovery scan, review,
-- metadata archive, deletion reconciliation, exclusion/restore), written via
-- hk.usp_RecordStageRun. CollectionRunId links collector discover runs.
IF OBJECT_ID(N'hk.StageProcessRun', N'U') IS NULL
BEGIN
    CREATE TABLE hk.StageProcessRun
    (
        StageRunId        int IDENTITY(1,1) NOT NULL CONSTRAINT PK_StageProcessRun PRIMARY KEY,
        Stage             nvarchar(20)   NOT NULL,
        ProcessName       nvarchar(100)  NOT NULL,
        CollectionRunId   int            NULL CONSTRAINT FK_StageProcessRun_Run REFERENCES hk.CollectionRun (RunId),
        StartedUtc        datetime2(3)   NOT NULL,
        CompletedUtc      datetime2(3)   NOT NULL CONSTRAINT DF_StageProcessRun_CompletedUtc DEFAULT (SYSUTCDATETIME()),
        Status            nvarchar(20)   NOT NULL,
        Actor             nvarchar(256)  NOT NULL,
        ObjectsProcessed  int            NOT NULL CONSTRAINT DF_StageProcessRun_ObjectsProcessed DEFAULT (0),
        ObjectsFailed     int            NOT NULL CONSTRAINT DF_StageProcessRun_ObjectsFailed DEFAULT (0),
        Notes             nvarchar(max)  NULL,
        CONSTRAINT CK_StageProcessRun_Stage CHECK (Stage IN (
            N'Discovered', N'UnderReview', N'Archived', N'Deleted', N'Excluded')),
        CONSTRAINT CK_StageProcessRun_Status CHECK (Status IN (N'Succeeded', N'PartiallySucceeded', N'Failed'))
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_StageProcessRun_Stage' AND object_id = OBJECT_ID(N'hk.StageProcessRun'))
    CREATE INDEX IX_StageProcessRun_Stage ON hk.StageProcessRun (Stage, StartedUtc DESC);
GO

-- Allowed lifecycle transitions; enforced by hk.usp_TransitionStage.
IF OBJECT_ID(N'hk.StageTransition', N'U') IS NULL
BEGIN
    CREATE TABLE hk.StageTransition
    (
        FromStage  nvarchar(20) NOT NULL,
        ToStage    nvarchar(20) NOT NULL,
        CONSTRAINT PK_StageTransition PRIMARY KEY (FromStage, ToStage)
    );
END
GO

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
GO
