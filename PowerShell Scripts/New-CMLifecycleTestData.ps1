#####################################################################
##                                                                 ##
## Creates (or removes) a self-contained set of ConfigMgr test     ##
## objects for exercising the SCCM Lifecycle Automation stages     ##
## (Discover, Archive, Retire, Delete, Reconcile).                 ##
##                                                                 ##
## Collection set:                                                 ##
##   <Prefix> Lifecycle Collection (0 members) with Available      ##
##   deployments of active, retired, already-RETIRED_ and          ##
##   protected applications and packages.                          ##
## Task sequence set:                                              ##
##   <Prefix> Lifecycle TaskSequence (not deployed) with Install   ##
##   Application / Install Package steps that reference active     ##
##   and retired applications and packages, plus a protected task  ##
##   sequence (SkipAutomationRemoval in its description).          ##
## Controls: an unreferenced package and an unreferenced active    ##
##   application.                                                  ##
##                                                                 ##
## Every object name starts with -Prefix (default HKTEST) so the   ##
## set is easy to find and remove with -Remove. Re-running is      ##
## safe: existing objects (including ones already renamed with     ##
## RETIRED_ by the Archive stage) are reused, not duplicated.      ##
##                                                                 ##
## Must be run where the ConfigurationManager module is installed. ##
##                                                                 ##
#####################################################################

<#
.EXAMPLE
    .\New-CMLifecycleTestData.ps1 -Environment UAT -WhatIf
.EXAMPLE
    .\New-CMLifecycleTestData.ps1 -Environment UAT
.EXAMPLE
    .\New-CMLifecycleTestData.ps1 -Environment UAT -Remove
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [ValidateSet('DEV', 'UAT', 'PROD')]
    [string]$Environment = 'UAT',
    [string]$ResourcesPath,
    [string]$SiteCode,
    [string]$SiteServer,
    [ValidatePattern('^[A-Za-z0-9_-]+$')]
    [string]$Prefix = 'HKTEST',
    [ValidatePattern('^[A-Za-z0-9]{3}[0-9A-Fa-f]{5}$')]
    [string]$LimitingCollectionId = 'SMS00001',
    [string]$ManifestPath,
    [switch]$Remove,
    [switch]$AllowProduction
)

$ErrorActionPreference = 'Stop'
$RetiredPrefix = 'RETIRED_'
$ProtectedMarker = 'SkipAutomationRemoval'
$ProgramName = 'Install'

If ($Environment -eq 'PROD' -and -not $AllowProduction)
{
    Throw 'Refusing to create or remove lifecycle test data in PROD. Re-run with -AllowProduction if this is intended.'
}

# ---------------------------------------------------------------------------
# Test object definitions
# ---------------------------------------------------------------------------
$Names = [ordered]@{
    Collection          = "$Prefix Lifecycle Collection"
    ProtectedCollection = "$Prefix Protected Collection"
    AppActive           = "$Prefix App Active"
    AppRetired          = "$Prefix App Retired"
    AppRetiredRenamed   = "$RetiredPrefix$Prefix App Retired Renamed"
    AppProtected        = "$Prefix App Protected"
    AppUnreferenced     = "$Prefix App Unreferenced"
    PkgActive           = "$Prefix Pkg Active"
    PkgRetired          = "$RetiredPrefix$Prefix Pkg Retired"
    PkgProtected        = "$Prefix Pkg Protected"
    PkgUnreferenced     = "$Prefix Pkg Unreferenced"
    TaskSequence        = "$Prefix Lifecycle TaskSequence"
    ProtectedTS         = "$Prefix Protected TaskSequence"
}

$AppDefinitions = @(
    @{ Key = 'AppActive';         Retire = $false; Protected = $false; Deploy = $true;  InTS = $true  }
    @{ Key = 'AppRetired';        Retire = $true;  Protected = $false; Deploy = $true;  InTS = $true  }
    @{ Key = 'AppRetiredRenamed'; Retire = $true;  Protected = $false; Deploy = $true;  InTS = $false }
    @{ Key = 'AppProtected';      Retire = $true;  Protected = $true;  Deploy = $true;  InTS = $false }
    @{ Key = 'AppUnreferenced';   Retire = $false; Protected = $false; Deploy = $false; InTS = $false }
)

$PackageDefinitions = @(
    @{ Key = 'PkgActive';       Protected = $false; Deploy = $true;  InTS = $true  }
    @{ Key = 'PkgRetired';      Protected = $false; Deploy = $true;  InTS = $true  }
    @{ Key = 'PkgProtected';    Protected = $true;  Deploy = $true;  InTS = $false }
    @{ Key = 'PkgUnreferenced'; Protected = $false; Deploy = $false; InTS = $false }
)

Function Get-TestDescription
{
    param([bool]$Protected)
    $Text = "SCCM Lifecycle Automation test object ($Prefix). Safe to delete."
    If ($Protected) { $Text = "$Text $ProtectedMarker" }
    $Text
}

Function Get-NameCandidates
{
    # An Archive run renames objects with RETIRED_, so look for both names.
    param([string]$Name)
    If ($Name.StartsWith($RetiredPrefix)) { @($Name) } Else { @($Name, "$RetiredPrefix$Name") }
}

Function Find-TestApplication
{
    param([string]$Name)
    ForEach ($Candidate in (Get-NameCandidates $Name))
    {
        $Found = Get-CMApplication -Name $Candidate -ErrorAction SilentlyContinue | Select-Object -First 1
        If ($Found) { Return $Found }
    }
}

Function Find-TestPackage
{
    param([string]$Name)
    ForEach ($Candidate in (Get-NameCandidates $Name))
    {
        $Found = Get-CMPackage -Name $Candidate -Fast -ErrorAction SilentlyContinue | Select-Object -First 1
        If ($Found) { Return $Found }
    }
}

Function Find-TestCollection
{
    param([string]$Name)
    ForEach ($Candidate in (Get-NameCandidates $Name))
    {
        $Found = Get-CMCollection -Name $Candidate -ErrorAction SilentlyContinue | Select-Object -First 1
        If ($Found) { Return $Found }
    }
}

Function Find-TestTaskSequence
{
    param([string]$Name)
    ForEach ($Candidate in (Get-NameCandidates $Name))
    {
        $Found = Get-CMTaskSequence -Name $Candidate -Fast -ErrorAction SilentlyContinue | Select-Object -First 1
        If ($Found) { Return $Found }
    }
}

# ---------------------------------------------------------------------------
# Create helpers
# ---------------------------------------------------------------------------
Function New-TestCollection
{
    param([string]$Name, [bool]$Protected)
    $Existing = Find-TestCollection $Name
    If ($Existing) { Write-Host "  = Collection '$($Existing.Name)' ($($Existing.CollectionID)) already exists"; Return $Existing }
    If ($PSCmdlet.ShouldProcess($Name, 'Create device collection'))
    {
        $Created = New-CMCollection -CollectionType Device -Name $Name -LimitingCollectionId $LimitingCollectionId `
            -RefreshType Manual -Comment (Get-TestDescription $Protected)
        Write-Host "  + Collection '$Name' ($($Created.CollectionID))"
        $Created
    }
}

Function New-TestApplication
{
    param([string]$Name, [bool]$Protected)
    $Existing = Find-TestApplication $Name
    If ($Existing) { Write-Host "  = Application '$($Existing.LocalizedDisplayName)' already exists"; Return $Existing }
    If ($PSCmdlet.ShouldProcess($Name, 'Create application with a script deployment type'))
    {
        $null = New-CMApplication -Name $Name -Description (Get-TestDescription $Protected) -Publisher 'HK Lifecycle Test' `
            -SoftwareVersion '1.0' -AutoInstall $true
        $Detection = "if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\HKLifecycleTest\$Prefix') { Write-Output 'Installed' }"
        $null = Add-CMScriptDeploymentType -ApplicationName $Name -DeploymentTypeName "$Name - Script" `
            -InstallCommand 'cmd.exe /c exit 0' -ScriptLanguage PowerShell -ScriptText $Detection `
            -InstallationBehaviorType InstallForSystem -LogonRequirementType WhetherOrNotUserLoggedOn `
            -UserInteractionMode Hidden
        Write-Host "  + Application '$Name'"
        Get-CMApplication -Name $Name
    }
}

Function New-TestPackage
{
    param([string]$Name, [bool]$Protected)
    $Existing = Find-TestPackage $Name
    If (-not $Existing)
    {
        If (-not $PSCmdlet.ShouldProcess($Name, 'Create package (no source files) with an Install program')) { Return }
        $Existing = New-CMPackage -Name $Name -Description (Get-TestDescription $Protected) -Manufacturer 'HK Lifecycle Test' -Version '1.0'
        Write-Host "  + Package '$Name' ($($Existing.PackageID))"
    }
    Else
    {
        Write-Host "  = Package '$($Existing.Name)' ($($Existing.PackageID)) already exists"
    }
    If (-not (Get-CMProgram -PackageId $Existing.PackageID -ProgramName $ProgramName -ErrorAction SilentlyContinue))
    {
        If ($PSCmdlet.ShouldProcess("$($Existing.PackageID) / $ProgramName", 'Create program (allowed in task sequences)'))
        {
            $null = New-CMProgram -PackageId $Existing.PackageID -StandardProgramName $ProgramName -CommandLine 'cmd.exe /c exit 0' `
                -RunType Hidden -ProgramRunType WhetherOrNotUserIsLoggedOn -RunMode RunWithAdministrativeRights
            Set-CMProgram -PackageId $Existing.PackageID -ProgramName $ProgramName -StandardProgram -EnableTaskSequence $true
        }
    }
    $Existing
}

Function Add-TestApplicationDeployment
{
    param($Application, $Collection)
    If (-not $Application -or -not $Collection) { Return }
    $Deployed = @(Get-CMApplicationDeployment -CollectionId $Collection.CollectionID -ErrorAction SilentlyContinue | Where-Object {
            ($_.AssignedCIs -contains $Application.CI_ID) -or ($_.ApplicationName -eq $Application.LocalizedDisplayName)
        })
    If ($Deployed.Count -gt 0) { Write-Host "  = '$($Application.LocalizedDisplayName)' is already deployed to $($Collection.CollectionID)"; Return }
    If ($Application.IsExpired) { Write-Warning "'$($Application.LocalizedDisplayName)' is retired and has no deployment; retired applications cannot be deployed."; Return }
    If ($PSCmdlet.ShouldProcess("$($Application.LocalizedDisplayName) -> $($Collection.CollectionID)", 'Deploy application (Available)'))
    {
        $null = New-CMApplicationDeployment -InputObject $Application -CollectionId $Collection.CollectionID `
            -DeployAction Install -DeployPurpose Available -UserNotification DisplaySoftwareCenterOnly `
            -Comment "$Prefix lifecycle test deployment"
        Write-Host "  + Deployed '$($Application.LocalizedDisplayName)' to $($Collection.CollectionID)"
    }
}

Function Add-TestPackageDeployment
{
    param($Package, $Collection)
    If (-not $Package -or -not $Collection) { Return }
    $Deployed = @(Get-CMPackageDeployment -CollectionId $Collection.CollectionID -ErrorAction SilentlyContinue | Where-Object {
            $_.PackageID -eq $Package.PackageID
        })
    If ($Deployed.Count -gt 0) { Write-Host "  = '$($Package.Name)' is already deployed to $($Collection.CollectionID)"; Return }
    If ($PSCmdlet.ShouldProcess("$($Package.Name) -> $($Collection.CollectionID)", 'Deploy package program (Available)'))
    {
        $null = New-CMPackageDeployment -StandardProgram -PackageId $Package.PackageID -ProgramName $ProgramName `
            -CollectionId $Collection.CollectionID -DeployPurpose Available -Comment "$Prefix lifecycle test deployment"
        Write-Host "  + Deployed '$($Package.Name)' to $($Collection.CollectionID)"
    }
}

Function New-TestTaskSequence
{
    param([string]$Name, [bool]$Protected, [object[]]$Applications, [object[]]$Packages)
    $TaskSequence = Find-TestTaskSequence $Name
    If ($TaskSequence)
    {
        Write-Host "  = Task sequence '$($TaskSequence.Name)' ($($TaskSequence.PackageID)) already exists"
    }
    ElseIf ($PSCmdlet.ShouldProcess($Name, 'Create custom task sequence (not deployed)'))
    {
        $TaskSequence = New-CMTaskSequence -CustomTaskSequence -Name $Name -Description (Get-TestDescription $Protected)
        Write-Host "  + Task sequence '$Name' ($($TaskSequence.PackageID))"
    }
    If (-not $TaskSequence) { Return }

    $ExistingSteps = @(Get-CMTaskSequenceStep -TaskSequencePackageId $TaskSequence.PackageID -ErrorAction SilentlyContinue)
    If ($ExistingSteps.Count -gt 0) { Write-Host "    = $($ExistingSteps.Count) step(s) already present; leaving them unchanged"; Return $TaskSequence }

    $Steps = New-Object System.Collections.Generic.List[object]
    ForEach ($Application in @($Applications | Where-Object { $_ }))
    {
        $Steps.Add((New-CMTSStepInstallApplication -Name "Install $($Application.LocalizedDisplayName)" -Application $Application -ContinueOnInstallError))
    }
    ForEach ($Package in @($Packages | Where-Object { $_ }))
    {
        $Program = Get-CMProgram -PackageId $Package.PackageID -ProgramName $ProgramName
        If ($Program) { $Steps.Add((New-CMTSStepInstallSoftware -Name "Install $($Package.Name)" -Program $Program)) }
    }
    If ($Steps.Count -gt 0 -and $PSCmdlet.ShouldProcess($TaskSequence.PackageID, "Add $($Steps.Count) Install Application / Install Package step(s)"))
    {
        $null = Add-CMTaskSequenceStep -TaskSequencePackageId $TaskSequence.PackageID -Step $Steps.ToArray()
        Write-Host "    + Added $($Steps.Count) step(s)"
    }
    $TaskSequence
}

Function Set-TestApplicationRetired
{
    param([string]$Name)
    $Application = Find-TestApplication $Name
    If (-not $Application) { Return }
    If ($Application.IsExpired) { Write-Host "  = '$($Application.LocalizedDisplayName)' is already retired"; Return }
    If ($PSCmdlet.ShouldProcess($Application.LocalizedDisplayName, 'Retire application'))
    {
        Try
        {
            Suspend-CMApplication -InputObject $Application
            Write-Host "  + Retired '$($Application.LocalizedDisplayName)'"
        }
        Catch
        {
            Write-Warning "Could not retire '$($Application.LocalizedDisplayName)': $($_.Exception.Message)"
        }
    }
}

# ---------------------------------------------------------------------------
# Remove helpers
# ---------------------------------------------------------------------------
Function Remove-TestData
{
    ForEach ($Key in 'TaskSequence', 'ProtectedTS')
    {
        $TaskSequence = Find-TestTaskSequence $Names[$Key]
        If ($TaskSequence -and $PSCmdlet.ShouldProcess("$($TaskSequence.Name) ($($TaskSequence.PackageID))", 'Remove task sequence'))
        {
            Remove-CMTaskSequence -InputObject $TaskSequence -Force
            Write-Host "  - Task sequence '$($TaskSequence.Name)'"
        }
    }

    ForEach ($Key in 'Collection', 'ProtectedCollection')
    {
        $Collection = Find-TestCollection $Names[$Key]
        If (-not $Collection) { Continue }
        ForEach ($Deployment in @(Get-CMApplicationDeployment -CollectionId $Collection.CollectionID -ErrorAction SilentlyContinue))
        {
            If ($PSCmdlet.ShouldProcess("$($Deployment.ApplicationName) -> $($Collection.CollectionID)", 'Remove application deployment'))
            {
                Remove-CMApplicationDeployment -InputObject $Deployment -Force
                Write-Host "  - Application deployment '$($Deployment.ApplicationName)' -> $($Collection.CollectionID)"
            }
        }
        ForEach ($Deployment in @(Get-CMPackageDeployment -CollectionId $Collection.CollectionID -ErrorAction SilentlyContinue))
        {
            If ($PSCmdlet.ShouldProcess("$($Deployment.PackageID) -> $($Collection.CollectionID)", 'Remove package deployment'))
            {
                Remove-CMPackageDeployment -InputObject $Deployment -Force
                Write-Host "  - Package deployment $($Deployment.PackageID) -> $($Collection.CollectionID)"
            }
        }
    }

    ForEach ($Definition in $AppDefinitions)
    {
        $Application = Find-TestApplication $Names[$Definition.Key]
        If ($Application -and $PSCmdlet.ShouldProcess($Application.LocalizedDisplayName, 'Remove application'))
        {
            Remove-CMApplication -InputObject $Application -Force
            Write-Host "  - Application '$($Application.LocalizedDisplayName)'"
        }
    }

    ForEach ($Definition in $PackageDefinitions)
    {
        $Package = Find-TestPackage $Names[$Definition.Key]
        If ($Package -and $PSCmdlet.ShouldProcess("$($Package.Name) ($($Package.PackageID))", 'Remove package'))
        {
            Remove-CMPackage -Id $Package.PackageID -Force
            Write-Host "  - Package '$($Package.Name)'"
        }
    }

    ForEach ($Key in 'Collection', 'ProtectedCollection')
    {
        $Collection = Find-TestCollection $Names[$Key]
        If ($Collection -and $PSCmdlet.ShouldProcess("$($Collection.Name) ($($Collection.CollectionID))", 'Remove collection'))
        {
            Remove-CMCollection -Id $Collection.CollectionID -Force
            Write-Host "  - Collection '$($Collection.Name)'"
        }
    }
}

# ---------------------------------------------------------------------------
# Connect to the site
# ---------------------------------------------------------------------------
If ([string]::IsNullOrWhiteSpace($SiteCode) -or [string]::IsNullOrWhiteSpace($SiteServer))
{
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'Library\Resources.ps1')
    $ResourceArgs = @{ Environment = $Environment }
    If ($ResourcesPath) { $ResourceArgs.Path = $ResourcesPath }
    $Resource = Get-HKResource @ResourceArgs
    If ([string]::IsNullOrWhiteSpace($SiteCode)) { $SiteCode = $Resource.SiteCode }
    If ([string]::IsNullOrWhiteSpace($SiteServer)) { $SiteServer = $Resource.SiteServer }
}
$SiteCode = $SiteCode.ToUpperInvariant()

If ([string]::IsNullOrWhiteSpace($ManifestPath))
{
    $ManifestPath = Join-Path ([IO.Path]::GetTempPath()) ("$Prefix-LifecycleTestData-{0}-{1:yyyyMMdd-HHmmss}.csv" -f $SiteCode, (Get-Date))
}
Else
{
    $ManifestPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ManifestPath)
}

If (-not (Get-Module -Name ConfigurationManager))
{
    If ([string]::IsNullOrWhiteSpace($env:SMS_ADMIN_UI_PATH)) { Throw 'The ConfigMgr console is not installed (SMS_ADMIN_UI_PATH is not set).' }
    Import-Module $env:SMS_ADMIN_UI_PATH.Replace('i386', 'ConfigurationManager.psd1')
}
If (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue))
{
    $null = New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $SiteServer -Scope Script
}

Write-Host "SCCM Lifecycle Automation test data - $Environment site $SiteCode on $SiteServer (prefix '$Prefix')"
Push-Location -Path ("$SiteCode" + ':')
Try
{
    If ($Remove)
    {
        Write-Host 'Removing test objects...'
        Remove-TestData
        Write-Host 'Done.'
        Return
    }

    Write-Host 'Collections...'
    $Collection = New-TestCollection -Name $Names.Collection -Protected $false
    $null = New-TestCollection -Name $Names.ProtectedCollection -Protected $true

    Write-Host 'Applications...'
    $Applications = @{}
    ForEach ($Definition in $AppDefinitions)
    {
        $Applications[$Definition.Key] = New-TestApplication -Name $Names[$Definition.Key] -Protected $Definition.Protected
    }

    Write-Host 'Packages...'
    $Packages = @{}
    ForEach ($Definition in $PackageDefinitions)
    {
        $Packages[$Definition.Key] = New-TestPackage -Name $Names[$Definition.Key] -Protected $Definition.Protected
    }

    Write-Host "Deployments to '$($Names.Collection)'..."
    ForEach ($Definition in @($AppDefinitions | Where-Object { $_.Deploy }))
    {
        Add-TestApplicationDeployment -Application $Applications[$Definition.Key] -Collection $Collection
    }
    ForEach ($Definition in @($PackageDefinitions | Where-Object { $_.Deploy }))
    {
        Add-TestPackageDeployment -Package $Packages[$Definition.Key] -Collection $Collection
    }

    Write-Host 'Task sequences...'
    $TSApplications = @($AppDefinitions | Where-Object { $_.InTS } | ForEach-Object { $Applications[$_.Key] })
    $TSPackages = @($PackageDefinitions | Where-Object { $_.InTS } | ForEach-Object { $Packages[$_.Key] })
    $null = New-TestTaskSequence -Name $Names.TaskSequence -Protected $false -Applications $TSApplications -Packages $TSPackages
    $null = New-TestTaskSequence -Name $Names.ProtectedTS -Protected $true -Applications @($Applications['AppActive']) -Packages @($Packages['PkgActive'])

    # Retire last: retired applications cannot be deployed or added to new task sequence steps.
    Write-Host 'Retiring applications...'
    ForEach ($Definition in @($AppDefinitions | Where-Object { $_.Retire }))
    {
        Set-TestApplicationRetired -Name $Names[$Definition.Key]
    }

    # -----------------------------------------------------------------------
    # Manifest: what was created and what each lifecycle stage should do with it
    # -----------------------------------------------------------------------
    $CollectionRow = Find-TestCollection $Names.Collection
    $ProtectedCollectionRow = Find-TestCollection $Names.ProtectedCollection
    $TaskSequenceRow = Find-TestTaskSequence $Names.TaskSequence
    $ProtectedTSRow = Find-TestTaskSequence $Names.ProtectedTS
    $CollectionName = $Names.Collection
    $TSName = $Names.TaskSequence

    $Manifest = New-Object System.Collections.Generic.List[object]
    Function Add-ManifestRow
    {
        param($Type, $Id, $Name, $Status, $AssociatedWith, $ExpectedDiscovery, $ExpectedArchive)
        $Manifest.Add([pscustomobject][ordered]@{
                ObjectType        = $Type
                ObjectId          = $Id
                Name              = $Name
                Status            = $Status
                AssociatedWith    = $AssociatedWith
                ExpectedDiscovery = $ExpectedDiscovery
                ExpectedArchive   = $ExpectedArchive
            })
    }

    If ($CollectionRow)
    {
        Add-ManifestRow 'Collection' $CollectionRow.CollectionID $CollectionRow.Name 'Active' 'Deployments of all deployed test apps and packages' `
            'Collections with 0 members' 'Archive -CollectionId archives it with its deployments, apps and packages; protected members are skipped'
    }
    If ($ProtectedCollectionRow)
    {
        Add-ManifestRow 'Collection' $ProtectedCollectionRow.CollectionID $ProtectedCollectionRow.Name 'Protected' '' `
            'Collections with 0 members (Protected)' "Refused: $ProtectedMarker in the collection comment"
    }

    ForEach ($Definition in $AppDefinitions)
    {
        $Application = Find-TestApplication $Names[$Definition.Key]
        If (-not $Application) { Continue }
        $Associated = @()
        If ($Definition.Deploy) { $Associated += $CollectionName }
        If ($Definition.InTS) { $Associated += $TSName }
        If ($Definition.Key -eq 'AppActive') { $Associated += $Names.ProtectedTS }
        $Status = If ($Definition.Protected) { 'Protected' } ElseIf ($Application.IsExpired) { 'Retired' } Else { 'Active' }
        $Discovery = If ($Definition.Key -eq 'AppUnreferenced') { 'Active Applications not deployed or referenced in a Task Sequence' }
                     ElseIf ($Definition.Retire) { 'Retired Applications' }
                     Else { 'Not flagged (deployed and referenced); its deployment is flagged as targeting 0 resources' }
        $Archive = If ($Definition.Protected) { "Refused: $ProtectedMarker in the admin comments" }
                   ElseIf ($Application.LocalizedDisplayName.StartsWith($RetiredPrefix)) { 'Archived; rename reports AlreadyRetired' }
                   Else { "Archived and renamed $RetiredPrefix$($Application.LocalizedDisplayName)" }
        Add-ManifestRow 'Application' $Application.ModelName $Application.LocalizedDisplayName $Status ($Associated -join '; ') $Discovery $Archive
    }

    ForEach ($Definition in $PackageDefinitions)
    {
        $Package = Find-TestPackage $Names[$Definition.Key]
        If (-not $Package) { Continue }
        $Associated = @()
        If ($Definition.Deploy) { $Associated += $CollectionName }
        If ($Definition.InTS) { $Associated += $TSName }
        If ($Definition.Key -eq 'PkgActive') { $Associated += $Names.ProtectedTS }
        $Status = If ($Definition.Protected) { 'Protected' } ElseIf ($Package.Name.StartsWith($RetiredPrefix)) { 'Retired' } Else { 'Active' }
        $Discovery = If ($Definition.Deploy) { 'Not flagged (deployed); its deployment is flagged as targeting 0 resources' }
                     Else { 'Standard Packages not deployed or referenced in a Task Sequence' }
        $Archive = If ($Definition.Protected) { "Refused: $ProtectedMarker in the description" }
                   ElseIf ($Package.Name.StartsWith($RetiredPrefix)) { 'Archived; rename reports AlreadyRetired' }
                   Else { "Archived and renamed $RetiredPrefix$($Package.Name)" }
        Add-ManifestRow 'Package' $Package.PackageID $Package.Name $Status ($Associated -join '; ') $Discovery $Archive
    }

    If ($TaskSequenceRow)
    {
        $References = @($TSApplications | Where-Object { $_ } | ForEach-Object { $_.LocalizedDisplayName }) + @($TSPackages | Where-Object { $_ } | ForEach-Object { $_.Name })
        Add-ManifestRow 'TaskSequence' $TaskSequenceRow.PackageID $TaskSequenceRow.Name 'Active' ($References -join '; ') `
            'Task Sequences not deployed' 'Archive -TaskSequenceId archives it with its referenced apps and packages; protected references are skipped'
    }
    If ($ProtectedTSRow)
    {
        Add-ManifestRow 'TaskSequence' $ProtectedTSRow.PackageID $ProtectedTSRow.Name 'Protected' "$($Names.AppActive); $($Names.PkgActive)" `
            'Task Sequences not deployed (Protected)' "Refused: $ProtectedMarker in the description"
    }

    If ($Manifest.Count -gt 0 -and -not $WhatIfPreference)
    {
        $Manifest | Export-Csv -LiteralPath $ManifestPath -NoTypeInformation -Encoding UTF8
        Write-Host "Manifest written to $ManifestPath"
    }
    $Manifest

    $Lifecycle = Join-Path (Split-Path -Parent $PSScriptRoot) 'Invoke-CMHousekeepingLifecycle.ps1'
    $Actor = '"$env:USERDOMAIN\$env:USERNAME"'
    Write-Host ''
    Write-Host 'Next steps:'
    Write-Host "  & '$Lifecycle' -Environment $Environment -Stage Discover"
    If ($CollectionRow) { Write-Host "  & '$Lifecycle' -Environment $Environment -Stage Archive -CollectionId '$($CollectionRow.CollectionID)' -Actor $Actor" }
    If ($TaskSequenceRow) { Write-Host "  & '$Lifecycle' -Environment $Environment -Stage Archive -TaskSequenceId '$($TaskSequenceRow.PackageID)' -Actor $Actor" }
    If ($ProtectedTSRow) { Write-Host "  & '$Lifecycle' -Environment $Environment -Stage Archive -TaskSequenceId '$($ProtectedTSRow.PackageID)' -Actor $Actor   # expect: refused (Protected)" }
    Write-Host "  & '$Lifecycle' -Environment $Environment -Stage Retire"
    Write-Host "  Clean up: & '$PSCommandPath' -Environment $Environment -Prefix $Prefix -Remove"
}
Finally
{
    Pop-Location
}
