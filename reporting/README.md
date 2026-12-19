# ConfigMgr Housekeeping – reporting site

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

## Pages

| Page | URL | Content |
|---|---|---|
| Dashboard | `/` | Stage pipeline, objects by type, reclaimable size, latest collection run, 90-day timeline, script test health |
| Discovery | `/discovery` | Discovery rules with open findings and run history; `/discovery/rules/<id>` lists objects per rule |
| Objects | `/objects` | Filter by stage, type, rule and text; sort and page. `/objects/<ObjectKey>` shows details, history and actions |
| Archive | `/archive` | Archived objects waiting for deletion, grouped by the matching deletion script, with CSV export |
| Deletion | `/deletion` | Objects reconciled as deleted, with dates and reclaimed size |
| Testing | `/testing` | Pester results from `hk.vw_ScriptTestSummary` |
| Health | `/health` | JSON: `200` when the database is reachable (`status` is `ok` or `degraded` if views are missing), `503` when it is not |

If the database or its views are not available, every page still loads and shows a banner.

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
.\run-site.ps1                 # http://127.0.0.1:5080/; set HK_DB_CONN first
.\run-site.ps1 -Port 8080
.\run-site.ps1 -Demo           # in-memory sample data, no SQL Server needed
```

`run-site.ps1` creates the venv if needed, installs `requirements.txt`, and runs
`python -m app` (waitress). Stop it with Ctrl+C.
For live data, set `HK_DB_CONN` or pass `-ConnectionString` with your reporting
SQL instance. The server below is a placeholder.

### Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `HK_DB_CONN` | `Driver={ODBC Driver 18 for SQL Server};Server=reporting-sql.example\INSTANCE;Database=ConfigMgrHousekeeping;Trusted_Connection=yes;TrustServerCertificate=yes;` | pyodbc connection string. A `CM_*` database is refused. |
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
