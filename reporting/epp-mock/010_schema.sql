-- Deliberately uses EPP-native names (not SCCM names) so the lifecycle engine
-- must rely on its configurable source/column/status mapping.
USE EPP_Mock;
GO
IF SCHEMA_ID(N'epp') IS NULL EXEC (N'CREATE SCHEMA epp');
GO

IF OBJECT_ID(N'epp.LifecycleStatusCode', N'U') IS NULL
CREATE TABLE epp.LifecycleStatusCode (
    StatusCode   varchar(10)   NOT NULL CONSTRAINT PK_LifecycleStatusCode PRIMARY KEY,
    StatusName   nvarchar(100) NOT NULL,
    Description  nvarchar(400) NULL
);
GO

IF OBJECT_ID(N'epp.CatalogItem', N'U') IS NULL
CREATE TABLE epp.CatalogItem (
    ItemId     int IDENTITY(1000,1) NOT NULL CONSTRAINT PK_CatalogItem PRIMARY KEY,
    ItemName   nvarchar(400) NOT NULL,
    -- APP = application, PKG = package, NULL = kind not recorded in EPP
    ItemKind   char(3)       NULL CONSTRAINT CK_CatalogItem_Kind CHECK (ItemKind IN ('APP','PKG')),
    Vendor     nvarchar(200) NULL,
    OwnerTeam  nvarchar(200) NULL,
    CreatedOn  datetime2(0)  NOT NULL CONSTRAINT DF_CatalogItem_CreatedOn DEFAULT (SYSUTCDATETIME())
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_CatalogItem_Name' AND object_id = OBJECT_ID(N'epp.CatalogItem'))
    CREATE INDEX IX_CatalogItem_Name ON epp.CatalogItem (ItemName) INCLUDE (ItemKind);
GO

IF OBJECT_ID(N'epp.CatalogItemLifecycle', N'U') IS NULL
CREATE TABLE epp.CatalogItemLifecycle (
    LifecycleId   int IDENTITY(1,1) NOT NULL CONSTRAINT PK_CatalogItemLifecycle PRIMARY KEY,
    ItemId        int           NOT NULL CONSTRAINT FK_CatalogItemLifecycle_Item REFERENCES epp.CatalogItem (ItemId),
    StatusCode    varchar(10)   NOT NULL CONSTRAINT FK_CatalogItemLifecycle_Status REFERENCES epp.LifecycleStatusCode (StatusCode),
    EffectiveFrom datetime2(0)  NOT NULL,
    EffectiveTo   datetime2(0)  NULL,          -- NULL = current status
    ChangedBy     nvarchar(256) NOT NULL,
    ChangeReason  nvarchar(400) NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_CatalogItemLifecycle_Current' AND object_id = OBJECT_ID(N'epp.CatalogItemLifecycle'))
    CREATE UNIQUE INDEX UX_CatalogItemLifecycle_Current ON epp.CatalogItemLifecycle (ItemId) WHERE EffectiveTo IS NULL;
GO

-- Read surface for the lifecycle engine: one row per catalog item with its current status.
CREATE OR ALTER VIEW epp.vw_CurrentLifecycle AS
SELECT  i.ItemId,
        i.ItemName,
        i.ItemKind,
        l.StatusCode,
        s.StatusName,
        l.EffectiveFrom AS StatusModifiedOn,
        l.ChangedBy     AS StatusModifiedBy
FROM    epp.CatalogItem i
JOIN    epp.CatalogItemLifecycle l ON l.ItemId = i.ItemId AND l.EffectiveTo IS NULL
JOIN    epp.LifecycleStatusCode s ON s.StatusCode = l.StatusCode;
GO

-- Test helper: change an item's current status (keeps history). Used for revalidation scenarios.
CREATE OR ALTER PROCEDURE epp.usp_SetItemStatus
    @ItemId int, @StatusCode varchar(10), @ChangedBy nvarchar(256), @ChangeReason nvarchar(400) = NULL
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    BEGIN TRAN;
        UPDATE epp.CatalogItemLifecycle SET EffectiveTo = SYSUTCDATETIME()
        WHERE ItemId = @ItemId AND EffectiveTo IS NULL;
        INSERT epp.CatalogItemLifecycle (ItemId, StatusCode, EffectiveFrom, ChangedBy, ChangeReason)
        VALUES (@ItemId, @StatusCode, SYSUTCDATETIME(), @ChangedBy, @ChangeReason);
    COMMIT;
END;
GO

IF DATABASE_PRINCIPAL_ID(N'epp_reader') IS NULL CREATE ROLE epp_reader;
GO
GRANT SELECT ON OBJECT::epp.vw_CurrentLifecycle TO epp_reader;
GRANT SELECT ON OBJECT::epp.LifecycleStatusCode TO epp_reader;
GO
