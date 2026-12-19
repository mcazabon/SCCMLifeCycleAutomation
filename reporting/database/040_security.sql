/*
    040_security.sql
    Database roles (no logins/passwords are created).
      hk_reader : SELECT on every hk view + EXECUTE on hk.usp_TransitionStage (website)
      hk_writer : full DML + EXECUTE on schema hk (collector)
    Re-run after adding views; grants are re-applied idempotently.
*/
SET NOCOUNT ON;
USE [ConfigMgrHousekeeping];
GO

IF DATABASE_PRINCIPAL_ID(N'hk_reader') IS NULL
    CREATE ROLE [hk_reader] AUTHORIZATION [dbo];
GO
IF DATABASE_PRINCIPAL_ID(N'hk_writer') IS NULL
    CREATE ROLE [hk_writer] AUTHORIZATION [dbo];
GO

DECLARE @sql nvarchar(max) = N'';
SELECT @sql += N'GRANT SELECT ON ' + QUOTENAME(s.name) + N'.' + QUOTENAME(v.name) + N' TO [hk_reader];' + CHAR(10)
FROM sys.views v
JOIN sys.schemas s ON s.schema_id = v.schema_id
WHERE s.name = N'hk';
EXEC sys.sp_executesql @sql;
GO

GRANT EXECUTE ON OBJECT::hk.usp_TransitionStage TO [hk_reader];
GO

GRANT SELECT, INSERT, UPDATE, DELETE, EXECUTE ON SCHEMA::hk TO [hk_writer];
GO
