/*
    000_create_database.sql
    Creates the ConfigMgrHousekeeping reporting database (idempotent).
    Target: the reporting SQL Server instance. Touches no other database.
*/
SET NOCOUNT ON;
USE [master];
GO

IF DB_ID(N'ConfigMgrHousekeeping') IS NULL
BEGIN
    PRINT 'Creating database ConfigMgrHousekeeping...';
    CREATE DATABASE [ConfigMgrHousekeeping];
END
ELSE
    PRINT 'Database ConfigMgrHousekeeping already exists.';
GO

-- Reporting workload: readers (website) should not block on the collector's writes.
IF EXISTS (SELECT 1 FROM sys.databases WHERE name = N'ConfigMgrHousekeeping' AND is_read_committed_snapshot_on = 0)
BEGIN
    PRINT 'Enabling READ_COMMITTED_SNAPSHOT...';
    ALTER DATABASE [ConfigMgrHousekeeping] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;
END
GO

IF EXISTS (SELECT 1 FROM sys.databases WHERE name = N'ConfigMgrHousekeeping' AND recovery_model_desc <> N'SIMPLE')
    ALTER DATABASE [ConfigMgrHousekeeping] SET RECOVERY SIMPLE;
GO
