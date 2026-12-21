-- Loads every SCCM standard package and application from $(SccmDatabase) into the EPP staging table
-- and gives every record a NEW random EPP status (one status per distinct name).
-- Deploy-EppMock.ps1 skips this file with -SkipSeed, and runs it with @RandomizeAll = 0 with -KeepStatuses.
USE [$(EppDatabase)];
GO
EXEC dbo.usp_SyncSFSoftwarePackages @SccmDb = N'$(SccmDatabase)', @RandomizeAll = $(RandomizeAll);
GO
