# ConfigMgr Housekeeping

This page documents the local read-only report. See the [upstream README](README.md)
for the imported ConfigMgrCleanup collection, which includes scripts that can
delete Configuration Manager objects or content.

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
