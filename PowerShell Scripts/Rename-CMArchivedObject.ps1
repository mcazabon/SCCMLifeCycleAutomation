#####################################################################
##                                                                 ##
## Renames an archived ConfigMgr object by adding a retirement     ##
## prefix (default RETIRED_) to its name, then moves it into the   ##
## retired console folder (default "Retired", created if missing)  ##
## under the object's node, e.g. Package\Retired.                  ##
##                                                                 ##
## Called by `python -m collector archive` after a successful      ##
## archive and by `python -m collector retire`. Writes one JSON    ##
## line: ObjectType, ObjectId, OldName, NewName, Status, Message,  ##
## FolderPath, FolderStatus, FolderMessage.                        ##
## Status: Renamed | AlreadyRetired | WhatIf | NotFound |          ##
##         Ambiguous | NotSupported | Failed                       ##
## FolderStatus: Moved | AlreadyInFolder | WhatIf | NotSupported | ##
##               Failed | Skipped (rename did not succeed)         ##
##                                                                 ##
## Must be run where the ConfigurationManager module is installed. ##
##                                                                 ##
#####################################################################

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ObjectType,
    [string]$ObjectId,
    [ValidatePattern('^[A-Za-z0-9_-]+$')]
    [string]$Prefix = 'RETIRED_',
    [ValidatePattern('^[A-Za-z0-9_ -]+$')]
    [string]$RetiredFolder = 'Retired'
)

$Result = [ordered]@{ ObjectType = $ObjectType; ObjectId = $ObjectId; OldName = $null; NewName = $null; Status = 'Failed'; Message = $null
                      FolderPath = $null; FolderStatus = 'Skipped'; FolderMessage = $null }

# Object types whose display name is LocalizedDisplayName rather than Name
$LocalizedNameTypes = @('Application', 'ConfigurationItem', 'ConfigurationBaseline', 'SoftwareUpdateGroup')

# Console folder node (site drive root) for each object type; collections depend on CollectionType
$FolderRoots = @{
    Application           = 'Application'
    Package               = 'Package'
    DriverPackage         = 'DriverPackage'
    TaskSequence          = 'TaskSequence'
    BootImage             = 'BootImage'
    OSImage               = 'OperatingSystemImage'
    OSUpgradePackage      = 'OperatingSystemInstaller'
    ConfigurationItem     = 'ConfigurationItem'
    ConfigurationBaseline = 'ConfigurationBaseline'
}
# Types identified by ModelName (others by PackageID/CollectionID) when listing folder contents
$ModelNameTypes = @('Application', 'ConfigurationItem', 'ConfigurationBaseline')

Try
{
    If ([string]::IsNullOrWhiteSpace($ObjectType) -or [string]::IsNullOrWhiteSpace($ObjectId))
    {
        Throw '-ObjectType and -ObjectId are required.'
    }
    If ($ObjectType -eq 'Deployment')
    {
        $Result.Status = 'NotSupported'
        $Result.Message = 'Deployments have no editable name; nothing was renamed.'
    }
    Else
    {
        # Load the ConfigMgr module
        Import-Module $env:SMS_ADMIN_UI_PATH.Replace('i386','ConfigurationManager.psd1')
        $SiteCode = (Get-PSDrive -PSProvider CMSITE).Name
        Set-Location ("$SiteCode" + ":")

        $Found = @(Switch ($ObjectType)
        {
            'Application'           { Get-CMApplication -ModelName $ObjectId -ErrorAction Stop }
            'Package'               { Get-CMPackage -Id $ObjectId -Fast -ErrorAction Stop }
            'DriverPackage'         { Get-CMDriverPackage -Id $ObjectId -Fast -ErrorAction Stop }
            'TaskSequence'          { Get-CMTaskSequence -TaskSequencePackageId $ObjectId -Fast -ErrorAction Stop }
            'BootImage'             { Get-CMBootImage -Id $ObjectId -ErrorAction Stop }
            'OSImage'               { Get-CMOperatingSystemImage -Id $ObjectId -ErrorAction Stop }
            'OSUpgradePackage'      { Get-CMOperatingSystemInstaller -Id $ObjectId -ErrorAction Stop }
            'UpdatePackage'         { Get-CMSoftwareUpdateDeploymentPackage -Id $ObjectId -ErrorAction Stop }
            'Collection'            { Get-CMCollection -Id $ObjectId -ErrorAction Stop }
            'SoftwareUpdateGroup'   { Get-CMSoftwareUpdateGroup -Id $ObjectId -ErrorAction Stop }
            'ConfigurationItem'     { Get-CMConfigurationItem -Fast -ErrorAction Stop | Where-Object { $_.ModelName -eq $ObjectId } }
            'ConfigurationBaseline' { Get-CMBaseline -Fast -ErrorAction Stop | Where-Object { $_.ModelName -eq $ObjectId } }
            Default                 { Throw "Object type '$ObjectType' is not supported." }
        })

        If ($Found.Count -eq 0)
        {
            $Result.Status = 'NotFound'
            $Result.Message = "$ObjectType '$ObjectId' was not found in ConfigMgr."
        }
        ElseIf ($Found.Count -gt 1)
        {
            $Result.Status = 'Ambiguous'
            $Result.Message = "$ObjectType '$ObjectId' matched $($Found.Count) objects; nothing was renamed."
        }
        Else
        {
            $Object = $Found[0]
            $OldName = If ($LocalizedNameTypes -contains $ObjectType) { [string]$Object.LocalizedDisplayName } Else { [string]$Object.Name }
            $Result.OldName = $OldName
            If ([string]::IsNullOrEmpty($OldName))
            {
                Throw "$ObjectType '$ObjectId' has no name to rename."
            }
            If ($OldName.StartsWith($Prefix, [System.StringComparison]::OrdinalIgnoreCase))
            {
                $Result.NewName = $OldName
                $Result.Status = 'AlreadyRetired'
                $Result.Message = "Name already starts with '$Prefix'."
            }
            Else
            {
                $NewName = $Prefix + $OldName
                $Result.NewName = $NewName
                If (-not $PSCmdlet.ShouldProcess("$ObjectType '$OldName' ($ObjectId)", "Rename to '$NewName'"))
                {
                    $Result.Status = 'WhatIf'
                    $Result.Message = 'Rename skipped (WhatIf/Confirm).'
                }
                Else
                {
                    Switch ($ObjectType)
                    {
                        'Application'           { Set-CMApplication -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'Package'               { Set-CMPackage -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'DriverPackage'         { Set-CMDriverPackage -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'TaskSequence'          { Set-CMTaskSequence -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'BootImage'             { Set-CMBootImage -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'OSImage'               { Set-CMOperatingSystemImage -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'OSUpgradePackage'      { Set-CMOperatingSystemInstaller -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'UpdatePackage'         { Set-CMSoftwareUpdateDeploymentPackage -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'Collection'            { Set-CMCollection -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'SoftwareUpdateGroup'   { Set-CMSoftwareUpdateGroup -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'ConfigurationItem'     { Set-CMConfigurationItem -InputObject $Object -NewName $NewName -ErrorAction Stop }
                        'ConfigurationBaseline' { Set-CMBaseline -InputObject $Object -NewName $NewName -ErrorAction Stop }
                    }
                    $Result.Status = 'Renamed'
                    $Result.Message = "Renamed '$OldName' to '$NewName'."
                }
            }

            If ('Renamed', 'AlreadyRetired' -contains $Result.Status)
            {
                Try
                {
                    $Root = If ($ObjectType -eq 'Collection')
                    {
                        Switch ([int]$Object.CollectionType) { 1 { 'UserCollection' } 2 { 'DeviceCollection' } Default { $null } }
                    }
                    Else { $FolderRoots[$ObjectType] }
                    If (-not $Root)
                    {
                        $Result.FolderStatus = 'NotSupported'
                        $Result.FolderMessage = "$ObjectType objects are not moved into a console folder."
                    }
                    Else
                    {
                        $RootPath = "$($SiteCode):\$Root"
                        $FolderPath = "$RootPath\$RetiredFolder"
                        $Result.FolderPath = $FolderPath
                        $IdProperty = If ($ModelNameTypes -contains $ObjectType) { 'ModelName' } ElseIf ($ObjectType -eq 'Collection') { 'CollectionID' } Else { 'PackageID' }
                        $FolderExists = Test-Path -Path $FolderPath
                        $InFolder = @(If ($FolderExists)
                        {
                            Get-ChildItem -Path $FolderPath -ErrorAction Stop | Where-Object { [string]$_.$IdProperty -eq [string]$Object.$IdProperty }
                        })

                        If ($InFolder.Count -gt 0)
                        {
                            $Result.FolderStatus = 'AlreadyInFolder'
                            $Result.FolderMessage = "Already in '$FolderPath'."
                        }
                        ElseIf (-not $PSCmdlet.ShouldProcess("$ObjectType '$($Result.NewName)' ($ObjectId)", "Move to folder '$FolderPath'"))
                        {
                            $Result.FolderStatus = 'WhatIf'
                            $Result.FolderMessage = 'Folder move skipped (WhatIf/Confirm).'
                        }
                        Else
                        {
                            If (-not $FolderExists)
                            {
                                [void](New-Item -Path $RootPath -Name $RetiredFolder -ErrorAction Stop)
                            }
                            Move-CMObject -FolderPath $FolderPath -InputObject $Object -ErrorAction Stop
                            $Result.FolderStatus = 'Moved'
                            $Result.FolderMessage = "Moved to '$FolderPath'."
                        }
                    }
                }
                Catch
                {
                    # The rename stands; only the folder move is reported as failed
                    $Result.FolderStatus = 'Failed'
                    $Result.FolderMessage = "$_"
                }
            }
            ElseIf ($Result.Status -eq 'WhatIf')
            {
                $Result.FolderStatus = 'WhatIf'
                $Result.FolderMessage = "Would move to the '$RetiredFolder' folder."
            }
        }
    }
}
Catch
{
    $Result.Status = 'Failed'
    $Result.Message = "$_"
}

# ASCII-only JSON so the caller can decode it regardless of the console code page
$Json = [pscustomobject]$Result | ConvertTo-Json -Compress
$Json = [regex]::Replace($Json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
$Json
