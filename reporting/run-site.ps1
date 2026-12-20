#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the SCCM Lifecycle Automation reporting site with waitress.

.DESCRIPTION
    Creates reporting\.venv with Python 3.11 if it is missing, installs
    requirements.txt, and serves the Flask app on http://127.0.0.1:5080/ by default.
    By default, the site connects to ConfigMgrHousekeeping on neo\neosql using
    the Windows identity running this script. It never deletes anything.

.EXAMPLE
    .\run-site.ps1
.EXAMPLE
    .\run-site.ps1 -Port 8080 -ConnectionString 'Driver={ODBC Driver 18 for SQL Server};Server=reporting-sql.example\INSTANCE;Database=ConfigMgrHousekeeping;Trusted_Connection=yes;TrustServerCertificate=yes;'
.EXAMPLE
    .\run-site.ps1 -Demo     # in-memory sample data, no SQL Server needed
#>
[CmdletBinding()]
param(
    [string]$BindAddress = $(if ($env:HK_HOST) { $env:HK_HOST } else { '127.0.0.1' }),
    [int]$Port = $(if ($env:HK_PORT) { [int]$env:HK_PORT } else { 5080 }),
    [string]$ConnectionString = $env:HK_DB_CONN,
    [switch]$Demo,
    [switch]$SkipInstall
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$venvPython = Join-Path $root '.venv\Scripts\python.exe'

if (-not (Test-Path -LiteralPath $venvPython)) {
    Write-Host 'Creating virtual environment reporting\.venv (Python 3.11)...'
    & py -3.11 -m venv (Join-Path $root '.venv')
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the virtual environment. Is Python 3.11 installed (py -3.11)?' }
}

if (-not $SkipInstall) {
    & $venvPython -m pip install --quiet --disable-pip-version-check -r (Join-Path $root 'requirements.txt')
    if ($LASTEXITCODE -ne 0) { throw 'pip install failed.' }
}

$env:HK_HOST = $BindAddress
$env:HK_PORT = [string]$Port
if (-not $Demo) {
    if ([string]::IsNullOrWhiteSpace($ConnectionString)) {
        $ConnectionString = 'Driver={ODBC Driver 18 for SQL Server};Server=neo\neosql;Database=ConfigMgrHousekeeping;Trusted_Connection=yes;TrustServerCertificate=yes;'
    }
    $env:HK_DB_CONN = $ConnectionString
}
if ($Demo) { $env:HK_DEMO = '1' } else { Remove-Item Env:\HK_DEMO -ErrorAction SilentlyContinue }

Write-Host "Starting SCCM Lifecycle Automation site on http://${BindAddress}:${Port}/ (Ctrl+C to stop)"
Push-Location $root
try {
    & $venvPython -m app
}
finally {
    Pop-Location
}
