<#
.SYNOPSIS
    Deploys the ConfigMgrHousekeeping reporting database (idempotent).

.DESCRIPTION
    Applies the numbered scripts in this folder (000_*.sql .. 050_*.sql) in order to the
    target SQL Server instance using Windows authentication. Only the
    ConfigMgrHousekeeping database is created/modified.
    099_optional_demo_data.sql is applied only with -IncludeDemoData.
    Uses sqlcmd.exe when available, otherwise System.Data.SqlClient (batches split on GO).

.EXAMPLE
    .\Deploy-ReportingDatabase.ps1 -ServerInstance 'reporting-sql.example\INSTANCE'
.EXAMPLE
    .\Deploy-ReportingDatabase.ps1 -ServerInstance 'reporting-sql.example\INSTANCE' -RunTests
#>
[CmdletBinding()]
param(
    [string]$ServerInstance = 'reporting-sql.example\INSTANCE',
    [switch]$IncludeDemoData,
    [switch]$RunTests,
    [switch]$ForceSqlClient
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Resolve-Path (Join-Path $here '..\..')

function Invoke-SqlFileWithSqlcmd {
    param([string]$Path)
    & sqlcmd.exe -S $ServerInstance -E -C -b -I -v DemoAction=apply -i $Path
    if ($LASTEXITCODE -ne 0) { throw "sqlcmd failed for $(Split-Path -Leaf $Path) (exit $LASTEXITCODE)" }
}

function Invoke-SqlFileWithSqlClient {
    param([string]$Path)
    $text = Get-Content -LiteralPath $Path -Raw
    $batches = [regex]::Split($text, '^\s*GO\s*(?:--.*)?$', [System.Text.RegularExpressions.RegexOptions]::Multiline -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $cs = "Server=$ServerInstance;Database=master;Integrated Security=True;TrustServerCertificate=True;Encrypt=True"
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler] { param($s, $e) Write-Host $e.Message }
    $conn.add_InfoMessage($handler)
    $conn.Open()
    try {
        foreach ($b in $batches) {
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
