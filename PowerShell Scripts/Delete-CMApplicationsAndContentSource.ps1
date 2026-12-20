#####################################################################
##                                                                 ##
## Script to delete a list of applications from ConfigMgr.         ##
## The script will also delete the content source directory        ##
## for each deployment type in each application.                   ##
##                                                                 ##
## Must be run where the ConfigurationManager module is installed. ##
##                                                                 ##
## Requires read access to the ConfigMgr database.                 ##
##                                                                 ##
## Use the $Results variable after execution to view successful    ##
## or unsuccessful content source deletions.                       ##
##                                                                 ##
#####################################################################

#Requires -Version 5.0

[CmdletBinding(SupportsShouldProcess)]
param()

# Enter the application display names
$ApplicationsToDelete = @(
    'MyApp1'
    'MyApp2'
)

# Variables
$script:dataSource = if ($env:CM_SQL_SERVER) { $env:CM_SQL_SERVER } else { 'CMSQLServer' } # From Library\Resources.xml via Invoke-CMHousekeepingLifecycle.ps1 
$script:database = if ($env:CM_SQL_DATABASE) { $env:CM_SQL_DATABASE } else { 'CM_ABC' }
$PackageSource = "\\Server\PackageSource" # Package source share. This will be used to help identify content source locations that may be used by other content in ConfigMgr.


# Function to query ConfigMgr database
function Get-SQLData {
    param($Query)
    $connectionString = "Server=$dataSource;Database=$database;Integrated Security=SSPI;"
    $connection = New-Object -TypeName System.Data.SqlClient.SqlConnection
    $connection.ConnectionString = $connectionString
    $connection.Open()
    
    $command = $connection.CreateCommand()
    $command.CommandText = $Query
    $reader = $command.ExecuteReader()
    $table = New-Object -TypeName 'System.Data.DataTable'
    $table.Load($reader)
    
    # Close the connection
    $connection.Close()
    
    return $Table
}


###############################################################
## Get content locations for all packages / deployment types ##
###############################################################

# v_ContentInfo is empty at a CAS, so application deployment type locations are also read from
# their XML, and individual driver source folders from fn_ListDriverCIs.
$Query = "
Select Source from SMSPackages_All
where Source like '$PackageSource\%'
UNION
Select ContentSource
from v_Contentinfo
Where ContentSource like '$PackageSource%'
and DisplayName like '%DeploymentType%'
UNION
Select loc.n.value('.', 'nvarchar(1000)')
from v_ConfigurationItems ci
cross apply ci.SDMPackageDigest.nodes('//*:Content/*:Location') as loc(n)
where ci.CIType_ID = 21 and ci.IsLatest = 1 and ci.IsTombstoned = 0
and loc.n.value('.', 'nvarchar(1000)') like '$PackageSource%'
UNION
Select ContentSourcePath
from fn_ListDriverCIs(1033)
where ContentSourcePath like '$PackageSource%'
Order by Source
"

Try
{
    Write-host "Loading content source location list from ConfigMgr database"
    $CMContentSources = Get-SQLData -Query $Query 
    Write-host "Found $($CMContentSources.Count) content source locations in ConfigMgr"
}
Catch
{
    Write-Error -Message "Failed to load content source locations from SCCM database: $($_.Exception.Message)"
    Return
}
# An empty reference list would make every folder look unreferenced, so stop rather than continue.
If (-not $CMContentSources)
{
    Write-Error -Message "No content source locations were returned from the SCCM database. Stopping."
    Return
}


# Load the ConfigMgr module
Import-Module $env:SMS_ADMIN_UI_PATH.Replace('i386','ConfigurationManager.psd1')
$SiteCode = (Get-PSDrive -PSProvider CMSITE).Name
Set-Location ("$SiteCode" + ":")


#########################
## Delete applications ##
#########################

$PackageSourceList = New-Object System.Collections.ArrayList
Foreach ($ApplicationName in $ApplicationsToDelete)
{
    Write-Host "Processing app '$ApplicationName'" -ForegroundColor Yellow
    Try
    {
        $FoundApps = @(Get-CMApplication -Name $ApplicationName -ErrorAction Stop)
    }
    Catch
    {
        Write-host "  An error occured: $_" -ForegroundColor Red
        Continue
    }
    # -Name accepts wildcards: only continue when exactly one application has exactly this name
    If ($FoundApps.Count -gt 1)
    {
        Write-Host "  '$ApplicationName' matches $($FoundApps.Count) applications (wildcard or duplicate name)...skipping" -ForegroundColor Red
        Continue
    }
    $App = $FoundApps | Where-Object { $_.LocalizedDisplayName -eq $ApplicationName }
    If ($App)
    {
        Write-host "  Found app" -ForegroundColor Green

        # Check for dependencies
        If ($App.NumberOfDependentDTs + $app.NumberOfDependentTS -ge 1)
        {
            Write-host "  App is a dependency...cannot delete" -ForegroundColor Yellow
        }
        Else
        {
            # Get DTs and content source locations
            [xml]$AppXML = $App.SDMPackageXML
            [array]$DeploymentTypes = $AppXML.AppMgmtDigest.DeploymentType
            Write-Host "  Found $($DeploymentTypes.Count) deployment type/s" -ForegroundColor Green 
            $ContentLocations = New-Object System.Collections.ArrayList      
            foreach ($DeploymentType in $DeploymentTypes)
            {      
                [xml]$OuterXML = $DeploymentType.OuterXml
                # A deployment type can have several content locations (e.g. separate uninstall content) or none
                Foreach ($DTContentLocation in @($OuterXML.DeploymentType.Installer.Contents.Content.Location))
                {
                    If (-not [string]::IsNullOrWhiteSpace([string]$DTContentLocation))
                    {
                        Write-host "  Found deployment type content source: '$DTContentLocation'" -ForegroundColor Green
                        [void]$ContentLocations.Add([string]$DTContentLocation)
                    }
                }
            }

            # Delete App
            Try
            {
                If ($PSCmdlet.ShouldProcess("'$ApplicationName'", 'Remove application'))
                {
                    $App | Remove-CMApplication -Force -ErrorAction Stop
                    Write-Host "  Successfully deleted app!" -ForegroundColor Green
                }
                ElseIf (-not $WhatIfPreference)
                {
                    Continue
                }
                # Under -WhatIf the content locations are still added so that the content cleanup is previewed
                foreach ($ContentLocation in $ContentLocations)
                {
                    [void]$PackageSourceList.Add($ContentLocation)
                }
            }
            Catch
            {
                Write-Host "  An error occured attempting to delete the app: $_" -ForegroundColor Red
                Continue
            }
        }
    }
    Else
    {
        Write-Host "  App not found!" -ForegroundColor Red
    }
}


######################################
## Cleanup Package source locations ##
######################################

Write-host "=========================================================="
Write-Host "Running content source cleanup" -ForegroundColor Yellow

$SuccessfulDeletions = New-Object System.Collections.ArrayList
$UnsuccessfulDeletions = New-Object System.Collections.ArrayList

# Normalised reference list (trimmed, no trailing '\'); paths are compared case-insensitively as strings,
# never as regex or wildcard patterns.
$ReferencedSources = New-Object System.Collections.ArrayList
Foreach ($Source in @($CMContentSources.Source))
{
    If (-not [string]::IsNullOrWhiteSpace([string]$Source))
    {
        [void]$ReferencedSources.Add(([string]$Source).Trim().TrimEnd('\'))
    }
}

Foreach ($Location in ($PackageSourceList | Select-Object -Unique))
{
    $NormalizedLocation = ([string]$Location).Trim().TrimEnd('\')
    If (-not $NormalizedLocation)
    {
        Write-host "  Skipping an empty content location" -ForegroundColor DarkYellow
        Continue
    }

    # The location must be referenced exactly once (by the deleted content itself), and no other content
    # may live in a parent or child folder of it.
    $ExactReferences = 0
    $RelatedReferences = 0
    Foreach ($Source in $ReferencedSources)
    {
        If ([string]::Equals($Source, $NormalizedLocation, [StringComparison]::OrdinalIgnoreCase))
        {
            $ExactReferences++
        }
        ElseIf ($Source.StartsWith("$NormalizedLocation\", [StringComparison]::OrdinalIgnoreCase) -or $NormalizedLocation.StartsWith("$Source\", [StringComparison]::OrdinalIgnoreCase))
        {
            $RelatedReferences++
        }
    }
    If ($ExactReferences -eq 0)
    {
        Write-host "  Location '$Location' was not found in the ConfigMgr content source list...not deleting it" -ForegroundColor DarkYellow
        Continue
    }
    If ($ExactReferences -gt 1 -or $RelatedReferences -gt 0)
    {
        Write-host "  Location '$Location' is referenced by other content in ConfigMgr (same, parent or child folder)...not deleting it" -ForegroundColor DarkYellow
        Continue
    }
    If (-not $PSCmdlet.ShouldProcess($Location, 'Delete content source directory'))
    {
        Continue
    }

    Try
    {
        Write-host "Deleting $Location" -ForegroundColor Yellow
        # Need to use RMDIR as Remove-Item does not like 'illegal' characters
        $cmdstring = "/c RMDIR /S /Q ""$Location"""
        cmd.exe $cmdstring
        $RmdirExitCode = $LASTEXITCODE
        If ($RmdirExitCode -eq 0)
        {
            [void]$SuccessfulDeletions.Add("$Location")
        }
        Else
        {
            [void]$UnsuccessfulDeletions.Add([pscustomobject]@{
                Path = "$Location"
                Error = "RMDIR failed with exit code $RmdirExitCode"
            })
        }
    }
    Catch
    {
        [void]$UnsuccessfulDeletions.Add([pscustomobject]@{
            Path = "$Location"
            Error = $_.Exception.Message
        })
    }
}

# Return results
Class Deletions
{
    $SuccessfulDeletions
    $UnsuccessfulDeletions
    $SuccessfulDeletionsCount
    $UnsuccessfulDeletionsCount   
}

$Results = New-Object Deletions
$Results.SuccessfulDeletions = $SuccessfulDeletions
$Results.SuccessfulDeletionsCount = $SuccessfulDeletions.Count
$Results.UnsuccessfulDeletions = $UnsuccessfulDeletions
$Results.UnsuccessfulDeletionsCount = $UnsuccessfulDeletions.Count

Return $Results | fl
