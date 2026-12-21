# ConfigMgr Housekeeping

This page documents the staged lifecycle runner and the local read-only report. See the [upstream README](README.md)
for the imported ConfigMgrCleanup collection, which includes scripts that can
delete Configuration Manager objects or content.

## Run the housekeeping lifecycle in stages

Run these commands from the repository root in Windows PowerShell 5.1. The
[lifecycle runner](Invoke-CMHousekeepingLifecycle.ps1) runs one stage at a time
so you can review results before continuing. Discovery and archival require
the [reporting database and collector](reporting/database/CONTRACT.md#deploy--run),
ODBC Driver 18, and an account with reporting write access and ConfigMgr SQL read access.
Connections come from [Library\Resources.xml](Library/Resources.sample.xml): copy
`Resources.sample.xml` to `Resources.xml` (git-ignored) and fill in the ConfigMgr site node
(`site`, `sccmserver`, `sqlserver`, `sccmsqldbname`) and optional `reportingsql` node for each
environment (`dev=""`, `uat=""`, `prod=""`). Pick one with `-Environment` (default `UAT`).
`reportingsql` sets the reporting server only; its `sqldbname`, if given, must be
`ConfigMgrHousekeeping`, the database the deploy and reset scripts manage.
`HK_DB_CONN` and `CM_DB_CONN`, when set in the session, take precedence. For `-Stage Delete`,
the runner also passes the ConfigMgr SQL server and database to the content-source scripts
(`CM_SQL_SERVER`, `CM_SQL_DATABASE`), replacing their placeholder values.

To determine the CAS SQL settings, use [Get-CMCasSqlSettings.ps1](Get-CMCasSqlSettings.ps1).
It looks up the source endpoint from the latest successful run using `HK_DB_CONN`
(or, when that is not set, from the `-Environment` site in `Resources.xml`),
then verifies the CAS identity and SQL connection with Windows authentication.
It only reads the databases and does not change environment variables:

```powershell
# Uses HK_DB_CONN if set, otherwise the UAT site in Library\Resources.xml.
$cas = .\Get-CMCasSqlSettings.ps1 -SiteCode CAS
$cas | Format-List
$env:CM_DB_CONN = $cas.CM_DB_CONN
$env:HK_SITE_CODE = $cas.SiteCode
```

For a first run or after a move, pass `-SqlServer 'configmgr-sql.example\INSTANCE'`
to skip the history lookup. The expected database is `CM_<site code>` unless you
pass `-Database`. The CAS SQL certificate must be trusted by Windows.

```powershell
# One-time collector setup (omit venv creation if it already exists)
py -3.11 -m venv .\reporting\.venv
& .\reporting\.venv\Scripts\python.exe -m pip install -r .\reporting\collector\requirements.txt

# Without Resources.xml, set the connections instead (replace the example values):
# $env:HK_DB_CONN = 'Driver={ODBC Driver 18 for SQL Server};Server=reporting-sql.example;Database=ConfigMgrHousekeeping;Trusted_Connection=yes;'
# $env:CM_DB_CONN = 'Driver={ODBC Driver 18 for SQL Server};Server=configmgr-sql.example;Database=CM_XYZ;Trusted_Connection=yes;ApplicationIntent=ReadOnly;'
# $env:HK_SITE_CODE = 'XYZ'

# 1. Discover candidates and record findings (add -Environment PROD for another environment).
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Discover

# 2. In the reporting site, choose Start review on each candidate you intend to archive.
#    Once approved for removal, archive it by its exact ObjectKey from the site.
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -ObjectKey 'Package:XYZ00001' -Actor "$env:USERDOMAIN\$env:USERNAME"

# Or archive a tracked collection by ID. Add -WhatIf to verify the target without running it.
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -CollectionId 'XYZ00002' -Actor "$env:USERDOMAIN\$env:USERNAME"

# Or archive a tracked task sequence with a snapshot of its direct associations.
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -TaskSequenceId 'XYZ00003' -Actor "$env:USERDOMAIN\$env:USERNAME"

# Or archive every approved candidate at once: all UnderReview objects that are not Protected.
# Discovered objects are left alone. -Actor defaults to you; -WhatIf lists what would be archived.
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -Environment UAT -WhatIf
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -Environment UAT

# Objects archived from the reporting site (or whose rename/move failed) get the RETIRED_
# prefix and are moved into the Retired console folder here.
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Retire -Actor "$env:USERDOMAIN\$env:USERNAME"
```

Archived means approved for removal, not backed up. Archival snapshots metadata;
it does not copy content files or remove anything from ConfigMgr. A successful
Archive renames the object in ConfigMgr with the `RETIRED_` prefix (for example
`RETIRED_Legacy Viewer`) and moves it into a `Retired` folder under its console
node (for example `Package\Retired` or `DeviceCollection\Retired`, created if
missing) using `PowerShell Scripts\Rename-CMArchivedObject.ps1`,
so run it where the ConfigMgr console is installed with rights to modify and move the
object. Name-based deletion inputs must use the `RETIRED_` name; Archive exports
use it once the object has been renamed. Discovery queries ConfigMgr read-only but writes findings to the reporting database.
If the collector fails, check the last diagnostic before the runner's exit-code
message for the connection, permission, or query error.

Collection archives require the collection to be tracked and **Under review**.
The metadata snapshot captures direct associations: membership rules and member
resource IDs, limiting and include/exclude collection relationships, targeted
deployments, collection settings, maintenance windows, and a count of collection
variables (not their values). Only the selected collection changes stage and
gets the `RETIRED_` prefix. Related collections, deployments, and the software
they reference are not changed. Protected and built-in collections are refused.
If a snapshot section cannot be read, the collector refuses the archive and
records the failed section in the Work Queue's archive process run.

Collections are tracked by their collection ID (`v_Collections.SiteID`, for
example `Collection:CAS00046`). Earlier versions stored the internal
`v_Collections.CollectionID` number (`Collection:46`), which ConfigMgr cmdlets
cannot find. Discover, Archive, Retire and Delete re-key those records before
they do anything else, keeping
their findings, lifecycle history and archive records; if the collection was
already re-discovered under its new key, the records are merged and the later
lifecycle stage is kept (an Excluded record is left Excluded). A legacy key passed
to `--object` (for example `Collection:46`) is mapped to its new key.
Reconcile skips any record it could not re-key.
The relationship query requires `vSMS_CollectionDependencies`
(`SourceCollectionID`, `DependentCollectionID`, and `RelationshipType`), as shown in
[Microsoft's ConfigMgr SQL example](https://learn.microsoft.com/en-us/answers/questions/68690/how-can-i-find-what-collections-a-collection-is-a).

Task sequence archives likewise require **Under review**. Use `-TaskSequenceId`
or `-ObjectKey 'TaskSequence:XYZ00003'`. The snapshot captures the assigned boot
image, package and application references (including child task sequence
references exposed by ConfigMgr), parent task sequence references, deployments,
and their target collections. It does not recursively expand child task sequences
or resolve references chosen at runtime. The collector refuses a protected task
sequence or an incomplete snapshot. Only the selected task sequence is archived
and renamed; no associated object or content is changed.

### 3. Preview and delete an approved batch

#### Delete every due archived object (from the reporting database)

With no `-Group`, Delete reads the reporting database. It covers every **Archived** object
that is not Protected and was archived at least 30 days ago, which is the same list as the
**Deletion Plan** tab once those objects are due. Without `-Apply` it only lists them. With
`-Apply` and confirmation, each object is deleted from ConfigMgr by
[Remove-CMArchivedObject.ps1](PowerShell%20Scripts/Remove-CMArchivedObject.ps1) and moved
to **Deleted**. A single process run is recorded on the Work Queue tab.

- Before deleting, the script re-reads the object's comment or description. If it contains
  `SkipAutomationRemoval`, the object is skipped.
- Applications and standard packages are re-checked against EPP
  (`dbo.spdw_vwSFSoftwarePackages` in the `<spdwsql>` database from `Library\Resources.xml`, or
  `EPP_DB_CONN`). One whose EPP Status is not `Retired` is skipped. If EPP is configured but
  can't be read, every due application and package is held back and reported as failed.
  Objects with no EPP record are deleted as normal. The Discover rules *Applications Retired in
  EPP* and *Standard Packages Retired in EPP* bring EPP-Retired objects into the lifecycle; see
  [reporting/epp-mock/README.md](reporting/epp-mock/README.md).
- Objects already missing from ConfigMgr are left for Reconcile to mark Deleted.
- Content source folders are **not** deleted.
- Deployments are not deleted; use the `-Group` deployment scripts below.
- ConfigMgr refuses to delete objects that are still deployed or referenced, so remove
  those dependencies first. These objects are reported as failed, and the rest of the run
  continues.

`-Actor` defaults to the current user.

For testing, `-RetentionDays N` (0–3650) overrides the 30-day retention; `0` makes every archived,
unprotected object due now. The override is printed as a warning and recorded in the Delete stage
run notes and each object's Deleted event. Protected objects are still skipped.

```powershell
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Environment UAT          # preview the due objects
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Environment UAT -Apply   # delete them
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Environment UAT -RetentionDays 0          # preview, ignoring retention
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Environment UAT -RetentionDays 0 -Apply   # delete now (testing)
```

#### Delete a prepared group (deletion scripts with configured inputs)

Export **one group at a time** from the reporting site's **Archive** page.
Prepare the corresponding script's input as listed below. For scripts that use a
name list, replace the sample values in the script with the approved `Name`
values. For scripts that query content sources, set `$script:dataSource`,
`$script:database`, and `$PackageSource` to the intended SQL server, site
database, and share. Check the target site: the deletion scripts use the
Configuration Manager console module and expect a single `CMSITE` drive.

The runner does not query archival approval during deletion. Review the
configured inputs against the Archive export, confirm dependencies have been
addressed, and back up any content you may need. Process approved deployments
before their objects, approved task sequences before objects they reference,
and approved compliance baselines before their configuration items. These
commands are **previews**; run only the groups you prepared:

```powershell
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group ApplicationDeployment
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group PackageDeployment
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group TaskSequenceDeployment
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group ComplianceBaselineDeployment
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group TaskSequence
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group Application
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group Package
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group DriverPackage
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group ComplianceBaseline
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group ComplianceItem
```

| Group | Input used by the deletion script |
|---|---|
| ApplicationDeployment | `C:\Temp\App Deployments to Delete.csv` |
| PackageDeployment | `C:\Temp\Pkg Deployments to Delete.csv` |
| TaskSequenceDeployment | `C:\Temp\Task Sequence Deployments to Delete.csv` |
| ComplianceBaselineDeployment | `C:\Temp\Compliance Baseline Deployments to Delete.csv` |
| TaskSequence | `$TaskSequencesToDelete` in [Delete-CMTaskSequences.ps1](PowerShell%20Scripts/Delete-CMTaskSequences.ps1) |
| Application | `$ApplicationsToDelete` in [Delete-CMApplicationsAndContentSource.ps1](PowerShell%20Scripts/Delete-CMApplicationsAndContentSource.ps1) |
| Package | `C:\Temp\PackagesToDelete.csv` |
| DriverPackage | `C:\Temp\Driver Packages To Delete.csv` |
| ComplianceBaseline | `$ComplianceBaselinesToDelete` in [Delete-CMComplianceBaselines.ps1](PowerShell%20Scripts/Delete-CMComplianceBaselines.ps1) |
| ComplianceItem | `$ComplianceItemsToDelete` in [Delete-CMComplianceItems.ps1](PowerShell%20Scripts/Delete-CMComplianceItems.ps1) |

After reviewing the preview, add `-Apply` and confirm the batch. Application,
package, and driver package deletion can also remove eligible source folders.
Review the deletion script's per-item results before advancing; the runner
does not treat a returned script as proof that every item was deleted.

```powershell
# Example: execute the exact package batch you previewed.
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group Package -Apply

# 4. Run discovery again and reconcile removals.
.\Invoke-CMHousekeepingLifecycle.ps1 -Stage Reconcile
```

Reconcile runs the same collector pass as Discover. It marks archived objects
**Deleted** in reporting only after the collector verifies they are absent from
ConfigMgr. The separate orphaned package-source scan and cleanup are not part
of this archive-based workflow.

## Retired application report

Open Windows PowerShell from the Configuration Manager console and switch to
your site drive. Run the script by its filesystem path:

```powershell
Set-Location 'XYZ:\'
& 'C:\Projects\ConfigMgrHousekeeping\Get-CMRetiredApplicationReport.ps1'
```

Replace `XYZ` with your site code. The report lists visible retired applications
and includes deployment, dependent task sequence, and dependent deployment type
counts. Retirement is not proof that an application is safe to remove. The
script does not remove applications, deployments, or content.

To save the same report as CSV, use an explicit filesystem path:

```powershell
& 'C:\Projects\ConfigMgrHousekeeping\Get-CMRetiredApplicationReport.ps1' |
    Export-Csv -LiteralPath 'C:\Projects\ConfigMgrHousekeeping\retired-applications.csv' -NoTypeInformation
```

## Lifecycle test data

`PowerShell Scripts\New-CMLifecycleTestData.ps1` creates a test set in the site
(CAS) for exercising each lifecycle stage. Every name starts with `-Prefix`
(default `HKTEST`):

- **Collection set.** `HKTEST Lifecycle Collection` has 0 members and Available
  deployments of active, retired, already-`RETIRED_` and protected applications
  and packages. `HKTEST Protected Collection` has `SkipAutomationRemoval` in its
  comment.
- **Task sequence set.** `HKTEST Lifecycle TaskSequence` is not deployed. Its
  steps install an active and a retired application and an active and a
  `RETIRED_` package. `HKTEST Protected TaskSequence` has
  `SkipAutomationRemoval` in its description.
- **Controls.** One application and one package are neither deployed nor
  referenced by a task sequence.

The script reads the site from `Library\Resources.xml` for `-Environment`
(default UAT), or from `-SiteCode` and `-SiteServer`. It refuses PROD unless you
pass `-AllowProduction`. Re-running it reuses existing objects, including ones
the Archive stage has already renamed `RETIRED_`.

When it finishes, it writes a manifest CSV listing each object's status and the
expected discovery rule and archive result. It also prints the Discover, Archive
(`-CollectionId` and `-TaskSequenceId`) and Retire commands to run next.

```powershell
& '.\PowerShell Scripts\New-CMLifecycleTestData.ps1' -Environment UAT -WhatIf
& '.\PowerShell Scripts\New-CMLifecycleTestData.ps1' -Environment UAT
# Remove the whole test set (task sequences, deployments, apps, packages, collections)
& '.\PowerShell Scripts\New-CMLifecycleTestData.ps1' -Environment UAT -Remove
```

Packages have no native retired state. In this tool, a package counts as
retired when its name starts with `RETIRED_`.

## Local test

From the project directory, run `.\Test-RetiredApplicationReport.ps1`.
It uses mock ConfigMgr data and does not connect to a site.

## Delete scripts: safety behaviour

The scripts in `PowerShell Scripts\` that remove objects or content support
`-WhatIf` and `-Confirm`. Preview a run first, for example:

```powershell
& '.\PowerShell Scripts\Delete-CMPackagesAndContentSource.ps1' -WhatIf
```

- Names are matched exactly. A name that matches several objects (wildcards
  or duplicate names) is skipped.
- A content source folder is deleted only if it is non-empty, appears exactly
  once in the ConfigMgr content source list, and no other content uses a
  parent or child folder of it. Paths are compared as plain strings.
- RMDIR failures are reported from the process exit code.
- `Delete-CMPackageDeployments.ps1` reads the `DeploymentID` column and also
  accepts `AssignmentID`.

Run `.\tests\Invoke-HousekeepingTests.ps1 -SkipSql -SkipLiveFileSystem` for
offline validation. To run read-only SQL and share checks, pass your
`-SqlServer`, `-Database`, `-SiteCode`, and `-PackageSourceShare` instead of
using the example endpoints.
