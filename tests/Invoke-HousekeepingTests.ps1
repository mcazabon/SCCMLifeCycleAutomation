#requires -Version 5.1
<#
.SYNOPSIS
    Runs the ConfigMgr housekeeping test suite and writes tests\results\latest.json.

.DESCRIPTION
    Test files (Pester 3.4/4.x syntax):
      Static.Tests.ps1        - parse, lint, offline cmdlet/parameter validation   (Category Static)
      Mocked.Tests.ps1        - Delete-*.ps1 / Invoke-PackageSourceCleanup.ps1 /
                                Identify-Orphaned*.ps1 executed with every external
                                command mocked                                       (Category Mocked)
      LiveReadOnly.Tests.ps1  - read-only checks against the site DB / share / CAS: (Category LiveReadOnly)
      SqlQueries.Tests.ps1    - every "SQL Queries\*.sql" run read-only (rolled back) (Category SqlQuery)

    Nothing in this suite deletes, creates or modifies anything in ConfigMgr or on a file share.
    SQL is refused unless it is a pure SELECT, and runs inside a transaction that is rolled back.

    latest.json is a UTF-8 (no BOM) JSON array with the fields:
      ScriptName, TestName, Category, Outcome, DurationMs, Message, RowCount, ExecutedUtc

.PARAMETER IncludeLiveConfigMgr
    Also runs tests that import the ConfigurationManager module and call Get-CM* cmdlets
    (read-only) against the site drive. Off by default.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-HousekeepingTests.ps1
.EXAMPLE
    .\tests\Invoke-HousekeepingTests.ps1 -IncludeLiveConfigMgr
#>
[CmdletBinding()]
param(
    [string]$SqlServer = 'configmgr-sql.example',
    [string]$Database = 'CM_CAS',
    [string]$SiteCode = 'CAS',
    [string]$PackageSourceShare = '\\configmgr.example\SMS_CAS',
    [switch]$IncludeLiveConfigMgr,
    [switch]$SkipSql,
    [switch]$SkipLiveFileSystem,
    [int]$OrphanScanDepth = 3,
    [string[]]$TestFile,
    [string]$ResultsDir
)

$ErrorActionPreference = 'Stop'
if (-not $ResultsDir) { $ResultsDir = Join-Path $PSScriptRoot 'results' }

$pesterModule = Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -lt 5 } | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pesterModule) { throw 'Pester 3.x or 4.x is required (tests use Pester 3/4 syntax).' }
Get-Module Pester | Remove-Module -Force
Import-Module $pesterModule.Path -Force

if (-not (Test-Path -LiteralPath $ResultsDir)) { [void](New-Item -ItemType Directory -Path $ResultsDir) }

$global:HKOptions = @{
    SqlServer            = $SqlServer
    Database             = $Database
    SiteCode             = $SiteCode
    PackageSourceShare   = $PackageSourceShare
    IncludeLiveConfigMgr = [bool]$IncludeLiveConfigMgr
    SkipSql              = [bool]$SkipSql
    SkipLiveFileSystem   = [bool]$SkipLiveFileSystem
    OrphanScanDepth      = $OrphanScanDepth
    ResultsDir           = $ResultsDir
}
$global:HKMeta = @{}

$files = Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' | Sort-Object Name
if ($TestFile) { $files = $files | Where-Object { $n = $_.Name; @($TestFile | Where-Object { $n -like "$_*" }).Count } }

$runStart = [DateTime]::UtcNow
$location = Get-Location
try {
    $run = Invoke-Pester -Script @($files | ForEach-Object FullName) -PassThru `
        -OutputFile (Join-Path $ResultsDir 'pester-nunit.xml') -OutputFormat NUnitXml
}
finally { Set-Location -LiteralPath $location.Path }

$validCategories = 'Static', 'Mocked', 'LiveReadOnly', 'SqlQuery'
$cursor = $runStart
$rows = foreach ($t in $run.TestResult) {
    $category, $scriptName = ($t.Describe -split '\s\|\s', 2)
    if ($validCategories -notcontains $category) { $category = 'Static'; $scriptName = $t.Describe }
    $meta = $global:HKMeta["$($t.Describe)|$($t.Name)"]
    $outcome = switch ($t.Result) { 'Passed' { 'Passed' } 'Failed' { 'Failed' } default { 'Skipped' } }
    $parts = @()
    if ($outcome -eq 'Failed' -and $t.FailureMessage) { $parts += [string]$t.FailureMessage }
    if ($meta -and $meta.Message) { $parts += [string]$meta.Message }
    $rowCount = $null
    if ($meta -and $meta.ContainsKey('RowCount') -and $null -ne $meta.RowCount) { $rowCount = [int]$meta.RowCount }
    $durationMs = [int][Math]::Round(([TimeSpan]$t.Time).TotalMilliseconds)
    $executed = $cursor
    $cursor = $cursor.AddMilliseconds($durationMs)
    [pscustomobject][ordered]@{
        ScriptName  = [string]$scriptName
        TestName    = [string]$t.Name
        Category    = [string]$category
        Outcome     = $outcome
        DurationMs  = $durationMs
        Message     = [string](($parts | Select-Object -Unique) -join ' | ')
        RowCount    = $rowCount
        ExecutedUtc = $executed.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    }
}

$json = ConvertTo-Json -InputObject @($rows) -Depth 3
$latest = Join-Path $ResultsDir 'latest.json'
[IO.File]::WriteAllText($latest, $json, (New-Object System.Text.UTF8Encoding $false))

$summary = @($rows) | Group-Object Category, Outcome | Sort-Object Name | ForEach-Object { '{0,-25} {1,4}' -f $_.Name, $_.Count }
Write-Host ''
Write-Host "Results written to $latest ($(@($rows).Count) tests)"
$summary | ForEach-Object { Write-Host $_ }
