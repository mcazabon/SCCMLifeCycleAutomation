#Requires -Version 5.1
<#
.SYNOPSIS
    Finds and verifies the SQL connection settings for a ConfigMgr CAS.

.DESCRIPTION
    Reads the latest successful run for the site from HK_DB_CONN to find the
    source SQL endpoint, or uses -SqlServer if specified. When neither is set,
    the -Environment site in Library\Resources.xml supplies the SQL server,
    database and site code. Then queries the
    source to verify that its local site is the requested CAS. Only SELECT
    statements are run. The script does not change environment variables.

.EXAMPLE
    .\Get-CMCasSqlSettings.ps1

.EXAMPLE
    .\Get-CMCasSqlSettings.ps1 -Environment PROD

.EXAMPLE
    .\Get-CMCasSqlSettings.ps1 -SiteCode CAS -SqlServer 'configmgr-sql.example\INSTANCE'
#>
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9]{3}$')]
    [string]$SiteCode = 'CAS',
    [string]$SqlServer,
    [string]$Database,
    [ValidateSet('DEV', 'UAT', 'PROD')]
    [string]$Environment = 'UAT',
    [string]$ResourcesPath = (Join-Path $PSScriptRoot 'Library\Resources.xml')
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($SqlServer) -and [string]::IsNullOrWhiteSpace($env:HK_DB_CONN) -and
    (Test-Path -LiteralPath $ResourcesPath -PathType Leaf)) {
    . (Join-Path $PSScriptRoot 'Library\Resources.ps1')
    $resource = Get-HKResource -Environment $Environment -Path $ResourcesPath
    $SqlServer = $resource.CMSqlServer
    if (-not $Database) { $Database = $resource.CMDatabase }
    if (-not $PSBoundParameters.ContainsKey('SiteCode')) { $SiteCode = $resource.SiteCode }
}
$SiteCode = $SiteCode.ToUpperInvariant()
if (-not $Database) { $Database = "CM_$SiteCode" }

function Invoke-SettingsQuery {
    param([string]$ConnectionString, [string]$Query, [string]$Code)

    $connection = [System.Data.Odbc.OdbcConnection]::new($ConnectionString)
    $connection.ConnectionTimeout = 5
    try {
        $connection.Open()
        $command = $connection.CreateCommand()
        try {
            $command.CommandTimeout = 15
            $command.CommandText = $Query
            $command.Parameters.Add('SiteCode', [System.Data.Odbc.OdbcType]::Char, 3).Value = $Code
            $table = [System.Data.DataTable]::new()
            $table.Load($command.ExecuteReader())
            $table.Rows
        }
        finally {
            $command.Dispose()
        }
    }
    finally {
        $connection.Dispose()
    }
}

if ([string]::IsNullOrWhiteSpace($SqlServer)) {
    if ([string]::IsNullOrWhiteSpace($env:HK_DB_CONN)) {
        throw 'Set HK_DB_CONN to read the reporting run history, pass -SqlServer with the CAS SQL endpoint, or create Library\Resources.xml.'
    }

    $run = Invoke-SettingsQuery -ConnectionString $env:HK_DB_CONN -Code $SiteCode -Query @'
SELECT TOP (1) SourceServer
FROM hk.vw_RunHistory
WHERE SiteCode = ? AND Status = N'Succeeded'
ORDER BY RunId DESC;
'@
    if (-not $run -or [string]::IsNullOrWhiteSpace([string]$run.SourceServer)) {
        throw "No successful run with a SQL endpoint was found for site '$SiteCode'. Pass -SqlServer explicitly."
    }
    $SqlServer = $run.SourceServer
}

$builder = [System.Data.Odbc.OdbcConnectionStringBuilder]::new()
$builder.Driver = 'ODBC Driver 18 for SQL Server'
$builder['Server'] = $SqlServer
$builder['Database'] = $Database
$builder['Trusted_Connection'] = 'yes'
$builder['Encrypt'] = 'yes'
$builder['ApplicationIntent'] = 'ReadOnly'

Write-Verbose "Verifying CAS '$SiteCode' on '$SqlServer', database '$Database'."
$siteRow = Invoke-SettingsQuery -ConnectionString $builder.ConnectionString -Code $SiteCode -Query @'
SELECT SiteCode
FROM dbo.v_Site
WHERE SiteCode = ?;
'@
if (-not $siteRow) {
    throw "Database '$Database' on '$SqlServer' does not list site '$SiteCode' in dbo.v_Site."
}

$site = Invoke-SettingsQuery -ConnectionString $builder.ConnectionString -Code $SiteCode -Query @'
SELECT s.SiteCode, s.ServerName AS SiteServer, DB_NAME() AS DatabaseName,
       CAST(SERVERPROPERTY('ServerName') AS nvarchar(128)) AS SqlServerName,
       CAST(SERVERPROPERTY('InstanceName') AS nvarchar(128)) AS SqlInstance,
       CAST(CONNECTIONPROPERTY('local_tcp_port') AS int) AS TcpPort
FROM dbo.v_Site AS s
WHERE s.SiteCode = ? AND s.SiteCode = dbo.fnGetSiteCode() AND s.Type = 4;
'@
if (-not $site) {
    throw "Database '$Database' on '$SqlServer' did not identify itself as the CAS with site code '$SiteCode'."
}

$instance = if ($site.IsNull('SqlInstance')) { 'MSSQLSERVER' } else { $site.SqlInstance }
$tcpPort = if (-not $site.IsNull('TcpPort')) { $site.TcpPort }
[pscustomobject][ordered]@{
    SiteCode    = $site.SiteCode
    SiteServer  = $site.SiteServer
    SqlEndpoint = $SqlServer
    SqlServer   = $site.SqlServerName
    SqlInstance = $instance
    Database    = $site.DatabaseName
    TcpPort     = $tcpPort
    CM_DB_CONN  = $builder.ConnectionString
}
