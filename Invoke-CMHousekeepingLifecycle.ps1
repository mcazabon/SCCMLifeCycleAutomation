#Requires -Version 5.1
<#
.SYNOPSIS
    Runs one stage of the ConfigMgr housekeeping lifecycle.

.DESCRIPTION
    Run Discover, move approved objects to UnderReview in the reporting site,
    and run Archive once per object. A successful Archive renames the object in
    ConfigMgr with the RETIRED_ prefix; run Retire to rename objects archived from
    the reporting site (or to retry a failed rename). Prepare the existing deletion script from
    the matching Archive export, preview Delete, then use -Apply to run it.
    Run Reconcile to identify archived objects no longer present in ConfigMgr.
    Before running a collector stage, set HK_DB_CONN and CM_DB_CONN in this session.

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Discover

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -ObjectKey 'Package:XYZ00001' -Actor "$env:USERDOMAIN\$env:USERNAME"

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -CollectionId 'XYZ00001' -Actor "$env:USERDOMAIN\$env:USERNAME"

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Archive -TaskSequenceId 'XYZ00001' -Actor "$env:USERDOMAIN\$env:USERNAME"

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Retire -Actor "$env:USERDOMAIN\$env:USERNAME"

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

    [string]$PythonPath = (Join-Path $PSScriptRoot 'reporting\.venv\Scripts\python.exe'),

    [ValidatePattern('\A[A-Za-z0-9]{8}\z')]
    [string]$CollectionId,

    [ValidatePattern('\A[A-Za-z0-9]{8}\z')]
    [string]$TaskSequenceId
)

$ErrorActionPreference = 'Stop'

if ($Stage -notin 'Archive', 'Retire' -and ($PSBoundParameters.ContainsKey('ObjectKey') -or $PSBoundParameters.ContainsKey('Actor'))) {
    throw '-ObjectKey and -Actor are only valid with -Stage Archive or Retire.'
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

if ($Stage -eq 'Delete') {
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

    if (-not $Group) { throw '-Stage Delete requires -Group.' }
    $scriptPath = Join-Path $PSScriptRoot "PowerShell Scripts\$($scripts[$Group])"
    $preview = -not $Apply -or $WhatIfPreference
    if (-not $preview -and -not $PSCmdlet.ShouldProcess($scriptPath, 'Run deletion with the inputs configured in this script')) {
        return
    }

    Write-Warning 'The deletion script uses its configured inputs. It does not check the reporting database for archival approval.'
    Push-Location
    try {
        & $scriptPath -WhatIf:$preview -Confirm:$false
    }
    finally {
        Pop-Location
    }
    return
}

$collectorArgs = @('discover')
$target = 'housekeeping reporting database'
if ($Stage -eq 'Archive') {
    if ($CollectionId) { $ObjectKey = "Collection:$($CollectionId.ToUpperInvariant())" }
    if ($TaskSequenceId) { $ObjectKey = "TaskSequence:$($TaskSequenceId.ToUpperInvariant())" }
    if ([string]::IsNullOrWhiteSpace($ObjectKey) -or [string]::IsNullOrWhiteSpace($Actor)) {
        throw '-Stage Archive requires -Actor and one of -ObjectKey, -CollectionId, or -TaskSequenceId.'
    }
    $collectorArgs = @('archive', $ObjectKey, '--actor', $Actor)
    $target = $ObjectKey
}
if ($Stage -eq 'Retire') {
    $collectorArgs = @('retire')
    if (-not [string]::IsNullOrWhiteSpace($ObjectKey)) { $collectorArgs += @('--object', $ObjectKey); $target = $ObjectKey }
    if (-not [string]::IsNullOrWhiteSpace($Actor)) { $collectorArgs += @('--actor', $Actor) }
}

if ($PSCmdlet.ShouldProcess($target, "Run $Stage")) {
    $missingSettings = @('HK_DB_CONN', 'CM_DB_CONN' | Where-Object {
        [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($_))
    })
    if ($missingSettings.Count) {
        throw "Set $($missingSettings -join ' and ') in this PowerShell session before running $Stage. HK_DB_CONN points to the reporting database; CM_DB_CONN points to the read-only ConfigMgr source."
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
