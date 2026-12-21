#####################################################################
##                                                                 ##
## Deletes one archived ConfigMgr object.                          ##
##                                                                 ##
## Called by `python -m collector delete` for Archived objects     ##
## whose deletion date (archive date + 30 days) has passed.        ##
## The object's comment / description is re-read first and the    ##
## object is not deleted if it contains SkipAutomationRemoval.     ##
## Content source folders are not deleted.                         ##
##                                                                 ##
## Writes one JSON line: ObjectType, ObjectId, Name, Status,       ##
## Message.                                                        ##
## Status: Deleted | WhatIf | NotFound | Ambiguous | Protected |   ##
##         NotSupported | Failed                                   ##
##                                                                 ##
## Must be run where the ConfigurationManager module is installed. ##
##                                                                 ##
#####################################################################

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ObjectType,
    [string]$ObjectId,
    [string]$ProtectionMarker = 'SkipAutomationRemoval'
)

$Result = [ordered]@{ ObjectType = $ObjectType; ObjectId = $ObjectId; Name = $null; Status = 'Failed'; Message = $null }

# Object types whose display name is LocalizedDisplayName rather than Name
$LocalizedNameTypes = @('Application', 'ConfigurationItem', 'ConfigurationBaseline', 'SoftwareUpdateGroup')

Try
{
    If ([string]::IsNullOrWhiteSpace($ObjectType) -or [string]::IsNullOrWhiteSpace($ObjectId))
    {
        Throw '-ObjectType and -ObjectId are required.'
    }
    If ($ObjectType -eq 'Deployment')
    {
        $Result.Status = 'NotSupported'
        $Result.Message = 'Deployments are removed with the -Group deployment scripts; nothing was deleted.'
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
            $Result.Message = "$ObjectType '$ObjectId' matched $($Found.Count) objects; nothing was deleted."
        }
        Else
        {
            $Object = $Found[0]
            $Name = If ($LocalizedNameTypes -contains $ObjectType) { [string]$Object.LocalizedDisplayName } Else { [string]$Object.Name }
            $Result.Name = $Name

            # Collections keep the marker in Comment, packages and task sequences in Description,
            # applications and compliance objects in LocalizedDescription.
            $Comments = @(Foreach ($Property in 'Comment', 'Description', 'LocalizedDescription')
            {
                If ($Object.PSObject.Properties[$Property]) { [string]$Object.$Property }
            })
            If ($Comments | Where-Object { $_.IndexOf($ProtectionMarker, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
            {
                $Result.Status = 'Protected'
                $Result.Message = "$ObjectType '$Name' has $ProtectionMarker in its comment or description; nothing was deleted."
            }
            ElseIf (-not $PSCmdlet.ShouldProcess("$ObjectType '$Name' ($ObjectId)", 'Delete from ConfigMgr'))
            {
                $Result.Status = 'WhatIf'
                $Result.Message = 'Deletion skipped (WhatIf/Confirm).'
            }
            Else
            {
                Switch ($ObjectType)
                {
                    'Application'           { $Object | Remove-CMApplication -Force -ErrorAction Stop }
                    'Package'               { $Object | Remove-CMPackage -Force -ErrorAction Stop }
                    'DriverPackage'         { $Object | Remove-CMDriverPackage -Force -ErrorAction Stop }
                    'TaskSequence'          { $Object | Remove-CMTaskSequence -Force -ErrorAction Stop }
                    'BootImage'             { $Object | Remove-CMBootImage -Force -ErrorAction Stop }
                    'OSImage'               { $Object | Remove-CMOperatingSystemImage -Force -ErrorAction Stop }
                    'OSUpgradePackage'      { $Object | Remove-CMOperatingSystemInstaller -Force -ErrorAction Stop }
                    'UpdatePackage'         { $Object | Remove-CMSoftwareUpdateDeploymentPackage -Force -ErrorAction Stop }
                    'Collection'            { $Object | Remove-CMCollection -Force -ErrorAction Stop }
                    'SoftwareUpdateGroup'   { $Object | Remove-CMSoftwareUpdateGroup -Force -ErrorAction Stop }
                    'ConfigurationItem'     { $Object | Remove-CMConfigurationItem -Force -ErrorAction Stop }
                    'ConfigurationBaseline' { $Object | Remove-CMBaseline -Force -ErrorAction Stop }
                }
                $Result.Status = 'Deleted'
                $Result.Message = "Deleted $ObjectType '$Name' from ConfigMgr. Content source files were not deleted."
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
