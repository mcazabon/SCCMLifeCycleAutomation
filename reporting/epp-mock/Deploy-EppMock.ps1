#requires -Version 5.1
<#
.SYNOPSIS
    Creates or refreshes the mock EPP database (EPP_Mock) used to test EPP lifecycle reconciliation.
.DESCRIPTION
    Applies 000_create_database.sql, 010_schema.sql and 020_seed_data.sql in order.
    020_seed_data.sql resets all mock records, so any status changes made during testing are lost.
    Use -SkipSeed to update the schema without resetting data.
#>
[CmdletBinding()]
param(
    [string]$SqlInstance = 'reporting-sql.example\INSTANCE',
    [switch]$SkipSeed
)

$ErrorActionPreference = 'Stop'
$scripts = @('000_create_database.sql', '010_schema.sql')
if (-not $SkipSeed) { $scripts += '020_seed_data.sql' }

$connection = New-Object System.Data.SqlClient.SqlConnection "Server=$SqlInstance;Database=master;Integrated Security=SSPI;Connect Timeout=15"
$connection.Open()
try {
    foreach ($script in $scripts) {
        $path = Join-Path $PSScriptRoot $script
        Write-Host "Applying $script"
        $batches = [regex]::Split((Get-Content -LiteralPath $path -Raw), '(?im)^\s*GO\s*$') | Where-Object { $_.Trim() }
        foreach ($batch in $batches) {
            $command = $connection.CreateCommand()
            $command.CommandText = $batch
            $command.CommandTimeout = 60
            [void]$command.ExecuteNonQuery()
        }
    }

    $command = $connection.CreateCommand()
    $command.CommandText = 'SELECT COUNT(*) FROM EPP_Mock.epp.vw_CurrentLifecycle'
    Write-Host "EPP_Mock ready on $SqlInstance with $($command.ExecuteScalar()) current catalog records."
}
finally {
    $connection.Close()
}
