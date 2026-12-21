#Requires -Version 5.1
<#
.SYNOPSIS
    Runs one stage of the ConfigMgr housekeeping lifecycle.

.DESCRIPTION
    Run Discover, move approved objects to UnderReview in the reporting site, then run
    Archive. With no -ObjectKey, -CollectionId or -TaskSequenceId, Archive processes every
    UnderReview object in the reporting database that is not Protected (SkipAutomationRemoval),
    one at a time; Discovered objects are never archived. -Actor defaults to the current user.
    Use -WhatIf to list the objects a bulk Archive would process. A successful Archive renames the object in
    ConfigMgr with the RETIRED_ prefix and moves it into the Retired console folder; run Retire to do this
    for objects archived from the reporting site (or to retry a failed rename or move). With no -Group, Delete lists every Archived
    object that is not Protected and was archived at least 30 days ago (the Deletion Plan); add -Apply
    to delete them from ConfigMgr and move them to Deleted. -RetentionDays overrides the 30 days for
    testing (0 = every archived object is due); the override is recorded in the Delete stage run. Each object's comment or description is
    re-checked for SkipAutomationRemoval first, and content source folders are not deleted. With -Group,
    Delete runs the existing deletion script with the inputs configured in it: prepare it from the
    matching Archive export, preview Delete, then use -Apply to run it.
    Run Reconcile to identify archived objects no longer present in ConfigMgr.
    Connections come from HK_DB_CONN and CM_DB_CONN when they are set in this session;
    otherwise from the -Environment (default UAT) nodes in Library\Resources.xml. For Delete,
    Resources.xml also supplies CM_SQL_SERVER and CM_SQL_DATABASE to the content-source scripts.
    The <spdwsql> node supplies EPP_DB_CONN (the EPP staging database): Discover then flags
    applications and packages whose EPP Status is Retired, and Delete re-checks the EPP status of
    every application and package before deleting it.

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Discover

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Discover -Environment PROD

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -Environment UAT -WhatIf

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -Environment UAT

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -ObjectKey 'Package:XYZ00001' -Actor "$env:USERDOMAIN\$env:USERNAME"

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -CollectionId 'XYZ00001' -Actor "$env:USERDOMAIN\$env:USERNAME"

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -TaskSequenceId 'XYZ00001' -Actor "$env:USERDOMAIN\$env:USERNAME"

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Retire -Actor "$env:USERDOMAIN\$env:USERNAME"

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Environment UAT

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Environment UAT -Apply

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Environment UAT -RetentionDays 0 -Apply

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group Package

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Delete -Group Package -Apply

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Reconcile
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Discover', 'Archive', 'Retire', 'Delete', 'Reconcile')]
    [string]$Stage,

    [string]$ObjectKey,
    [string]$Actor,

    [ValidateSet('ApplicationDeployment', 'PackageDeployment', 'TaskSequenceDeployment',
        'ComplianceBaselineDeployment', 'TaskSequence', 'Application', 'Package',
        'DriverPackage', 'ComplianceBaseline', 'ComplianceItem')]
    [string]$Group,
    [switch]$Apply,

    [ValidateRange(0, 3650)]
    [int]$RetentionDays,

    [string]$PythonPath = (Join-Path $PSScriptRoot 'reporting\.venv\Scripts\python.exe'),

    [ValidatePattern('\A[A-Za-z0-9]{8}\z')]
    [string]$CollectionId,

    [ValidatePattern('\A[A-Za-z0-9]{8}\z')]
    [string]$TaskSequenceId,

    [ValidateSet('DEV', 'UAT', 'PROD')]
    [string]$Environment = 'UAT',

    [string]$ResourcesPath = (Join-Path $PSScriptRoot 'Library\Resources.xml')
)

$ErrorActionPreference = 'Stop'

function Use-HKResourceSettings {
    # Fills unset HK_DB_CONN, CM_DB_CONN, CM_SQL_SERVER, CM_SQL_DATABASE, HK_SITE_CODE, HK_SITE_SERVER
    # and EPP_DB_CONN from Library\Resources.xml. Returns the names it set so they can be cleared afterwards.
    $reader = Join-Path $PSScriptRoot 'Library\Resources.ps1'
    if (-not (Test-Path -LiteralPath $reader -PathType Leaf) -or -not (Test-Path -LiteralPath $ResourcesPath -PathType Leaf)) {
        return @()
    }
    . $reader
    $resource = Get-HKResource -Environment $Environment -Path $ResourcesPath
    Write-Verbose "Using $Environment resources from '$ResourcesPath': site $($resource.SiteCode) on $($resource.SiteServer)."
    @(Set-HKConnectionEnvironment -Resource $resource)
    if ([string]::IsNullOrWhiteSpace($env:HK_ENVIRONMENT)) { $env:HK_ENVIRONMENT = $Environment; 'HK_ENVIRONMENT' }
}

if ($Stage -notin 'Archive', 'Retire', 'Delete' -and $PSBoundParameters.ContainsKey('Actor')) {
    throw '-Actor is only valid with -Stage Archive, Retire or Delete.'
}
if ($Stage -notin 'Archive', 'Retire' -and $PSBoundParameters.ContainsKey('ObjectKey')) {
    throw '-ObjectKey is only valid with -Stage Archive or Retire.'
}
if ($PSBoundParameters.ContainsKey('CollectionId') -and ($Stage -ne 'Archive' -or $PSBoundParameters.ContainsKey('ObjectKey'))) {
    throw '-CollectionId can only be used with -Stage Archive and cannot be combined with -ObjectKey.'
}
if ($PSBoundParameters.ContainsKey('TaskSequenceId') -and
    ($Stage -ne 'Archive' -or $PSBoundParameters.ContainsKey('ObjectKey') -or $PSBoundParameters.ContainsKey('CollectionId'))) {
    throw '-TaskSequenceId can only be used with -Stage Archive and cannot be combined with -ObjectKey or -CollectionId.'
}
if ($Stage -ne 'Delete' -and ($PSBoundParameters.ContainsKey('Group') -or $Apply)) {
    throw '-Group and -Apply are only valid with -Stage Delete.'
}
if ($PSBoundParameters.ContainsKey('RetentionDays') -and ($Stage -ne 'Delete' -or $Group)) {
    throw '-RetentionDays is only valid with -Stage Delete (without -Group).'
}

if ($Stage -eq 'Delete' -and $Group) {
    if ($PSBoundParameters.ContainsKey('Actor')) { throw '-Actor cannot be combined with -Group: the deletion scripts do not record an actor.' }
    $scripts = @{
        ApplicationDeployment        = 'Delete-CMApplicationDeployments.ps1'
        PackageDeployment            = 'Delete-CMPackageDeployments.ps1'
        TaskSequenceDeployment       = 'Delete-CMTaskSequenceDeployments.ps1'
        ComplianceBaselineDeployment = 'Delete-CMComplianceBaselineDeployments.ps1'
        TaskSequence                 = 'Delete-CMTaskSequences.ps1'
        Application                  = 'Delete-CMApplicationsAndContentSource.ps1'
        Package                      = 'Delete-CMPackagesAndContentSource.ps1'
        DriverPackage                = 'Delete-CMDriverPackagesAndContentSource.ps1'
        ComplianceBaseline           = 'Delete-CMComplianceBaselines.ps1'
        ComplianceItem               = 'Delete-CMComplianceItems.ps1'
    }

    $scriptPath = Join-Path $PSScriptRoot "PowerShell Scripts\$($scripts[$Group])"
    $preview = -not $Apply -or $WhatIfPreference
    if (-not $preview -and -not $PSCmdlet.ShouldProcess($scriptPath, 'Run deletion with the inputs configured in this script')) {
        return
    }

    Write-Warning 'The deletion script uses its configured inputs. It does not check the reporting database for archival approval.'
    $resourceVars = @(Use-HKResourceSettings)
    Push-Location
    try {
        & $scriptPath -WhatIf:$preview -Confirm:$false
    }
    finally {
        Pop-Location
        foreach ($name in $resourceVars) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    }
    return
}

$collectorArgs = @('discover')
$target = 'housekeeping reporting database'
$archiveAll = $false
if ($Stage -eq 'Archive') {
    if ($CollectionId) { $ObjectKey = "Collection:$($CollectionId.ToUpperInvariant())" }
    if ($TaskSequenceId) { $ObjectKey = "TaskSequence:$($TaskSequenceId.ToUpperInvariant())" }
    if ([string]::IsNullOrWhiteSpace($Actor)) { $Actor = "$env:USERDOMAIN\$env:USERNAME" }
    if ([string]::IsNullOrWhiteSpace($ObjectKey)) {
        $archiveAll = $true
        $collectorArgs = @('archive', '--all', '--actor', $Actor)
        $target = "every UnderReview (approved) object that is not Protected, as $Actor"
    }
    else {
        $collectorArgs = @('archive', $ObjectKey, '--actor', $Actor)
        $target = $ObjectKey
    }
}
if ($Stage -eq 'Retire') {
    $collectorArgs = @('retire')
    if (-not [string]::IsNullOrWhiteSpace($ObjectKey)) { $collectorArgs += @('--object', $ObjectKey); $target = $ObjectKey }
    if (-not [string]::IsNullOrWhiteSpace($Actor)) { $collectorArgs += @('--actor', $Actor) }
}
$deletePreview = $false
if ($Stage -eq 'Delete') {
    if ([string]::IsNullOrWhiteSpace($Actor)) { $Actor = "$env:USERDOMAIN\$env:USERNAME" }
    $collectorArgs = @('delete', '--actor', $Actor)
    $retention = 30
    if ($PSBoundParameters.ContainsKey('RetentionDays')) {
        $retention = $RetentionDays
        $collectorArgs += @('--retention-days', "$RetentionDays")
        if ($RetentionDays -ne 30) { Write-Warning "Retention override: objects archived at least $RetentionDays day(s) ago are due for deletion (standard is 30)." }
    }
    $target = "every Archived object that is not Protected and was archived at least $retention day(s) ago, as $Actor"
    # Like the -Group scripts, Delete only lists the due objects unless -Apply is given.
    $deletePreview = -not $Apply -or $WhatIfPreference
}

if ($deletePreview) {
    $collectorArgs += '--dry-run'
    $proceed = $true
}
else {
    $proceed = $PSCmdlet.ShouldProcess($target, "Run $Stage")
}
if (-not $proceed -and $WhatIfPreference -and $archiveAll) {
    # -WhatIf on a bulk archive lists the candidates from the reporting database without changing anything.
    $collectorArgs += '--dry-run'
    $proceed = $true
}
if ($proceed) {
    $resourceVars = @(Use-HKResourceSettings)
    try {
        $missingSettings = @('HK_DB_CONN', 'CM_DB_CONN' | Where-Object {
            [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($_))
        })
        if ($missingSettings.Count) {
            throw "Set $($missingSettings -join ' and ') in this PowerShell session, or create Library\Resources.xml, before running $Stage. HK_DB_CONN points to the reporting database; CM_DB_CONN points to the read-only ConfigMgr source."
        }

        if (-not (Test-Path -LiteralPath $PythonPath -PathType Leaf)) {
            throw "Python executable not found at '$PythonPath'. Set up reporting\.venv or pass -PythonPath."
        }
        $python = (Get-Item -LiteralPath $PythonPath).FullName
        Push-Location -LiteralPath (Join-Path $PSScriptRoot 'reporting\collector')
        try {
            & {
                # Windows PowerShell can turn redirected native stderr into errors before the process exits.
                $ErrorActionPreference = 'Continue'
                & $python -m collector @collectorArgs
            }
            if ($LASTEXITCODE -ne 0) { throw "Collector $Stage failed (exit code $LASTEXITCODE). Review the collector output before continuing." }
        }
        finally {
            Pop-Location
        }
    }
    finally {
        foreach ($name in $resourceVars) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    }
}
