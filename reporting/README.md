# SCCM Lifecycle Automation – reporting site

A small local website that shows how unused and legacy ConfigMgr objects move through the
housekeeping lifecycle:

```
Discovered ──► UnderReview ──► Archived ──► Deleted
     │              │              │
     └──────────────┴──────────────┴──► Excluded ──► (back to Discovered)
```

The site reads the `ConfigMgrHousekeeping` database (schema `hk`, see
[database\CONTRACT.md](database/CONTRACT.md)). It does **not** connect to the ConfigMgr site
database (`CM_CAS`) and it never deletes anything. Deletion is done by an administrator with the
scripts in `PowerShell Scripts\`; the collector then reconciles removed objects as **Deleted**.
See the [staged PowerShell execution commands](../README.housekeeping.md#run-the-housekeeping-lifecycle-in-stages)
for discovery, archival, deletion previews, and reconciliation.

## Lifecycle model

| Stage | Meaning | Who moves it here |
|---|---|---|
| Discovered | A discovery rule (`SQL Queries\*.sql`) returned the object | collector |
| UnderReview | Someone is checking the object with its owner | site: **Start review** (`Source='Review'`) |
| Archived | Approved for removal; a snapshot is stored | site: **Archive** (`Source='Archive'`), or `python -m collector archive` |
| Deleted | The object no longer exists in ConfigMgr | collector reconciliation only |
| Excluded | Keep it; do not propose it again | site: **Exclude** (`Source='Manual'`) |

From **Excluded** the site can **Return to Discovered** (`Source='Manual'`). The site offers only
the actions allowed from the current stage and calls `hk.usp_TransitionStage`, its only write.
The proc enforces the same rules and rejects anything else with error 50001, which the site
shows as a message. The actor recorded is `REMOTE_USER` when set, otherwise `DOMAIN\USERNAME` of the
account running the site.

Archiving from the site passes `@MetadataJson = NULL`, so the proc stores a snapshot of the `hk`
row. For a fuller ConfigMgr metadata snapshot, run
`python -m collector archive "<ObjectKey>" --actor "<you>"` from `reporting\`.

### RETIRED_ prefix and Retired folder

When `python -m collector archive` succeeds, it renames the object in ConfigMgr by adding the
`RETIRED_` prefix (for example, `Legacy Viewer` becomes `RETIRED_Legacy Viewer`), moves it into a
**Retired** console folder under the object's node (for example `CAS:\Package\Retired`,
`CAS:\DeviceCollection\Retired` or `CAS:\UserCollection\Retired`; the folder is created if missing)
and stores the new name in `hk.ManagedObject`, so Archive exports match ConfigMgr. Both steps run
`PowerShell Scripts\Rename-CMArchivedObject.ps1` through `powershell.exe`, so the account needs the
ConfigMgr console and rights to modify and move the object. Pass `--no-rename` to skip both.
Software update groups and update packages are renamed but not moved (`NotSupported`).

The site has no ConfigMgr access, so objects archived on the website are renamed and moved by
`python -m collector retire` (or `Invoke-CMHousekeepingLifecycle.ps1 -Stage Retire`). It re-checks
every Archived object; `--object "<ObjectKey>"` limits it to one object and retries a failed rename or
move. Names that already have the prefix (any case) are not renamed again, and objects already in the
Retired folder are not moved again, so objects renamed before the folder move existed are moved on
the next run. Deployments have no editable name and are skipped. A rename or move failure, such as
a name longer than the ConfigMgr limit or one that is already in use, does not undo the archive. It is
recorded as a **PartiallySucceeded** or **Failed** run under *Retire rename (RETIRED_ prefix) and
Retired folder move* or the archive run.

### Console folder

Object tables (Objects, rule findings, Archive, Deletion Plan, Deletion log, and the Work Queue
transitions, deletion audits, archive exceptions and protected objects) show the object's ConfigMgr
console folder, e.g. `/Retired` or `/SCANTEST/Production` (`/` is the node root). Discover reads it from
`vFolderMembers` for every tracked object, and Archive/Retire record `/Retired` after the folder move.
The Objects table can be sorted and filtered by folder (`?f_folder=Retired`). A blank folder (—) means
it has not been read yet: redeploy the reporting database and run Discover.

## Pages

| Page | URL | Content |
|---|---|---|
| Dashboard | `/` | Stage pipeline, objects by type, protected count, pie charts per object type, reclaimable size, latest collection run, 90-day timeline, script test health |
| Work Queue | `/work-queue` | Current stage counts and links, recent process runs and stage transitions, deletion audits, scan warnings, archive exceptions, and protected objects |
| Discovery | `/discovery` | Discovery rules with open findings and run history; `/discovery/rules/<id>` lists objects per rule |
| Objects | `/objects` | Filter by stage, type, rule, protection and text; sort and page. `/objects/<ObjectKey>` shows details, history and actions |
| Archive | `/archive` | Archived objects waiting for deletion, grouped by the matching deletion script, with CSV export |
| Deletion Plan | `/deletion-plan` | Unprotected archived objects whose proposed deletion date (archive date + 30 days, UTC) is overdue or falls in the next 30 days. Protected and undated objects are excluded and counted. `/deletion-plan/export.csv` exports the plan |
| Deletion | `/deletion` | Objects reconciled as deleted, with dates and reclaimed size |
| Testing | `/testing` | Pester results from `hk.vw_ScriptTestSummary` |
| Health | `/health` | JSON: `200` when the database is reachable (`status` is `ok` or `degraded` if views are missing), `503` when it is not |

If the database or its views are not available, every page still loads and shows a banner.

### Environments (DEV, UAT, PROD)

Each environment is its own ConfigMgr hierarchy with its own `ConfigMgrHousekeeping` database, because object
keys such as `Collection:SMS00001` are only unique within a hierarchy. Pick the environment with the
**DEV / UAT / PROD** switch in the header. The choice (`?env=UAT`) is remembered for the browser session and
applies to every tab, CSV export (file names start with `dev-`, `uat-` or `prod-`), print/PDF report and
`/health`. Environments without a connection string are shown greyed out. Selecting one keeps the current
environment and shows a notice.

| Setting | Meaning |
|---|---|
| `HK_DB_CONN` / `run-site.ps1 -ConnectionString` | Default environment database (UAT) |
| `HK_DB_CONN_DEV`, `HK_DB_CONN_UAT`, `HK_DB_CONN_PROD` / `-DevConnectionString`, `-ProdConnectionString` | Database per environment |
| `HK_SITE_DEV`, `HK_SITE_UAT`, `HK_SITE_PROD` / `-DevSiteCode`, `-UatSiteCode`, `-ProdSiteCode` | Site code shown next to the environment. UAT defaults to `CAS` |
| `HK_DEFAULT_ENV` | Environment shown first (default `UAT`) |
| `HK_RESOURCES_XML` | Resources file (default `..\Library\Resources.xml`) |

Any environment without a connection string or site code above is read from the `dev=""`, `uat=""` or
`prod=""` nodes in [Resources.xml](../Library/Resources.sample.xml): the `reportingsql` node gives the
reporting server, and the ConfigMgr site node gives the site code. Without a `reportingsql`
node, `ConfigMgrHousekeeping` on the site node's `sqlserver` is used. Environments differ by server only:
the site, collector and `Resources.xml` reader all refuse any reporting database other than
`ConfigMgrHousekeeping`, because that is the only database `Deploy-ReportingDatabase.ps1` and
`Reset-ToBaseline.sql` deploy and reset.

Lifecycle actions on object pages are only offered in the default environment; other environments are
read-only on the site.

### Exports and branding

Every report page has **Export CSV** and **Print / Save as PDF** buttons. CSV uses the page's current
filters (`?format=csv`); pages with several tables export `Section, Record, Field, Value` rows. If any
data is unavailable the export returns `503` instead of a partial file. **Print / Save as PDF** opens a
print layout (`?format=print`) without navigation or forms; use the browser's *Save as PDF* printer.
The Deletion Plan never schedules or performs deletions. Its **Last deletion outcome** column and CSV
show recorded results for the current archive, regardless of object type. Select an object to read the
failure or skip reason and see dependencies and deployments saved in its archive snapshot. Snapshot
details are not live; confirm them in ConfigMgr before changing any dependencies. Older failures
omitted from saved process notes cannot be recovered by the report.

The Barclays-style theme is `SCCM\theme.css`, served at `/branding/theme.css`; nothing else in `SCCM\`
is served, and `SCCM\reference\` must stay outside the web root. `app\static\branding.js` adapts
`SCCM\demo.js`: it adds an *overdue and due today* filter to the Deletion Plan and a print button
to the print layout. Both controls are hidden until the script runs. Browsers only run the script
if the Content-Security-Policy in `app\__init__.py` allows `script-src 'self'` (it is `'none'` by
default). Without that, the site works the same, just without those two controls.

### Work Queue

The Work Queue is read-only. The stage cards open the filtered object lists. **Process runs by
stage** lists up to 20 recent process runs for each lifecycle stage from `hk.vw_StageProcessRun`,
together with the recent transitions into that stage:

| Stage | Process run recorded by |
|---|---|
| Discovered | `python -m collector discover` (discovery scan) |
| Under review | `python -m collector archive --review-first` |
| Archived | `python -m collector archive` (every attempt, including refused or failed ones) and `python -m collector retire` (*Retire rename (RETIRED_ prefix) and Retired folder move*) |
| Deleted | Deletion reconciliation inside `python -m collector discover` |
| Excluded | None; exclusions and restores are manual site actions, shown as transitions |

Review and archive actions taken on the website are shown as transitions, not process runs. The
section also lists up to 20 collection runs; their notes include run-level and reconciliation
diagnostics. Databases deployed before `hk.vw_StageProcessRun` existed show the process runs as
unavailable until the database scripts are re-applied.

Deletion audits are the recorded transitions to **Deleted**. They do not prove which script ran
or whether content files were removed. Scan warnings include diagnostics from successful as well
as failed rules. Archive exceptions show warnings and section errors captured in stored metadata
snapshots, followed by archive runs that failed or completed with issues.

### Dashboard pie charts

**Lifecycle status by object type** shows one pie each for Collections, Task sequences, Packages
and Applications, with a slice per lifecycle stage (Discovered, Under review, Archived, Deleted,
Excluded) and a **Protected** slice. Protected objects are counted in the Protected slice instead of
their stage; Deleted objects always stay in Deleted. Legend entries link to the filtered object list.

### Protected objects (SkipAutomationRemoval bypass)

Owners mark an object to be left alone by putting `SkipAutomationRemoval` (any case) in its
ConfigMgr comment or description:

| Object type | ConfigMgr field read by the collector |
|---|---|
| Collection | Comment (`v_Collections.CollectionComment`) |
| Task sequence, package and other package types | Description (`v_Package.Description`) |
| Application | Administrator comments (`v_LocalizedCIProperties.Description`, any locale) |

`python -m collector discover` captures the flag for every object a rule returns, and refreshes
it for every other tracked object that is not Deleted. The comment is stored in
`hk.ManagedObject.ProtectionNote`. If a lookup fails, the flag is left unchanged and the run notes
say so. The site shows a **Protected** badge and the captured comment on object lists, the object
page, the Work Queue (**Protected objects**) and the dashboard, and `/objects?protected=1` lists
them. The site disables Review and Archive actions for Protected objects, and the server rejects
direct requests for those transitions. Manual Exclude and Restore actions remain available.
The protection flag is not enforced by `collector archive` or the deletion scripts; verify the
Protected badge before running those tools.

### Archive CSV and the deletion scripts

`/archive/export.csv` exports all archived objects. `/archive/export.csv?group=<group>` exports one
group and adds the column names that the matching script reads:

| Object type | Script (`PowerShell Scripts\`) | Extra CSV columns |
|---|---|---|
| Application | `Delete-CMApplicationsAndContentSource.ps1` | `Name` |
| Package | `Delete-CMPackagesAndContentSource.ps1` | `Name`, `PackageID` |
| DriverPackage | `Delete-CMDriverPackagesAndContentSource.ps1` | `Name`, `PackageID` |
| TaskSequence | `Delete-CMTaskSequences.ps1` | `Name`, `PackageID` |
| ConfigurationItem | `Delete-CMComplianceItems.ps1` | `Name` |
| ConfigurationBaseline | `Delete-CMComplianceBaselines.ps1` | `Name` |
| Deployment (application) | `Delete-CMApplicationDeployments.ps1` | `SoftwareName`, `AssignmentID` |
| Deployment (package) | `Delete-CMPackageDeployments.ps1` | `SoftwareName`, `DeploymentID` |
| Deployment (task sequence) | `Delete-CMTaskSequenceDeployments.ps1` | `TaskSequence`, `DeploymentID` |
| Deployment (compliance baseline) | `Delete-CMComplianceBaselineDeployments.ps1` | `Baseline`, `AssignmentID` |

The deployment kind is taken from the discovery rule that found the deployment. Other types,
such as collections, boot images and software update groups, have no script in this repository.
Some scripts read a hard-coded name list instead of a CSV. Review the export before you use it.
Cells that start with `=`, `+`, `-` or `@` get a leading `'` so spreadsheet programs do not run
them as formulas. The site only gives this guidance; it never runs a script.

## Setup

Requirements: Windows, Python 3.11 (`py -3.11`), and ODBC Driver 18 for SQL Server. The account
that runs the site needs the `hk_reader` role in `ConfigMgrHousekeeping`.

```powershell
cd C:\Projects\ConfigMgrHousekeeping\reporting
py -3.11 -m venv .venv                     # skipped by run-site.ps1 if it exists
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
```

## Run

```powershell
.\run-site.ps1                 # http://127.0.0.1:5080/; connects using ..\Library\Resources.xml
.\run-site.ps1 -Port 8080
.\run-site.ps1 -Demo           # in-memory sample data, no SQL Server needed
```

`run-site.ps1` creates the venv if needed, installs `requirements.txt`, and runs
`python -m app` (waitress). Stop it with Ctrl+C.
By default, the site connects to the reporting database in `Library\Resources.xml`
(see [Environments](#environments-dev-uat-prod)) using the Windows identity running PowerShell.
To use a different instance, set `HK_DB_CONN` or pass `-ConnectionString` (which takes precedence).
Restart the site after changing the connection. Without either, or `Resources.xml`, the launcher stops
with an error.

### Reset to a greenfield baseline

[Reset-ToBaseline.sql](database/Reset-ToBaseline.sql) deletes every row in the reporting tables (runs,
objects, findings, lifecycle events, archives, stage process runs, test results and rules), restarts the
identity columns at 1, and restores the baseline lifecycle stages. The schema, views, procedures and roles
are kept. Take a backup first if you may need the history.

For a complete UAT test reset, run the wrapper from the repository root:

```powershell
.\reporting\Reset-UAT.ps1 -EppMockDatabase SPDW_Staging
```

Pass the name of a dedicated mock database on the UAT SCCM SQL instance. The wrapper does not use the
configured EPP source as a write target. After confirmation, it refreshes the mock data with new random
statuses for UAT SCCM packages and applications, then resets UAT reporting history and re-seeds discovery
rules. Use `-WhatIf` to preview both targets without changing them. Back up the reporting database first if
its history may be needed. Afterward, run the UAT Discover stage to repopulate reporting objects. For EPP
testing, make sure UAT's collector is configured to read the dedicated mock database.

To reset only the reporting database without refreshing EPP statuses, use:

```powershell
cd .\reporting\database
.\Deploy-ReportingDatabase.ps1 -ResetToBaseline            # UAT server from Resources.xml; asks to confirm
.\Deploy-ReportingDatabase.ps1 -ResetToBaseline -Environment PROD
```

The deploy script runs the reset, then reapplies `000`–`050`, which re-seeds the discovery rules. The
next `Invoke-CMHousekeepingLifecycle.ps1 -Stage Discover` brings objects back in as Discovered. To run
the script yourself in SSMS, first run
`EXEC sys.sp_set_session_context @key = N'hk.ConfirmReset', @value = N'RESET ConfigMgrHousekeeping';`
in the same session (the script refuses to run without it), then run `050_seed_rules.sql`.

### Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `HK_DB_CONN` | From `Library\Resources.xml` | pyodbc connection string. A `CM_*` database is refused. |
| `HK_HOST` | `127.0.0.1` | Bind address. The site has no login, so keep it on localhost. |
| `HK_PORT` | `5080` | Port |
| `HK_SECRET_KEY` | random at startup | Session and CSRF signing key. Set it to keep sessions across restarts. |
| `HK_DB_TIMEOUT` | `5` | Login timeout in seconds |
| `HK_PAGE_SIZE` | `50` | Rows per page on the Objects page |
| `HK_DEMO` | unset | `1` serves sample data instead of the database |

## Security

- Binds to `127.0.0.1` by default. Flask debug mode is off.
- All POSTs need a session CSRF token. The only POST is the lifecycle action form.
- Jinja autoescaping is on. The Content-Security-Policy blocks scripts and external assets. The
  charts are server-rendered SVG, so the site loads nothing from the internet.
- SQL uses parameters only. Sort columns come from a fixed list.

## Tests

```powershell
cd C:\Projects\ConfigMgrHousekeeping\reporting
.\.venv\Scripts\python.exe -m pytest app\tests -q
```

The tests use the in-memory `DemoRepository` and a failing repository. They cover routing,
filter and sort allow-lists, allowed actions, CSRF rejection, CSV export, and behaviour when the
database is down. They do not need SQL Server.

## Layout

```
reporting\
  run-site.ps1          start script (waitress)
  requirements.txt
  app\
    __init__.py         create_app(): config, CSRF, filters, security headers
    __main__.py         python -m app  -> waitress
    config.py           environment variables, CM_* guard
    data.py             SqlRepository: parameterized queries over the hk views + usp_TransitionStage
    lifecycle.py        stages, allowed actions, deletion-script mapping
    views.py            routes
    demo.py             in-memory repository (tests, HK_DEMO=1)
    templates\  static\  tests\
```
