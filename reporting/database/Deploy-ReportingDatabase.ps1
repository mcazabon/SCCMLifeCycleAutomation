<#
.SYNOPSIS
    Deploys the ConfigMgrHousekeeping reporting database (idempotent).

.DESCRIPTION
    Applies the numbered scripts in this folder (000_*.sql .. 050_*.sql) in order to the
    target SQL Server instance using Windows authentication. Only the
    ConfigMgrHousekeeping database is created/modified.
    099_optional_demo_data.sql is applied only with -IncludeDemoData.
    Uses sqlcmd.exe when available, otherwise System.Data.SqlClient (batches split on GO).
    Without -ServerInstance, the reporting SQL server for -Environment (default UAT) is read
    from Library\Resources.xml.

    -ResetToBaseline asks for confirmation, then runs Reset-ToBaseline.sql, which deletes all
    reporting data and restores the baseline lifecycle stages, then redeploys and re-seeds
    the discovery rules.

.EXAMPLE
    .\Deploy-ReportingDatabase.ps1
.EXAMPLE
    .\Deploy-ReportingDatabase.ps1 -ServerInstance 'reporting-sql.example\INSTANCE' -RunTests
.EXAMPLE
    .\Deploy-ReportingDatabase.ps1 -Environment UAT -ResetToBaseline
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string]$ServerInstance,
    [switch]$IncludeDemoData,
    [switch]$RunTests,
    [switch]$ForceSqlClient,
    [switch]$ResetToBaseline,
    [ValidateSet('DEV', 'UAT', 'PROD')]
    [string]$Environment = 'UAT',
    [string]$ResourcesPath
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Resolve-Path (Join-Path $here '..\..')
if (-not $ResourcesPath) { $ResourcesPath = Join-Path $repoRoot 'Library\Resources.xml' }
if (-not $ServerInstance) {
    if (-not (Test-Path -LiteralPath $ResourcesPath -PathType Leaf)) {
        throw "Pass -ServerInstance or create $ResourcesPath (see Library\Resources.sample.xml)."
    }
    . (Join-Path $repoRoot 'Library\Resources.ps1')
    $resource = Get-HKResource -Environment $Environment -Path $ResourcesPath
    if ($resource.ReportingDatabase -ne 'ConfigMgrHousekeeping') {
        throw "Resources.xml names the $Environment reporting database '$($resource.ReportingDatabase)'; the deployment scripts only target ConfigMgrHousekeeping."
    }
    $ServerInstance = $resource.ReportingSqlServer
    Write-Host "Using the $Environment reporting SQL server from Resources.xml: $ServerInstance"
}

function Invoke-SqlFileWithSqlcmd {
    param([string]$Path)
    & sqlcmd.exe -S $ServerInstance -E -C -b -I -v DemoAction=apply -i $Path
    if ($LASTEXITCODE -ne 0) { throw "sqlcmd failed for $(Split-Path -Leaf $Path) (exit $LASTEXITCODE)" }
}

function Invoke-SqlFileWithSqlClient {
    param([string]$Path, [string]$Preamble)
    $text = Get-Content -LiteralPath $Path -Raw
    $batches = [regex]::Split($text, '^\s*GO\s*(?:--.*)?$', [System.Text.RegularExpressions.RegexOptions]::Multiline -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $cs = "Server=$ServerInstance;Database=master;Integrated Security=True;TrustServerCertificate=True;Encrypt=True"
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler] { param($s, $e) Write-Host $e.Message }
    $conn.add_InfoMessage($handler)
    $conn.Open()
    try {
        foreach ($b in @($Preamble) + $batches) {
            if ([string]::IsNullOrWhiteSpace($b)) { continue }
            $cmd = $conn.CreateCommand()
            $cmd.CommandText = $b
            $cmd.CommandTimeout = 300
            [void]$cmd.ExecuteNonQuery()
        }
    }
    finally { $conn.Close() }
}

$useSqlcmd = (-not $ForceSqlClient) -and [bool](Get-Command sqlcmd.exe -ErrorAction SilentlyContinue)
Write-Host "Target: $ServerInstance  (runner: $(if ($useSqlcmd) {'sqlcmd'} else {'SqlClient'}))"

if ($ResetToBaseline) {
    if (-not $PSCmdlet.ShouldProcess("ConfigMgrHousekeeping on $ServerInstance",
            'Delete all reporting data and reset to the baseline lifecycle stages')) {
        Write-Warning 'Reset skipped; nothing was changed.'
        return
    }
    Write-Host '==> Applying Reset-ToBaseline.sql' -ForegroundColor Yellow
    # SqlClient keeps the confirmation in the session context of the connection that runs the reset.
    Invoke-SqlFileWithSqlClient -Path (Join-Path $here 'Reset-ToBaseline.sql') `
        -Preamble "EXEC sys.sp_set_session_context @key = N'hk.ConfirmReset', @value = N'RESET ConfigMgrHousekeeping';"
}
if ($WhatIfPreference) {
    Write-Host "What if: Applying the numbered deployment scripts to ConfigMgrHousekeeping on $ServerInstance."
    return
}

$scripts = Get-ChildItem -LiteralPath $here -Filter '*.sql' |
    Where-Object { $_.Name -match '^\d{3}_.+\.sql$' } |
    Where-Object { $IncludeDemoData -or $_.Name -notlike '099_*' } |
    Sort-Object Name

foreach ($s in $scripts) {
    Write-Host "==> Applying $($s.Name)" -ForegroundColor Cyan
    if ($useSqlcmd) { Invoke-SqlFileWithSqlcmd -Path $s.FullName } else { Invoke-SqlFileWithSqlClient -Path $s.FullName }
}

# Verify every discovery rule file is seeded.
$ruleFiles = Get-ChildItem -LiteralPath (Join-Path $repoRoot 'SQL Queries') -Filter '*.sql' | Select-Object -ExpandProperty Name
$cs = "Server=$ServerInstance;Database=ConfigMgrHousekeeping;Integrated Security=True;TrustServerCertificate=True;Encrypt=True"
$conn = New-Object System.Data.SqlClient.SqlConnection $cs
$conn.Open()
try {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = 'SELECT SqlFileName FROM hk.RuleDefinition'
    $r = $cmd.ExecuteReader()
    $seeded = @(); while ($r.Read()) { $seeded += $r.GetString(0) }; $r.Close()
}
finally { $conn.Close() }
$missing = $ruleFiles | Where-Object { $seeded -notcontains $_ }
if ($missing) { Write-Warning ("Rule files not seeded in hk.RuleDefinition: " + ($missing -join '; ')) }
else { Write-Host "All $($ruleFiles.Count) rule files are seeded in hk.RuleDefinition." -ForegroundColor Green }

if ($RunTests) {
    $test = Join-Path $here 'tests\test_usp_TransitionStage.sql'
    Write-Host "==> Running $test" -ForegroundColor Cyan
    if ($useSqlcmd) { Invoke-SqlFileWithSqlcmd -Path $test } else { Invoke-SqlFileWithSqlClient -Path $test }
}

Write-Host 'Deployment complete.' -ForegroundColor Green
