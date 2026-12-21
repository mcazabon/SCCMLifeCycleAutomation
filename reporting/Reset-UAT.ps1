#requires -Version 5.1
<#
.SYNOPSIS
    Resets the UAT reporting baseline and refreshes random statuses in the EPP mock database.
.DESCRIPTION
    Refreshes the EPP mock data from UAT SCCM, assigning new random statuses to applications
    and standard packages, then resets the UAT reporting database and re-seeds its discovery
    rules. Reporting history is permanently deleted by the baseline reset.
    Uses the UAT reporting and SCCM targets from Resources.xml. Specify a dedicated mock
    database on the UAT SCCM SQL instance; the configured EPP source is not used as a write target.
.EXAMPLE
    .\reporting\Reset-UAT.ps1 -EppMockDatabase SPDW_Staging
.EXAMPLE
    .\reporting\Reset-UAT.ps1 -EppMockDatabase SPDW_Staging -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9_]+$')]
    [string]$EppMockDatabase
)

$ErrorActionPreference = 'Stop'
$resourcesPath = Join-Path $PSScriptRoot '..\Library\Resources.xml'
. (Join-Path $PSScriptRoot '..\Library\Resources.ps1')
$resource = Get-HKResource -Environment UAT -Path $resourcesPath
if (@($resource.CMDatabase, $resource.ReportingDatabase, 'master', 'model', 'msdb', 'tempdb') -contains $EppMockDatabase) {
    throw "Specify a dedicated EPP mock database; '$EppMockDatabase' is not a valid mock target."
}

$target = "$($resource.ReportingSqlServer)\$($resource.ReportingDatabase) and $($resource.CMSqlServer)\$EppMockDatabase"
if (-not $PSCmdlet.ShouldProcess($target, 'Refresh EPP mock statuses and reset reporting history to baseline')) {
    Write-Warning 'UAT reset skipped; nothing was changed.'
    return
}

$eppDeploy = Join-Path $PSScriptRoot 'epp-mock\Deploy-EppMock.ps1'
$reportingDeploy = Join-Path $PSScriptRoot 'database\Deploy-ReportingDatabase.ps1'

Write-Host '==> Refreshing UAT EPP mock data and random statuses'
& $eppDeploy -Environment UAT -SqlInstance $resource.CMSqlServer -Database $EppMockDatabase `
    -SccmDatabase $resource.CMDatabase -Confirm:$false

Write-Host '==> Resetting UAT reporting history and re-seeding discovery rules'
& $reportingDeploy -Environment UAT -ServerInstance $resource.ReportingSqlServer -ResetToBaseline -Confirm:$false

Write-Host 'UAT reset complete. Run the lifecycle Discover stage to repopulate reporting objects.'
