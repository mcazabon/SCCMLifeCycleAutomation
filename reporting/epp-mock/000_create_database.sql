-- Mock EPP (enterprise product portfolio) database for lifecycle automation testing.
-- Target: the configured mock EPP SQL Server instance. Safe to re-run.
IF DB_ID(N'EPP_Mock') IS NULL
    CREATE DATABASE EPP_Mock COLLATE Latin1_General_CI_AS;
GO
