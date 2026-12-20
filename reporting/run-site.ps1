#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the SCCM Lifecycle Automation reporting site with waitress.

.DESCRIPTION
    Creates reporting\.venv with Python 3.11 if it is missing, installs
    requirements.txt, and serves the Flask app on http://127.0.0.1:5080/ by default.
    Connections come from the parameters below (or HK_DB_CONN / HK_DB_CONN_<ENV>);
    any environment left unset uses its dev/uat/prod nodes in ..\Library\Resources.xml.
    The site uses the Windows identity running this script. It never deletes anything.

.EXAMPLE
    .\run-site.ps1
.EXAMPLE
    .\run-site.ps1 -Port 8080 -ConnectionString 'Driver={ODBC Driver 18 for SQL Server};Server=reporting-sql.example\INSTANCE;Database=ConfigMgrHousekeeping;Trusted_Connection=yes;TrustServerCertificate=yes;'
.EXAMPLE
    .\run-site.ps1 -Demo     # in-memory sample data, no SQL Server needed
.EXAMPLE
    .\run-site.ps1 -DevConnectionString '...Server=dev-sql\INST;Database=ConfigMgrHousekeeping;...' -DevSiteCode DV1 `
                   -ProdConnectionString '...Server=prod-sql\INST;Database=ConfigMgrHousekeeping;...' -ProdSiteCode PR1
    # -ConnectionString is UAT (site CAS from Resources.xml). Pick the environment in the site header.
#>
[CmdletBinding()]
param(
    [string]$BindAddress = $(if ($env:HK_HOST) { $env:HK_HOST } else { '127.0.0.1' }),
    [int]$Port = $(if ($env:HK_PORT) { [int]$env:HK_PORT } else { 5080 }),
    [string]$ConnectionString = $env:HK_DB_CONN,
    [string]$DevConnectionString = $env:HK_DB_CONN_DEV,
    [string]$ProdConnectionString = $env:HK_DB_CONN_PROD,
    [string]$DevSiteCode = $env:HK_SITE_DEV,
    [string]$UatSiteCode = $env:HK_SITE_UAT,
    [string]$ProdSiteCode = $env:HK_SITE_PROD,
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
    $env:HK_DEFAULT_ENV = 'UAT'
    $resources = Join-Path (Split-Path -Parent $root) 'Library\Resources.xml'
    if ([string]::IsNullOrWhiteSpace($ConnectionString) -and -not (Test-Path -LiteralPath $resources -PathType Leaf)) {
        throw "Pass -ConnectionString, set HK_DB_CONN, or create $resources (see Resources.sample.xml)."
    }
    foreach ($pair in @(@('HK_DB_CONN', $ConnectionString), @('HK_DB_CONN_DEV', $DevConnectionString), @('HK_DB_CONN_PROD', $ProdConnectionString))) {
        if ([string]::IsNullOrWhiteSpace($pair[1])) { Remove-Item "Env:\$($pair[0])" -ErrorAction SilentlyContinue }
        else { Set-Item "Env:\$($pair[0])" $pair[1] }
    }
}
$env:HK_SITE_DEV = $DevSiteCode
$env:HK_SITE_UAT = $UatSiteCode
$env:HK_SITE_PROD = $ProdSiteCode
if ($Demo) { $env:HK_DEMO = '1' } else { Remove-Item Env:\HK_DEMO -ErrorAction SilentlyContinue }

Write-Host "Starting SCCM Lifecycle Automation site on http://${BindAddress}:${Port}/ (Ctrl+C to stop)"
Push-Location $root
try {
    & $venvPython -m app
}
finally {
    Pop-Location
}
