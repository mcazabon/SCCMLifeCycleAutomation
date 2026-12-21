#requires -Version 5.1
<#
.SYNOPSIS
    Creates or refreshes the mock EPP staging database (dbo.spdw_vwSFSoftwarePackages) used to test
    EPP validation of application and package deletion.
.DESCRIPTION
    Applies 000_create_database.sql, 010_schema.sql and 020_seed_data.sql in order.
    020_seed_data.sql loads every SCCM standard package and application from -SccmDatabase on the same
    instance and gives each name a NEW random EPP status. Use -KeepStatuses to add new SCCM objects
    without changing existing statuses, or -SkipSeed to update the schema only.
    -SqlInstance, -Database and -SccmDatabase default to the <spdwsql> node and the -Environment
    site node in Library\Resources.xml.
.EXAMPLE
    .\Deploy-EppMock.ps1
.EXAMPLE
    .\Deploy-EppMock.ps1 -KeepStatuses
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$SqlInstance,
    [string]$Database,
    [string]$SccmDatabase,
    [ValidateSet('DEV', 'UAT', 'PROD')]
    [string]$Environment = 'UAT',
    [string]$ResourcesPath = (Join-Path $PSScriptRoot '..\..\Library\Resources.xml'),
    [switch]$KeepStatuses,
    [switch]$SkipSeed
)

$ErrorActionPreference = 'Stop'

if ((-not $SqlInstance -or -not $Database -or -not $SccmDatabase) -and (Test-Path -LiteralPath $ResourcesPath -PathType Leaf)) {
    . (Join-Path $PSScriptRoot '..\..\Library\Resources.ps1')
    $resource = Get-HKResource -Environment $Environment -Path $ResourcesPath
    if (-not $SqlInstance) { $SqlInstance = $resource.EppSqlServer }
    if (-not $Database) { $Database = $resource.EppDatabase }
    if (-not $SccmDatabase -and $resource.CMSqlServer -eq $SqlInstance) { $SccmDatabase = $resource.CMDatabase }
}
if (-not $Database) { $Database = 'SPDW_Staging' }
if (-not $SccmDatabase) { $SccmDatabase = 'SCCM' }
if (-not $SqlInstance) { throw 'Specify -SqlInstance, or add a <spdwsql sqlserver="..." sqldbname="..."> node to Library\Resources.xml.' }
foreach ($name in $Database, $SccmDatabase) {
    if ($name -notmatch '^[A-Za-z0-9_]+$') { throw "Database name '$name' must contain only letters, digits and underscores." }
}

$tokens = @{
    '$(EppDatabase)'  = $Database
    '$(SccmDatabase)' = $SccmDatabase
    '$(RandomizeAll)' = $(if ($KeepStatuses) { '0' } else { '1' })
}
$scripts = @('000_create_database.sql', '010_schema.sql')
if (-not $SkipSeed) { $scripts += '020_seed_data.sql' }

if (-not $PSCmdlet.ShouldProcess("$SqlInstance\$Database", "Apply $($scripts -join ', ') (SCCM source: $SccmDatabase)")) { return }

$connection = New-Object System.Data.SqlClient.SqlConnection "Server=$SqlInstance;Database=master;Integrated Security=SSPI;Connect Timeout=15"
$connection.Open()
try {
    foreach ($script in $scripts) {
        $text = Get-Content -LiteralPath (Join-Path $PSScriptRoot $script) -Raw
        foreach ($token in $tokens.Keys) { $text = $text.Replace($token, $tokens[$token]) }
        Write-Host "Applying $script"
        foreach ($batch in ([regex]::Split($text, '(?im)^\s*GO\s*$') | Where-Object { $_.Trim() })) {
            $command = $connection.CreateCommand()
            $command.CommandText = $batch
            $command.CommandTimeout = 300
            $reader = $command.ExecuteReader()
            try {
                do {
                    if ($reader.FieldCount -gt 0) {
                        $rows = while ($reader.Read()) {
                            $row = [ordered]@{}
                            for ($i = 0; $i -lt $reader.FieldCount; $i++) { $row[$reader.GetName($i)] = $reader.GetValue($i) }
                            [pscustomobject]$row
                        }
                        if ($rows) { $rows | Format-Table -AutoSize | Out-String | Write-Host }
                    }
                } while ($reader.NextResult())
            }
            finally { $reader.Close() }
        }
    }

    $command = $connection.CreateCommand()
    $command.CommandText = "SELECT COUNT(*) FROM [$Database].dbo.spdw_vwSFSoftwarePackages"
    Write-Host "$Database ready on $SqlInstance with $($command.ExecuteScalar()) EPP records in dbo.spdw_vwSFSoftwarePackages."
}
finally {
    $connection.Close()
}