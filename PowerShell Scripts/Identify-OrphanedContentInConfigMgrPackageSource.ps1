## This PowerShell script can help to identify orphaned content in your ConfigMgr Package Source share.
## It works by scanning the Package Source share (up to the depth you specify), extracting content source locations from the ConfigMgr database, and comparing the two
## The resulting CSV will need manually reviewing and cleaning as top-level directories will also be referenced by lower-level directories
## The script will take time to run depending on the number of directories in your package source and the number of content source locations in ConfigMgr

# Variables
$script:dataSource = if ($env:CM_SQL_SERVER) { $env:CM_SQL_SERVER } else { 'MYSQLSERVER' } # Set-HKConnectionEnvironment (Library\Resources.ps1) sets CM_SQL_* from Resources.xml 
$script:database = if ($env:CM_SQL_DATABASE) { $env:CM_SQL_DATABASE } else { 'CM_ABC' }
$PackageSource = "\\sccm-sofs\PackageSource"
$SearchDepth = 8

# Get Package source directories recursively
Try
{
    Write-host "Scanning PackageSource directory tree..."
    $ContentSourceDirectories = Get-Childitem -Path $PackageSource -Recurse -Directory -Depth $SearchDepth -ErrorAction Stop
    Write-host "Found $($ContentSourceDirectories.Count) directories in the package source"
}
Catch
{
    Write-Error -Message "Failed to get package source directories: $($_.Exception.Message)"
    Return
}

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

# Get content locations for all packages / deployment types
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
    $Results = Get-SQLData -Query $Query 
    Write-host "Found $($Results.Count) content source locations in ConfigMgr"
}
Catch
{
    Write-Error -Message "Failed to load content source locations from SCCM database: $($_.Exception.Message)"
    Return
}
# An empty reference list would make every folder look unreferenced, so stop rather than continue.
If (-not $Results)
{
    Write-Error -Message "No content source locations were returned from the SCCM database. Stopping."
    Return
}

# Identify locations that are valid and in use by comparing the content source list from ConfigMgr with the directory list in the package source.
# Paths are compared as plain strings (case-insensitive, trailing '\' ignored), never as regex or wildcard patterns,
# so 'App1' does not match 'App10' and folder names containing [ ] are handled literally.
Write-host "Building a list of valid directories from the package source"
$ReferencedSources = New-Object System.Collections.ArrayList
foreach ($Item in @($Results.Source))
{
    $Item = ([string]$Item).Trim()
    # Some content references wim files directly
    If ($Item.EndsWith('.wim', [StringComparison]::OrdinalIgnoreCase))
    {
        $Item = $Item.Substring(0, [Math]::Max($Item.LastIndexOf('\'), 0))
    }
    $Item = $Item.TrimEnd('\')
    If ($Item)
    {
        [void]$ReferencedSources.Add($Item)
    }
}

# A directory is valid when it is a referenced content source or lies inside one
$AllValidDirectories = New-Object System.Collections.ArrayList
foreach ($Directory in @($ContentSourceDirectories.FullName))
{
    $NormalizedDirectory = ([string]$Directory).TrimEnd('\')
    foreach ($Item in $ReferencedSources)
    {
        If ([string]::Equals($NormalizedDirectory, $Item, [StringComparison]::OrdinalIgnoreCase) -or $NormalizedDirectory.StartsWith("$Item\", [StringComparison]::OrdinalIgnoreCase))
        {
            [void]$AllValidDirectories.Add($Directory)
            break
        }
    }
}
Write-host "Found $($AllValidDirectories.Count) valid directories in the package source list"

# Valid directories and all of their parent directories are in use
$InUseDirectories = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($ValidDirectory in $AllValidDirectories)
{
    $Path = ([string]$ValidDirectory).TrimEnd('\')
    while ($Path -and $InUseDirectories.Add($Path))
    {
        $Separator = $Path.LastIndexOf('\')
        If ($Separator -le 1)
        {
            break
        }
        $Path = $Path.Substring(0, $Separator)
    }
}

# Extract the list of directories in the package source that are not referenced in ConfigMgr
Write-host "Building a list of unreferenced directories in the package source"
$UnreferencedDirectories = New-Object System.Collections.ArrayList
foreach ($ContentSourceDirectory in @($ContentSourceDirectories.FullName))
{
    If (-not $InUseDirectories.Contains(([string]$ContentSourceDirectory).TrimEnd('\')))
    {
        [void]$UnreferencedDirectories.Add($ContentSourceDirectory)
    }
}
Write-Host "Found $($UnreferencedDirectories.Count) directories not identified with any package content in SCCM"
$UnreferencedDirectories | Out-File C:\temp\UnreferencedDirectories.csv -Force