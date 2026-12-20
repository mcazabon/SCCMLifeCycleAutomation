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
    Connections come from HK_DB_CONN and CM_DB_CONN when they are set in this session;
    otherwise from the -Environment (default UAT) nodes in Library\Resources.xml. For Delete,
    Resources.xml also supplies CM_SQL_SERVER and CM_SQL_DATABASE to the content-source scripts.

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Discover

.EXAMPLE
    .\Invoke-CMHousekeepingLifecycle.ps1 -Stage Discover -Environment PROD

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
    [string]$TaskSequenceId,

    [ValidateSet('DEV', 'UAT', 'PROD')]
    [string]$Environment = 'UAT',

    [string]$ResourcesPath = (Join-Path $PSScriptRoot 'Library\Resources.xml')
)

$ErrorActionPreference = 'Stop'

function Use-HKResourceSettings {
    # Fills unset HK_DB_CONN, CM_DB_CONN, CM_SQL_SERVER, CM_SQL_DATABASE, HK_SITE_CODE and HK_SITE_SERVER
    # from Library\Resources.xml. Returns the names it set so they can be cleared afterwards.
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
