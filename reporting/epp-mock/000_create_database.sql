-- Mock EPP (Enterprise Product Portfolio) staging database for lifecycle automation testing.
-- $(EppDatabase) is replaced by Deploy-EppMock.ps1 (default: sqldbname of the <spdwsql> node in
-- Library\Resources.xml, e.g. SPDW_Staging). Safe to re-run; an existing database is left as is.
IF DB_ID(N'$(EppDatabase)') IS NULL
    CREATE DATABASE [$(EppDatabase)] COLLATE SQL_Latin1_General_CP1_CI_AS;
GO
