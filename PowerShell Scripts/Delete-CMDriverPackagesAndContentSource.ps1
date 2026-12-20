#####################################################################
##                                                                 ##
## Script to delete a list of driver packages from ConfigMgr.      ##
## The script will also delete the content source directory        ##
## for each package.                                               ##
##                                                                 ##
## Must be run where the ConfigurationManager module is installed. ##
##                                                                 ##
## Requires read access to the ConfigMgr database.                 ##
##                                                                 ##
## Provide a list of driver package names and PackageIDs in a      ##
## CSV format.                                                     ##
##                                                                 ##
## Use the $Results variable after execution to view successful    ##
## or unsuccessful content source deletions.                       ##
##                                                                 ##
#####################################################################

#Requires -Version 5.0

[CmdletBinding(SupportsShouldProcess)]
param()

# CSV file with two columns, headers: Name, PackageID
$PackagesToDelete = Import-CSV -Path "C:\Temp\Driver Packages To Delete.csv"

# Variables
$script:dataSource = if ($env:CM_SQL_SERVER) { $env:CM_SQL_SERVER } else { 'MyConfigMgrSQLServer' } # From Library\Resources.xml via Invoke-CMHousekeepingLifecycle.ps1 
$script:database = if ($env:CM_SQL_DATABASE) { $env:CM_SQL_DATABASE } else { 'CM_ABC' }
$PackageSource = "\\FileServer\PackageSource" # Package source share. This will be used to help identify content source locations that may be used by other content in ConfigMgr.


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


#####################
## Delete packages ##
#####################

$PackageSourceList = New-Object System.Collections.ArrayList
Foreach ($Package in $PackagesToDelete)
{
    Write-Host "Processing driver package '$($Package.Name)'" -ForegroundColor Yellow
    Write-Host "  Package ID: $($Package.PackageID)" -ForegroundColor Green
    Try
    {
        $Pkg = Get-CMDriverPackage -Id $Package.PackageID -ErrorAction Stop   
    }
    Catch
    {
        Write-host "  An error occured: $_" -ForegroundColor Red
        Continue
    }
    If ($Pkg)
    {
        Write-host "  Found package" -ForegroundColor Green
        $ContentLocation = $Pkg.PkgSourcePath
        Write-Host "  Content source: '$ContentLocation'" -ForegroundColor Green

        # Delete Package
        Try
        {
            If ($PSCmdlet.ShouldProcess("$($Pkg.PackageID) '$($Package.Name)'", 'Remove driver package'))
            {
                $Pkg | Remove-CMDriverPackage -Force -ErrorAction Stop
                Write-Host "  Successfully deleted driver package!" -ForegroundColor Green
                [void]$PackageSourceList.Add($ContentLocation)
            }
            ElseIf ($WhatIfPreference)
            {
                # Preview the content cleanup as well
                [void]$PackageSourceList.Add($ContentLocation)
            }
        }
        Catch
        {
            Write-Host "  An error occured attempting to delete the package: $_" -ForegroundColor Red
            Continue
        }
    }
    Else
    {
        Write-Host "  Driver package not found!" -ForegroundColor Red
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
