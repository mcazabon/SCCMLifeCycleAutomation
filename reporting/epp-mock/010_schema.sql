-- EPP staging schema, matching the production SPDW staging objects the lifecycle engine reads:
--   [dbo].[spdw_vwSFSoftwarePackages] ([EPP Status], [Package Name], [Package Short Name])
-- The table, view and procedure are created or updated in place; existing rows are kept.
USE [$(EppDatabase)];
GO

-- The EPP statuses (SELECT DISTINCT [EPP Status] FROM spdw_vwSFSoftwarePackages in production).
-- Only 'Retired' makes an SCCM application or package eligible for deletion.
IF OBJECT_ID(N'dbo.spdw_SFEppStatus', N'U') IS NULL
CREATE TABLE dbo.spdw_SFEppStatus (
    StatusOrdinal int           NOT NULL CONSTRAINT PK_spdw_SFEppStatus PRIMARY KEY,
    StatusName    nvarchar(100) NOT NULL CONSTRAINT UQ_spdw_SFEppStatus_Name UNIQUE
);
GO
MERGE dbo.spdw_SFEppStatus AS t
USING (VALUES
 ( 1, N'Ready for Live'),        ( 2, N'Design Build'),           ( 3, N'API Cancelled'),
 ( 4, N'Pending Retirement'),    ( 5, N'Functional Testing'),     ( 6, N'No Response From User'),
 ( 7, N'Retired'),               ( 8, N'API Completed'),          ( 9, N'Testing Passed'),
 (10, N'Machine Name Requested'),(11, N'Inbox Update Requested'), (12, N'API Failed'),
 (13, N'Testing Failed'),        (14, N'Retire API'),             (15, N'Work in Progress'),
 (16, N'Live'),                  (17, N'API Active'),             (18, N'Deployment Testing'),
 (19, N'Cancel Package'),        (20, N'API Stop'),               (21, N'Source Validation Failed')
) AS s (StatusOrdinal, StatusName)
ON t.StatusOrdinal = s.StatusOrdinal
WHEN MATCHED AND t.StatusName <> s.StatusName THEN UPDATE SET t.StatusName = s.StatusName
WHEN NOT MATCHED BY TARGET THEN INSERT (StatusOrdinal, StatusName) VALUES (s.StatusOrdinal, s.StatusName)
WHEN NOT MATCHED BY SOURCE THEN DELETE;
GO

-- One row per SCCM standard package (SourceID = PackageID) or application (SourceID = ModelName).
IF OBJECT_ID(N'dbo.spdw_SFSoftwarePackages', N'U') IS NULL
CREATE TABLE dbo.spdw_SFSoftwarePackages (
    id               int IDENTITY(1,1) NOT NULL CONSTRAINT PK_spdw_SFSoftwarePackages PRIMARY KEY,
    EPPStatus        nvarchar(100) NULL,
    PackageName      nvarchar(500) NOT NULL,
    PackageShortName nvarchar(255) NULL,
    LoadTimestamp    datetime      NOT NULL CONSTRAINT DF_spdw_SFSoftwarePackages_LoadTimestamp DEFAULT (GETDATE()),
    SourceType       nvarchar(20)  NOT NULL CONSTRAINT DF_spdw_SFSoftwarePackages_SourceType DEFAULT (N'Package'),
    SourceID         nvarchar(256) NOT NULL CONSTRAINT DF_spdw_SFSoftwarePackages_SourceID DEFAULT (N''),
    InSource         bit           NOT NULL CONSTRAINT DF_spdw_SFSoftwarePackages_InSource DEFAULT ((1)),
    FirstSeen        datetime      NOT NULL CONSTRAINT DF_spdw_SFSoftwarePackages_FirstSeen DEFAULT (GETDATE()),
    LastSynced       datetime      NOT NULL CONSTRAINT DF_spdw_SFSoftwarePackages_LastSynced DEFAULT (GETDATE()),
    CONSTRAINT UQ_spdw_SFSoftwarePackages_Source UNIQUE (SourceType, SourceID)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_spdw_SFSoftwarePackages_PackageName'
               AND object_id = OBJECT_ID(N'dbo.spdw_SFSoftwarePackages'))
    CREATE INDEX IX_spdw_SFSoftwarePackages_PackageName ON dbo.spdw_SFSoftwarePackages (PackageName);
GO

-- The only object the lifecycle engine reads.
CREATE OR ALTER VIEW dbo.spdw_vwSFSoftwarePackages
AS
SELECT
    [EPPStatus]        AS [EPP Status],
    [PackageName]      AS [Package Name],
    [PackageShortName] AS [Package Short Name]
FROM dbo.spdw_SFSoftwarePackages;
GO

-- Upper-case letters and digits only (used to build mock short names).
CREATE OR ALTER FUNCTION dbo.fn_SFAlphaNumericUpper (@Text nvarchar(500))
RETURNS nvarchar(500)
AS
BEGIN
    DECLARE @Result nvarchar(500) = N'', @i int = 1, @c nchar(1);
    WHILE @i <= LEN(@Text)
    BEGIN
        SET @c = SUBSTRING(@Text, @i, 1);
        IF @c LIKE N'[A-Za-z0-9]' COLLATE Latin1_General_BIN SET @Result += UPPER(@c);
        SET @i += 1;
    END;
    RETURN @Result;
END;
GO

/*
    Loads every SCCM standard package (v_Package, PackageType 0) and the latest revision of every
    application (fn_ListLatestApplicationCIs) from @SccmDb on this instance, then gives each name a
    random EPP status from dbo.spdw_SFEppStatus.
      - Package Name       = the SCCM package or application name (what the engine matches on)
      - Package Short Name = NAME-ALPHANUMERICS_<PackageID or application id>
    A random status is drawn once per distinct Package Name, so SCCM objects sharing a name share a
    status. Rows that already have a status keep it unless @RandomizeAll = 1. Objects no longer in SCCM
    are kept with InSource = 0.
*/
CREATE OR ALTER PROCEDURE dbo.usp_SyncSFSoftwarePackages
    @SccmDb       sysname = N'SCCM',
    @RandomizeAll bit     = 0
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;

    IF DB_ID(@SccmDb) IS NULL
    BEGIN
        RAISERROR(N'SCCM database %s not found on this instance.', 16, 1, @SccmDb);
        RETURN;
    END;

    DECLARE @db nvarchar(300) = QUOTENAME(@SccmDb);
    DECLARE @sql nvarchar(max) = N'
    SELECT N''Package'' AS SourceType, CAST(p.PackageID AS nvarchar(256)) AS SourceID,
           CAST(p.Name AS nvarchar(500)) AS PackageName
    FROM ' + @db + N'.dbo.v_Package p
    WHERE p.PackageType = 0 AND NULLIF(LTRIM(RTRIM(p.Name)), N'''') IS NOT NULL
    UNION ALL
    SELECT N''Application'', CAST(a.ModelName AS nvarchar(256)), CAST(a.DisplayName AS nvarchar(500))
    FROM ' + @db + N'.dbo.fn_ListLatestApplicationCIs(1033) a
    WHERE NULLIF(LTRIM(RTRIM(a.DisplayName)), N'''') IS NOT NULL;';

    CREATE TABLE #src (
        SourceType       nvarchar(20)  COLLATE DATABASE_DEFAULT NOT NULL,
        SourceID         nvarchar(256) COLLATE DATABASE_DEFAULT NOT NULL,
        PackageName      nvarchar(500) COLLATE DATABASE_DEFAULT NOT NULL,
        PackageShortName nvarchar(255) COLLATE DATABASE_DEFAULT NULL
    );
    INSERT #src (SourceType, SourceID, PackageName) EXEC (@sql);

    -- Application ids look like ScopeId_<guid>/Application_<guid>: keep the part after the last '_'.
    UPDATE #src SET PackageShortName = LEFT(
        LEFT(dbo.fn_SFAlphaNumericUpper(PackageName), 120) + N'_' +
        CASE WHEN SourceType = N'Application' AND CHARINDEX(N'_', SourceID) > 0
             THEN RIGHT(SourceID, CHARINDEX(N'_', REVERSE(SourceID)) - 1) ELSE SourceID END, 255);

    DECLARE @StatusCount int = (SELECT COUNT(*) FROM dbo.spdw_SFEppStatus);
    IF @StatusCount = 0
    BEGIN
        RAISERROR(N'dbo.spdw_SFEppStatus is empty; deploy 010_schema.sql first.', 16, 1);
        RETURN;
    END;

    BEGIN TRAN;
        MERGE dbo.spdw_SFSoftwarePackages AS t
        USING (SELECT DISTINCT SourceType, SourceID, PackageName, PackageShortName FROM #src) AS s
            ON t.SourceType = s.SourceType AND t.SourceID = s.SourceID
        WHEN MATCHED THEN
            UPDATE SET PackageName = s.PackageName, PackageShortName = s.PackageShortName,
                       InSource = 1, LastSynced = GETDATE()
        WHEN NOT MATCHED BY TARGET THEN
            INSERT (SourceType, SourceID, PackageName, PackageShortName)
            VALUES (s.SourceType, s.SourceID, s.PackageName, s.PackageShortName)
        WHEN NOT MATCHED BY SOURCE AND t.InSource = 1 THEN
            UPDATE SET InSource = 0, LastSynced = GETDATE();

        IF @RandomizeAll = 1
            UPDATE dbo.spdw_SFSoftwarePackages SET EPPStatus = NULL;

        -- One status per distinct name: reuse a status already held by another row with the same name.
        CREATE TABLE #pick (
            PackageName   nvarchar(500) COLLATE DATABASE_DEFAULT NOT NULL,
            StatusOrdinal int           NULL,
            EPPStatus     nvarchar(100) COLLATE DATABASE_DEFAULT NULL
        );
        INSERT #pick (PackageName)
        SELECT DISTINCT PackageName FROM dbo.spdw_SFSoftwarePackages WHERE EPPStatus IS NULL;

        UPDATE p SET EPPStatus = x.EPPStatus
        FROM #pick p
        CROSS APPLY (SELECT TOP (1) t.EPPStatus FROM dbo.spdw_SFSoftwarePackages t
                     WHERE t.PackageName = p.PackageName AND t.EPPStatus IS NOT NULL ORDER BY t.id) x;

        UPDATE #pick SET StatusOrdinal = ABS(CHECKSUM(NEWID())) % @StatusCount + 1 WHERE EPPStatus IS NULL;
        UPDATE p SET EPPStatus = s.StatusName
        FROM #pick p JOIN dbo.spdw_SFEppStatus s ON s.StatusOrdinal = p.StatusOrdinal
        WHERE p.EPPStatus IS NULL;

        UPDATE t SET EPPStatus = p.EPPStatus
        FROM dbo.spdw_SFSoftwarePackages t
        JOIN #pick p ON p.PackageName = t.PackageName
        WHERE t.EPPStatus IS NULL;
    COMMIT;

    SELECT SourceType, EPPStatus AS [EPP Status], COUNT(*) AS Records
    FROM dbo.spdw_SFSoftwarePackages
    WHERE InSource = 1
    GROUP BY SourceType, EPPStatus
    ORDER BY SourceType, EPPStatus;
END;
GO

IF DATABASE_PRINCIPAL_ID(N'epp_reader') IS NULL CREATE ROLE epp_reader;
GO
GRANT SELECT ON OBJECT::dbo.spdw_vwSFSoftwarePackages TO epp_reader;
GO
