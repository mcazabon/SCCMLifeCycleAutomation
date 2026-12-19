#requires -Version 5.1
[CmdletBinding()]
param()

if ((Get-Location).Provider.Name -ne 'CMSite') {
    throw 'Run this report from a Configuration Manager site drive (for example, PS XYZ:\>).'
}

Get-CMApplication -Fast -ErrorAction Stop |
    Where-Object { $_.IsExpired -eq $true } |
    Sort-Object LocalizedDisplayName, CI_ID |
    Select-Object @{Name = 'ApplicationName'; Expression = { $_.LocalizedDisplayName }},
        CI_ID, SoftwareVersion, NumberOfDeployments, NumberOfDependentTS, NumberOfDependentDTs
