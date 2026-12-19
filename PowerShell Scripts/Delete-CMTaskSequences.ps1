#####################################################################
##                                                                 ##
## Script to delete a list of task sequences from ConfigMgr.       ##
##                                                                 ##
## Must be run where the ConfigurationManager module is installed. ##
##                                                                 ##
#####################################################################

[CmdletBinding(SupportsShouldProcess)]
param()

$TaskSequencesToDelete = @(
    'TaskSequence1'
    'TaskSequence2'
)

# Load the ConfigMgr module
Import-Module $env:SMS_ADMIN_UI_PATH.Replace('i386','ConfigurationManager.psd1')
$SiteCode = (Get-PSDrive -PSProvider CMSITE).Name
Set-Location ("$SiteCode" + ":")


###########################
## Delete task sequences ##
###########################

Foreach ($TaskSequence in $TaskSequencesToDelete)
{
    Write-Host "Processing task sequence '$TaskSequence'" -ForegroundColor Yellow
    Try
    {
        $Found = @(Get-CMTaskSequence -Name $TaskSequence -ErrorAction Stop)
    }
    Catch
    {
        Write-host "  An error occured: $_" -ForegroundColor Red
        Continue
    }
    # -Name accepts wildcards: only continue when exactly one object has exactly this name
    If ($Found.Count -gt 1)
    {
        Write-Host "  '$TaskSequence' matches $($Found.Count) task sequences (wildcard or duplicate name)...skipping" -ForegroundColor Red
        Continue
    }
    $TS = $Found | Where-Object { $_.Name -eq $TaskSequence }
    If ($TS)
    {
        Write-host "  Found task sequence with Package ID '$($TS.PackageID)'" -ForegroundColor Green

        # Delete task sequence
        Try
        {
            If (-not $PSCmdlet.ShouldProcess("'$TaskSequence'", 'Remove task sequence'))
            {
                Continue
            }
            $TS | Remove-CMTaskSequence -Force -ErrorAction Stop
            Write-Host "  Successfully deleted task sequence!" -ForegroundColor Green
        }
        Catch
        {
            Write-Host "  An error occured attempting to delete the task sequence: $_" -ForegroundColor Red
            Continue
        }
    }
    Else
    {
        Write-Host "  Task sequence not found!" -ForegroundColor Red
    }
}