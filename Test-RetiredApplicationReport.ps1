#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$report = Join-Path $PSScriptRoot 'Get-CMRetiredApplicationReport.ps1'

function Get-Location {
    [pscustomobject]@{ Provider = [pscustomobject]@{ Name = $providerName } }
}

function Get-CMApplication {
    [CmdletBinding()]
    param([switch]$Fast)

    $applications
}

$providerName = 'FileSystem'
try {
    & $report
    throw 'Expected the report to reject a non-site drive.'
} catch {
    if ($_.Exception.Message -notlike 'Run this report from a Configuration Manager site drive*') {
        throw
    }
}

$providerName = 'CMSite'
$applications = @(
    [pscustomobject]@{ IsExpired = $true; LocalizedDisplayName = 'Zulu'; CI_ID = 4 }
    [pscustomobject]@{ IsExpired = $false; LocalizedDisplayName = 'Active'; CI_ID = 2 }
    [pscustomobject]@{
        IsExpired = $true
        LocalizedDisplayName = 'Alpha'
        CI_ID = 3
        SoftwareVersion = '1.2'
        NumberOfDeployments = 2
        NumberOfDependentTS = 1
        NumberOfDependentDTs = 0
    }
)

$rows = @(& $report)
if (($rows.CI_ID -join ',') -ne '3,4') {
    throw 'Expected retired applications only, ordered by display name.'
}
if (($rows[0] | ConvertTo-Csv -NoTypeInformation)[1] -ne '"Alpha","3","1.2","2","1","0"') {
    throw 'Expected the report to preserve the retired application metadata and dependency counts.'
}

$applications = @($applications | Where-Object { -not $_.IsExpired })
if (@(& $report).Count -ne 0) {
    throw 'Expected no report rows when there are no retired applications.'
}

Write-Output 'Retired application report tests passed.'
