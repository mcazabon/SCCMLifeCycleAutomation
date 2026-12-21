# Mock EPP staging database (SPDW_Staging)

A stand-in for the Enterprise Product Portfolio (EPP) staging data that the SCCM lifecycle automation uses to decide
whether an SCCM **application** or **standard package** may be deleted. It reproduces the production view exactly:

```sql
SELECT [EPP Status], [Package Name], [Package Short Name]
FROM [Staging].[dbo].[spdw_vwSFSoftwarePackages]
```

## Deploy

The instance, database and SCCM source default to `Library\Resources.xml`: the `<spdwsql>` node supplies the instance
and database (for example `SPDW_Staging`); the `-Environment` (default UAT) site node supplies the SCCM database when
it is on the same instance.

```powershell
.\Deploy-EppMock.ps1                 # create/update the schema, load every SCCM package and application,
                                     # and give every record a NEW random EPP status
.\Deploy-EppMock.ps1 -KeepStatuses   # add new SCCM objects; existing statuses are kept
.\Deploy-EppMock.ps1 -SkipSeed       # schema only
.\Deploy-EppMock.ps1 -SqlInstance SQL01\INST -Database SPDW_Staging -SccmDatabase CM_CAS
```

| File | Purpose |
|---|---|
| `000_create_database.sql` | Creates the database if missing |
| `010_schema.sql` | Status list, `dbo.spdw_SFSoftwarePackages`, `dbo.spdw_vwSFSoftwarePackages`, `dbo.usp_SyncSFSoftwarePackages`, role `epp_reader` |
| `020_seed_data.sql` | Runs `usp_SyncSFSoftwarePackages` against the SCCM database |
| `epp-source.mock.json` | Reference: the view, columns and matching rules used by `reporting\collector\collector\epp.py` |

## Schema

- `dbo.spdw_SFEppStatus`: the 21 EPP statuses (Ready for Live, Design Build, API Cancelled, Pending Retirement,
  Functional Testing, No Response From User, Retired, API Completed, Testing Passed, Machine Name Requested,
  Inbox Update Requested, API Failed, Testing Failed, Retire API, Work in Progress, Live, API Active,
  Deployment Testing, Cancel Package, API Stop, Source Validation Failed).
- `dbo.spdw_SFSoftwarePackages`: one row per SCCM object. `SourceType` is `Package` (`SourceID` = PackageID, from
  `v_Package` PackageType 0) or `Application` (`SourceID` = ModelName, from `fn_ListLatestApplicationCIs`).
  `PackageName` is the SCCM name; `PackageShortName` is `NAMEALPHANUMERICS_<id>`. Objects no longer in SCCM keep
  their row with `InSource = 0`.
- `dbo.spdw_vwSFSoftwarePackages`: the only object the lifecycle engine reads (`epp_reader` role).
- `dbo.usp_SyncSFSoftwarePackages @SccmDb, @RandomizeAll`: loads SCCM objects and draws a random status per distinct
  `PackageName`, so SCCM objects that share a name share a status.

## How the lifecycle engine uses EPP

- **Matching**: the SCCM name, without any `RETIRED_` archive prefix, is compared with `[Package Short Name]` and then
  `[Package Name]` (exact, trimmed, case-insensitive). When a name has several EPP records the least deletable status
  wins, so one `Live` record keeps the object.
- **Discover**: the rules *Applications Retired in EPP* and *Standard Packages Retired in EPP* add every application
  and package whose EPP Status is `Retired`; they then follow the normal review, archive and 30-day retention.
- **Delete**: every due application and package is re-checked. A non-`Retired` EPP status skips it; when EPP is
  configured but cannot be read (or returns no rows), all due applications and packages are held back. Objects with
  no EPP record and other object types are unaffected.

Change a status to test the delete-time re-check:

```sql
UPDATE SPDW_Staging.dbo.spdw_SFSoftwarePackages SET EPPStatus = N'Live' WHERE PackageName = N'<name>';
```
