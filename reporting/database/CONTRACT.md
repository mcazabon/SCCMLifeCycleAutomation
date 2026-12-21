# ConfigMgrHousekeeping reporting database – contract

Database **`ConfigMgrHousekeeping`** on your reporting SQL instance (Windows auth), schema **`hk`**.
The website reads **only the views** below and writes **only via `hk.usp_TransitionStage`**.
All timestamps are **UTC** (`datetime2(3)`). Columns marked *(additive)* are extras beyond the
original contract; contract columns always come first and keep their names/order.

Connection string example (replace the SQL instance):
`Driver={ODBC Driver 18 for SQL Server};Server=reporting-sql.example\INSTANCE;Database=ConfigMgrHousekeeping;Trusted_Connection=yes;TrustServerCertificate=yes`

## Vocabulary

| Thing | Values |
|---|---|
| `LifecycleStage` | `Discovered`, `UnderReview`, `Archived`, `Deleted`, `Excluded` |
| `ObjectType` | `Application`, `Package`, `DriverPackage`, `TaskSequence`, `BootImage`, `OSImage`, `OSUpgradePackage`, `Collection`, `ConfigurationItem`, `ConfigurationBaseline`, `SoftwareUpdateGroup`, `UpdatePackage`, `Deployment` |
| `ObjectKey` | `'<ObjectType>:<ObjectId>'` (e.g. `Package:CAS0000A`, `Collection:CAS00012`, `Application:ScopeId_.../Application_<guid>`, `Deployment:16777220`, `Deployment:CAS20003`) |
| `ObjectId` | Packages/boot/OS/driver/update/TS: PackageID. Collections: CollectionID. Applications, CIs, baselines: CI **ModelName** (stable across revisions). SUGs: CI_ID. Deployments: CI AssignmentID (apps/baselines) or DeploymentID/AdvertisementID (packages/TS). |
| `Source` (events) | `Discovery`, `Review`, `Archive`, `Deletion`, `Manual` |
| `CollectionRun.Status` | `Running`, `Succeeded`, `PartiallySucceeded`, `Failed` |
| Rule `Category` | `Unreferenced`, `NotDeployed`, `Disabled`, `Retired`, `Superseded`, `Empty`, `IneffectiveDeployment`, `StaleActivity` |
| `ScriptTestResult.Outcome` | normalised to `Passed`, `Failed`, `Skipped` (anything else stored as given, max 10 chars) |

### Allowed transitions (`hk.StageTransition`)

```
Discovered  -> UnderReview      UnderReview -> Archived      Archived -> Deleted
Discovered  -> Excluded         UnderReview -> Excluded      Archived -> Excluded
Excluded    -> Discovered
```
Everything else (including same-stage and anything out of `Deleted`) is rejected with **error 50001**.
New objects are created by the collector directly in `Discovered` (event `FromStage = NULL`, `Source='Discovery'`).
`Archived -> Deleted` is normally done by the collector's reconciliation (`Actor='collector-reconciliation'`, `Source='Deletion'`)
once the object no longer exists in CM_CAS. Nothing in the website/collector ever deletes from ConfigMgr.

## Views

### `hk.vw_LifecycleSummary`
| Column | Type | Notes |
|---|---|---|
| LifecycleStage | nvarchar(20) | |
| ObjectType | nvarchar(50) | |
| ObjectCount | int | |
| TotalSizeBytes | bigint | 0 when sizes unknown |
| ProtectedCount | int | *(additive)* objects with `IsProtected = 1` |

Only (stage, type) combinations that have ≥1 object appear.

### `hk.vw_ObjectCurrentState`
| Column | Type | Notes |
|---|---|---|
| ObjectKey | nvarchar(200) | PK |
| ObjectType | nvarchar(50) | |
| ObjectId | nvarchar(100) | |
| ObjectName | nvarchar(400) | |
| SiteCode | nvarchar(3) | owning site (e.g. CAS / DEP) |
| ContentSource | nvarchar(1000) null | UNC source path where applicable |
| SizeBytes | bigint null | source size where obtainable |
| FirstDiscoveredUtc | datetime2 | |
| LastSeenUtc | datetime2 | last run in which any rule returned the object |
| LifecycleStage | nvarchar(20) | |
| StageChangedUtc | datetime2 | |
| OpenFindingCount | int | # rules whose latest successful run returned the object; 0 when stage is Deleted/Excluded |
| RuleNames | nvarchar(max) null | comma+space separated rule names from the most recent run that found the object |
| LastArchivedUtc | datetime2 null | latest ArchiveRecord |
| IsMissingFromSource | bit | *(additive)* 1 if not Deleted and LastSeenUtc is older than the latest fully `Succeeded` run |
| IsProtected | bit | *(additive)* 1 when the ConfigMgr comment/description contains `SkipAutomationRemoval` (reported as **Protected**) |
| ProtectionNote | nvarchar(400) null | *(additive)* the captured comment/description when protected |
| ProtectionCheckedUtc | datetime2 null | *(additive)* when the collector last read the comment; null if never checked |
| FolderPath | nvarchar(1000) null | *(additive)* ConfigMgr console folder from `vFolderMembers.ObjectPath` (e.g. `/Retired`, `/SCANTEST/Production`); `/` = node root; null = not yet read (or a type without console folders). Refreshed by Discover and set to `/Retired` by Archive/Retire after the folder move |

### `hk.vw_RunHistory`
| Column | Type | Notes |
|---|---|---|
| RunId | int | |
| SiteCode | nvarchar(3) | |
| SourceServer | nvarchar(255) | |
| StartedUtc | datetime2 | |
| CompletedUtc | datetime2 null | null while Running |
| DurationSeconds | int null | |
| Status | nvarchar(20) | |
| RulesSucceeded | int | |
| RulesFailed | int | |
| FindingCount | int | rows in hk.DiscoveryFinding for the run |
| Notes | nvarchar(max) null | includes per-rule failure summary |

### `hk.vw_LifecycleTimeline`
| Column | Type |
|---|---|
| EventDate | date (UTC day) |
| ToStage | nvarchar(20) |
| EventCount | int |

### `hk.vw_RuleFindings`
| Column | Type | Notes |
|---|---|---|
| RuleId | int | |
| RuleName | nvarchar(200) | = SQL file name without `.sql` |
| ObjectType | nvarchar(50) | |
| Category | nvarchar(50) | |
| IsEnabled | bit | |
| OpenFindingCount | int | objects returned by **this rule's latest successful run** whose stage is not Deleted/Excluded |
| LastRunUtc | datetime2 null | completion time of the rule's latest attempt (null = never run) |
| LastRunStatus | nvarchar(20) null | `Succeeded` / `Failed` for the latest attempt |
| LastRunId | int null | *(additive)* |
| LastObjectCount | int null | *(additive)* objects mapped in latest attempt |
| LastErrorMessage | nvarchar(max) null | *(additive)* error of latest attempt |
| SqlFileName | nvarchar(260) | *(additive)* |
| Description | nvarchar(max) | *(additive)* |

### `hk.vw_ObjectHistory`
| Column | Type |
|---|---|
| ObjectKey | nvarchar(200) |
| EventId | bigint |
| EventUtc | datetime2 |
| FromStage | nvarchar(20) null |
| ToStage | nvarchar(20) |
| Actor | nvarchar(256) |
| Source | nvarchar(20) |
| Notes | nvarchar(max) null |
| FolderPath | nvarchar(1000) null *(additive)* the object's current console folder |

### `hk.vw_ScriptTestSummary` (latest import batch only)
| Column | Type |
|---|---|
| ScriptName | nvarchar(260) |
| Category | nvarchar(20) null |
| Passed | int |
| Failed | int |
| Skipped | int |
| LastExecutedUtc | datetime2 null |
| ImportBatchUtc | datetime2 *(additive)* |

Empty until `python -m collector import-tests` has been run.

### Additive views
- `hk.vw_RuleRunResult(RunId, RuleId, RuleName, ObjectType, Status, RawRowCount, ObjectCount, DurationMs, ErrorMessage, CompletedUtc)` – per-run rule outcomes; Work Queue diagnostics include `ErrorMessage` on successful rules when warnings were recorded.
- `hk.vw_ObjectFindings(FindingId, RunId, RuleId, RuleName, ObjectKey, FoundUtc, DetailsJson, IsCurrent)` – finding drill-down; DetailsJson = the source row as a JSON object.
- `hk.vw_ArchiveRecord(ArchiveId, ObjectKey, ArchivedUtc, ArchivedBy, ContentSourcePath, MetadataJson, FolderPath)` – archive snapshots (FolderPath = the object's current console folder); the Work Queue reads the collector's optional `warning` and `errors` fields from `MetadataJson`. The JSON query requires database compatibility level 130 or later.
- `hk.vw_StageProcessRun(StageRunId, Stage, ProcessName, CollectionRunId, StartedUtc, CompletedUtc, DurationSeconds, Status, Actor, ObjectsProcessed, ObjectsFailed, Notes)` – lifecycle stage process runs (Work Queue "Process runs by stage").
- `hk.vw_RuleLatestSuccess(RuleId, RunId, CompletedUtc)`, `hk.vw_CurrentFinding(...)` – helpers.

## Procedures

### `hk.usp_TransitionStage`
```sql
EXEC hk.usp_TransitionStage
     @ObjectKey    = N'Package:CAS0000A',
     @ToStage      = N'UnderReview',      -- target stage
     @Actor        = N'EXAMPLE\someone',  -- required
     @Source       = N'Review',           -- Discovery|Review|Archive|Deletion|Manual
     @Notes        = N'optional text',
     @MetadataJson = NULL;                -- only used when @ToStage='Archived'
```
- Single transaction: updates `hk.ManagedObject` (stage + StageChangedUtc), inserts `hk.LifecycleEvent`,
  and for `Archived` inserts `hk.ArchiveRecord` (`MetadataJson` = supplied JSON, or a `FOR JSON` snapshot of the ManagedObject row when NULL).
- Returns one row: `ObjectKey, FromStage, ToStage, EventId, ArchiveId` (ArchiveId null unless Archived).
- Errors (THROW): **50001** invalid transition, **50002** object not found, **50003** bad argument (empty Actor, unknown Source, invalid JSON).
- Website note: for a *rich* archive (CM_CAS metadata snapshot) prefer `python -m collector archive <ObjectKey> --actor <name>`; calling the proc with NULL metadata stores only the hk row snapshot.

### `hk.usp_StartRun @SiteCode, @SourceServer [, @RunId OUTPUT]`
Inserts a `Running` run; returns `SELECT RunId` and sets the OUTPUT parameter.

### `hk.usp_CompleteRun @RunId, @Status, @RulesSucceeded, @RulesFailed, @Notes`
`@Status` ∈ Succeeded/PartiallySucceeded/Failed (50003 otherwise, 50002 if run missing).

### `hk.usp_UpsertDiscoveredObject` *(additive, collector only)*
Creates/refreshes a ManagedObject from a discovery row. Optional `@IsProtected` / `@ProtectionNote`
set the Protected flag (SkipAutomationRemoval); `@IsProtected = NULL` leaves the stored flag unchanged.
Optional `@FolderPath` records the console folder; NULL leaves the stored folder unchanged.

### `hk.usp_RecordStageRun @Stage, @ProcessName, @Actor, @StartedUtc, @Status [, @ObjectsProcessed, @ObjectsFailed, @CollectionRunId, @Notes]` *(additive, collector only)*
Inserts one completed `hk.StageProcessRun` row (CompletedUtc = now) and returns `SELECT StageRunId`.
`@Stage` is a lifecycle stage; `@Status` ∈ Succeeded/PartiallySucceeded/Failed (50003 otherwise, or when Actor/ProcessName is empty).
The collector records a run per discovery scan (Discovered), deletion reconciliation (Deleted), `archive` attempt (Archived)
and `--review-first` move (UnderReview). Recording is best effort and never fails the stage process.

## Tables (for reference; the site should not read them directly)
`hk.CollectionRun`, `hk.RuleDefinition`, `hk.ManagedObject`, `hk.DiscoveryFinding`, `hk.LifecycleEvent`,
`hk.ArchiveRecord`, `hk.ScriptTestResult` (contract) plus additive `hk.RuleRunResult`, `hk.StageTransition`,
`hk.StageProcessRun`.

## Security
- `hk_reader`: SELECT on every `hk` view + EXECUTE on `hk.usp_TransitionStage` (website).
- `hk_writer`: SELECT/INSERT/UPDATE/DELETE/EXECUTE on schema `hk` (collector).
No SQL logins are created by the deploy scripts.

## Deploy & run
```powershell
# Deploy (idempotent): either the wrapper ...
.\reporting\database\Deploy-ReportingDatabase.ps1 -ServerInstance 'reporting-sql.example\INSTANCE' -RunTests
# ... or per file, in order:
sqlcmd -S "reporting-sql.example\INSTANCE" -E -C -b -I -i reporting\database\000_create_database.sql
sqlcmd -S "reporting-sql.example\INSTANCE" -E -C -b -I -d ConfigMgrHousekeeping -i reporting\database\010_tables.sql   # then 020, 030, 040, 050
sqlcmd -S "reporting-sql.example\INSTANCE" -E -C -b -I -d ConfigMgrHousekeeping -i reporting\database\tests\test_usp_TransitionStage.sql

# Collector (package lives at reporting\collector\collector; run from reporting\collector)
cd reporting\collector
..\.venv\Scripts\python.exe -m collector discover
..\.venv\Scripts\python.exe -m collector import-tests [path]      # default ..\..\tests\results\latest.json
..\.venv\Scripts\python.exe -m collector archive <ObjectKey> --actor <name> [--review-first] [--no-rename]
..\.venv\Scripts\python.exe -m collector retire [--object <ObjectKey>] [--actor <name>]   # RETIRED_ prefix + Retired folder in ConfigMgr
..\.venv\Scripts\python.exe -m pytest -q
```
Set `HK_DB_CONN` and `CM_DB_CONN` to your reporting and read-only ConfigMgr connection
strings. Other overrides: `HK_SITE_CODE`, `HK_RULES_DIR`, `HK_ACTOR`.
