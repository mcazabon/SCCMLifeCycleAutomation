#Requires -Version 5.1
<#
.SYNOPSIS
    Reads SCCM and reporting database connection details from Library\Resources.xml.

.DESCRIPTION
    Dot-source this file, then call Get-HKResource. Each node under <sites> is tagged
    with an empty environment attribute (uat="", dev="", prod=""):
      - the ConfigMgr site node has site, sccmserver, sqlserver and sccmsqldbname
      - the <reportingsql> node has sqlserver (and optionally sqldbname, which must be
        ConfigMgrHousekeeping) for the reporting database
    When no <reportingsql> node is tagged for the environment, the reporting database
    defaults to ConfigMgrHousekeeping on the site's SQL server.
    The optional <spdwsql> node (sqlserver, sqldbname) is the EPP staging database that holds
    dbo.spdw_vwSFSoftwarePackages. A node tagged for the environment wins; otherwise the
    first <spdwsql> node is used.
#>

$script:HKDefaultResourcePath = Join-Path (Split-Path -Parent $PSCommandPath) 'Resources.xml'
$script:HKReportingDatabase = 'ConfigMgrHousekeeping'

function Get-HKResource {
    [CmdletBinding()]
    param(
        [ValidateSet('DEV', 'UAT', 'PROD')]
        [string]$Environment = 'UAT',
        [string]$Path = $script:HKDefaultResourcePath
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Resources file not found at '$Path'. Copy Library\Resources.sample.xml to Library\Resources.xml and fill it in."
    }
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Resolve-Path -LiteralPath $Path).ProviderPath)
    $envAttr = $Environment.ToLowerInvariant()
    $nodes = @($xml.DocumentElement.ChildNodes | Where-Object {
            $_.NodeType -eq 'Element' -and $_.HasAttribute($envAttr)
        })

    $site = @($nodes | Where-Object { $_.HasAttribute('site') -and $_.HasAttribute('sccmserver') }) | Select-Object -First 1
    if (-not $site) { throw "No ConfigMgr site node with a '$envAttr' attribute in '$Path'." }
    foreach ($name in 'site', 'sccmserver', 'sqlserver', 'sccmsqldbname') {
        if ([string]::IsNullOrWhiteSpace($site.GetAttribute($name))) {
            throw "The $Environment site node in '$Path' has no '$name' value."
        }
    }

    $reporting = @($nodes | Where-Object { $_.LocalName -eq 'reportingsql' }) | Select-Object -First 1
    $reportingServer = $site.GetAttribute('sqlserver')
    $reportingDatabase = $script:HKReportingDatabase
    if ($reporting) {
        if ($reporting.GetAttribute('sqlserver')) { $reportingServer = $reporting.GetAttribute('sqlserver') }
        $named = $reporting.GetAttribute('sqldbname')
        # The deployment and Reset-ToBaseline.sql scripts only ever touch ConfigMgrHousekeeping.
        if ($named -and $named -ne $script:HKReportingDatabase) {
            throw "The $Environment reportingsql node in '$Path' names database '$named'; only $($script:HKReportingDatabase) is supported."
        }
    }

    $epp = @($nodes | Where-Object { $_.LocalName -eq 'spdwsql' }) | Select-Object -First 1
    if (-not $epp) {
        $epp = @($xml.DocumentElement.ChildNodes | Where-Object {
                $_.NodeType -eq 'Element' -and $_.LocalName -eq 'spdwsql'
            }) | Select-Object -First 1
    }
    $eppServer = $null
    $eppDatabase = $null
    if ($epp -and $epp.GetAttribute('sqlserver') -and $epp.GetAttribute('sqldbname')) {
        $eppServer = $epp.GetAttribute('sqlserver')
        $eppDatabase = $epp.GetAttribute('sqldbname')
    }

    [pscustomobject]@{
        Environment        = $Environment
        SiteCode           = $site.GetAttribute('site').ToUpperInvariant()
        SiteServer         = $site.GetAttribute('sccmserver')
        CMSqlServer        = $site.GetAttribute('sqlserver')
        CMDatabase         = $site.GetAttribute('sccmsqldbname')
        ReportingSqlServer = $reportingServer
        ReportingDatabase  = $reportingDatabase
        EppSqlServer       = $eppServer
        EppDatabase        = $eppDatabase
    }
}

function New-HKOdbcConnectionString {
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Database,
        [switch]$ReadOnly
    )
    $conn = "Driver={ODBC Driver 18 for SQL Server};Server=$Server;Database=$Database;Trusted_Connection=yes;TrustServerCertificate=yes;"
    if ($ReadOnly) { $conn += 'ApplicationIntent=ReadOnly;' }
    $conn
}

function Set-HKConnectionEnvironment {
    <#
        Sets HK_DB_CONN, CM_DB_CONN, CM_SQL_SERVER and CM_SQL_DATABASE (plus EPP_DB_CONN when
        an EPP database is configured) for this process from a Get-HKResource result.
        Values that are already set are kept.
        Returns the names of the variables it set.
    #>
    param([Parameter(Mandatory)]$Resource)
    $values = [ordered]@{
        HK_DB_CONN      = New-HKOdbcConnectionString -Server $Resource.ReportingSqlServer -Database $Resource.ReportingDatabase
        CM_DB_CONN      = New-HKOdbcConnectionString -Server $Resource.CMSqlServer -Database $Resource.CMDatabase -ReadOnly
        CM_SQL_SERVER   = $Resource.CMSqlServer
        CM_SQL_DATABASE = $Resource.CMDatabase
        HK_SITE_CODE    = $Resource.SiteCode
        HK_SITE_SERVER  = $Resource.SiteServer
    }
    if ($Resource.EppSqlServer -and $Resource.EppDatabase) {
        $values['EPP_DB_CONN'] = New-HKOdbcConnectionString -Server $Resource.EppSqlServer -Database $Resource.EppDatabase -ReadOnly
    }
    foreach ($name in $values.Keys) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            [Environment]::SetEnvironmentVariable($name, $values[$name], 'Process')
            $name
        }
    }
}
