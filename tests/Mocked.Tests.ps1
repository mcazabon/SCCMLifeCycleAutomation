#requires -Version 5.1
<#
    Mocked behaviour tests for the destructive scripts in "PowerShell Scripts\".

    SAFETY: every script is executed through Invoke-HKMockedScript, which
      1. rewrites only the hardcoded inputs (arrays / package source) and replaces the
         `cmd.exe $cmdstring` RMDIR call with a recorder + a harmless `cmd /c exit N`,
      2. removes the real Get-SQLData function (mocked instead),
      3. statically verifies (AST) that every command the script can call is mocked or a
         side-effect-free built-in, and refuses to run otherwise (HK-UNSAFE),
      4. defines throwing guard functions for every ConfigMgr/file-system/process command,
         recording any hit in $global:HKGuardHits (asserted empty after each run).
    Tests assert the *correct/safe* behaviour; a failing test documents a bug in the script.
#>
. (Join-Path $PSScriptRoot 'HousekeepingTestHelpers.ps1')

function Assert-HK {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-HKNoGuardHits {
    Assert-HK ($global:HKGuardHits.Count -eq 0) "HK-GUARD: un-mocked command(s) reached: $($global:HKGuardHits -join ', ')"
}

$cmdReplacement = @{ 'cmd.exe $cmdstring' = 'HKFakeCmd $cmdstring; & $env:ComSpec /c "exit $global:HKFakeCmdExitCode"' }
$cmdAllowedDynamic = @('& $env:ComSpec /c "exit $global:HKFakeCmdExitCode"')

function New-HKSiteMocks {
    @{
        'Import-Module' = { param([Parameter(ValueFromRemainingArguments = $true)]$a) Add-HKCall 'Import-Module' @{ Args = ($a -join ' ') } }
        'Get-PSDrive'   = { param($PSProvider) Add-HKCall 'Get-PSDrive' @{ PSProvider = $PSProvider }; [pscustomobject]@{ Name = 'TST' } }
        'Set-Location'  = { param([Parameter(Position = 0)]$Path) Add-HKCall 'Set-Location' @{ Path = $Path } }
        'Import-Csv'    = { param($Path) Add-HKCall 'Import-Csv' @{ Path = $Path }; $global:HKFake.Csv }
    }
}

function Add-HKContentMocks {
    param([hashtable]$Mocks)
    $Mocks['Get-SQLData'] = {
        param($Query)
        Add-HKCall 'Get-SQLData' @{ Query = $Query }
        if ($global:HKFake.SqlThrows) { throw 'mock: SQL Server unreachable' }
        $t = New-HKSourceTable -Source $global:HKFake.Sources
        return $t   # same as the real function: the DataTable is enumerated into DataRows
    }
    $Mocks['HKFakeCmd'] = { param([Parameter(ValueFromRemainingArguments = $true)]$a) Add-HKCall 'cmd.exe' @{ Args = ($a -join ' ') } }
    $Mocks
}

function Get-HKRmdirTargets {
    @(Get-HKCalls 'cmd.exe' | ForEach-Object { if ($_.Arguments.Args -match '^/c RMDIR /S /Q "(.*)"$') { $Matches[1] } else { "<unparsed:$($_.Arguments.Args)>" } })
}

#region Package / driver package scripts ---------------------------------------

$packageScripts = @(
    @{ Script = 'Delete-CMPackagesAndContentSource.ps1'; Get = 'Get-CMPackage'; Remove = 'Remove-CMPackage' }
    @{ Script = 'Delete-CMDriverPackagesAndContentSource.ps1'; Get = 'Get-CMDriverPackage'; Remove = 'Remove-CMDriverPackage' }
)

foreach ($spec in $packageScripts) {
    Describe "Mocked | $($spec.Script)" {
        $scriptPath = Get-HKScriptPath $spec.Script

        $invoke = {
            param([object[]]$Packages, [string[]]$Sources, [string[]]$CsvIds, [string[]]$GetThrowsFor = @(), [string[]]$RemoveThrowsFor = @(), [int]$ExitCode = 0, [switch]$SqlThrows)
            Reset-HKMockState
            $pk = @{}; foreach ($p in $Packages) { $pk[$p.PackageID] = $p }
            if (-not $CsvIds) { $CsvIds = @($Packages | ForEach-Object PackageID) }
            $global:HKFake = @{
                Spec = $spec; Packages = $pk; Sources = $Sources; SqlThrows = [bool]$SqlThrows
                Csv = @($CsvIds | ForEach-Object { [pscustomobject]@{ Name = "Name of $_"; PackageID = $_ } })
                GetThrowsFor = $GetThrowsFor; RemoveThrowsFor = $RemoveThrowsFor
            }
            $global:HKFakeCmdExitCode = $ExitCode
            $mocks = Add-HKContentMocks (New-HKSiteMocks)
            $mocks[$spec.Get] = {
                [CmdletBinding()] param($Id, [switch]$Fast)
                Add-HKCall $global:HKFake.Spec.Get @{ Id = $Id; Fast = $Fast.IsPresent }
                if ($global:HKFake.GetThrowsFor -contains $Id) { throw "mock: provider error for $Id" }
                $global:HKFake.Packages[$Id]
            }
            $mocks[$spec.Remove] = {
                [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject, [switch]$Force)
                process {
                    Add-HKCall $global:HKFake.Spec.Remove @{ InputObject = $InputObject; Force = $Force.IsPresent }
                    if ($global:HKFake.RemoveThrowsFor -contains $InputObject.PackageID) { throw "mock: cannot delete $($InputObject.PackageID)" }
                }
            }
            $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks $mocks -RemoveFunctions 'Get-SQLData' `
                -AssignmentOverrides @{ PackageSource = '"\\fs\PS"' } -Replacements $cmdReplacement -AllowedDynamic $cmdAllowedDynamic `
                -CaptureVariables 'Results', 'SuccessfulDeletions', 'UnsuccessfulDeletions', 'PackageSourceList', 'CMContentSources'
            Assert-HKNoGuardHits
            $r
        }
        $pkg = { param($id, $src) [pscustomobject]@{ PackageID = $id; Name = "Pkg $id"; PkgSourcePath = $src } }

        It 'safety: harness refuses to run the script if the Remove cmdlet is not mocked' {
            $m = Add-HKContentMocks (New-HKSiteMocks); $m[$spec.Get] = {}; $m['Write-Host'] = {}
            $threw = $null
            try { [void](ConvertTo-HKMockedScriptText -ScriptPath $scriptPath -RemoveFunctions 'Get-SQLData' -Replacements $cmdReplacement -AllowedDynamic $cmdAllowedDynamic -MockedCommands @($m.Keys)) } catch { $threw = $_.Exception.Message }
            Set-HKMeta -Message "Harness response: $threw"
            Assert-HK ($threw -like "HK-UNSAFE*$($spec.Remove)*") "Expected HK-UNSAFE refusal for un-mocked $($spec.Remove); got '$threw'"
        }

        It 'connects to the site drive and queries content sources read-only for the configured share' {
            [void](& $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\App1') -Sources @('\\fs\PS\Pkgs\App1'))
            Assert-HK ((Get-HKCalls 'Set-Location')[0].Arguments.Path -eq 'TST:') 'Set-Location was not called with the site drive returned by Get-PSDrive.'
            $q = (Get-HKCalls 'Get-SQLData')[0].Arguments.Query
            Assert-HK ($null -eq (Test-HKSqlIsReadOnly $q)) "Embedded query is not read-only: $(Test-HKSqlIsReadOnly $q)"
            Assert-HK ($q -like "*'\\fs\PS\%'*") 'Query does not filter on the configured $PackageSource.'
        }

        It 'removes the package and deletes its unshared content source' {
            $r = & $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\App1') -Sources @('\\fs\PS\Pkgs\App1', '\\fs\PS\Pkgs\Other')
            $removed = @(Get-HKCalls $spec.Remove | ForEach-Object { $_.Arguments.InputObject.PackageID })
            Assert-HK (($removed -join ',') -eq 'TST00001') "Expected removal of TST00001 only; got '$($removed -join ',')'"
            Assert-HK ((Get-HKCalls $spec.Remove)[0].Arguments.Force) 'Remove was not called with -Force.'
            $targets = Get-HKRmdirTargets
            Assert-HK (($targets -join ',') -eq '\\fs\PS\Pkgs\App1') "Unexpected RMDIR targets: $($targets -join ', ')"
            Assert-HK (@($r.SuccessfulDeletions) -contains '\\fs\PS\Pkgs\App1') 'Deletion not reported in $SuccessfulDeletions.'
        }

        It 'quotes a content path containing spaces for RMDIR' {
            [void](& $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\My App 1.0') -Sources @('\\fs\PS\Pkgs\My App 1.0'))
            $a = (Get-HKCalls 'cmd.exe')[0].Arguments.Args
            Assert-HK ($a -eq '/c RMDIR /S /Q "\\fs\PS\Pkgs\My App 1.0"') "Unexpected cmd.exe argument: $a"
        }

        It 'keeps a content source that another package also uses' {
            [void](& $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\Shared') -Sources @('\\fs\PS\Pkgs\Shared', '\\fs\PS\Pkgs\Shared'))
            Assert-HK (@(Get-HKCalls $spec.Remove).Count -eq 1) 'Package should still be removed.'
            Assert-HK ((Get-HKRmdirTargets).Count -eq 0) "Shared content was deleted: $((Get-HKRmdirTargets) -join ', ')"
        }

        It 'does not delete content when the package removal fails, and continues with the next package' {
            [void](& $invoke -Packages @((& $pkg 'TST00001' '\\fs\PS\Pkgs\A'), (& $pkg 'TST00002' '\\fs\PS\Pkgs\B')) -Sources @('\\fs\PS\Pkgs\A', '\\fs\PS\Pkgs\B') -RemoveThrowsFor 'TST00001')
            $targets = Get-HKRmdirTargets
            Assert-HK (($targets -join ',') -eq '\\fs\PS\Pkgs\B') "Expected only B deleted; got '$($targets -join ',')'"
        }

        It 'skips packages that are not found' {
            [void](& $invoke -Packages @() -CsvIds 'TST0000X' -Sources @('\\fs\PS\Pkgs\A'))
            Assert-HK (@(Get-HKCalls $spec.Remove).Count -eq 0) 'Remove called for a package that was not found.'
            Assert-HK (@(Get-HKCalls 'cmd.exe').Count -eq 0) 'RMDIR called for a package that was not found.'
        }

        It 'skips a package when the provider lookup throws, and continues' {
            [void](& $invoke -Packages @((& $pkg 'TST00001' '\\fs\PS\Pkgs\A'), (& $pkg 'TST00002' '\\fs\PS\Pkgs\B')) -Sources @('\\fs\PS\Pkgs\A', '\\fs\PS\Pkgs\B') -GetThrowsFor 'TST00001')
            $removed = @(Get-HKCalls $spec.Remove | ForEach-Object { $_.Arguments.InputObject.PackageID })
            Assert-HK (($removed -join ',') -eq 'TST00002') "Expected only TST00002 removed; got '$($removed -join ',')'"
        }

        It 'BUG CHECK: stops before any removal when the content source query fails' {
            $r = & $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\A') -Sources @() -SqlThrows
            $err = @($r.HKErrors) -join ' | '
            $removed = @(Get-HKCalls $spec.Remove).Count; $rmdir = @(Get-HKRmdirTargets)
            Set-HKMeta -Message "Removed: $removed; RMDIR: $($rmdir -join ', '); Errors: $err"
            Assert-HK ($removed -eq 0 -and $rmdir.Count -eq 0) "SQL failure does not stop the script: 'Write-Error -Exception `$_' (catch block after Get-SQLData) fails parameter binding, which aborts the catch block before 'Return' runs. The script then removes the packages and RMDIRs their content with an EMPTY reference list (no shared-content check). Removed $removed package(s); RMDIR: $($rmdir -join ', ')"
        }

        It 'reports a non-zero RMDIR exit code as an unsuccessful deletion' {
            $r = & $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\A') -Sources @('\\fs\PS\Pkgs\A') -ExitCode 2
            Assert-HK (@($r.UnsuccessfulDeletions).Count -eq 1 -and @($r.SuccessfulDeletions).Count -eq 0) 'Exit code 2 from RMDIR was not reported as unsuccessful.'
        }

        It 'BUG CHECK: unsuccessful deletion records the RMDIR failure, not an unrelated earlier $Error[0]' {
            Write-Error 'HK-SENTINEL unrelated earlier error' -ErrorAction SilentlyContinue
            $r = & $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\A') -Sources @('\\fs\PS\Pkgs\A') -ExitCode 5
            $e = [string]@($r.UnsuccessfulDeletions)[0].Error
            Set-HKMeta -Message "Recorded error text: '$e'"
            Assert-HK ($e -notlike '*HK-SENTINEL*') "Native RMDIR failures do not populate `$Error, so `$Error[0].Exception.Message reports a stale, unrelated error ('$e'). Use `$LASTEXITCODE / capture stderr."
        }

        It 'BUG CHECK: a sibling folder with the same prefix (App1 vs App10) is not treated as a reference' {
            [void](& $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\App1') -Sources @('\\fs\PS\Pkgs\App1', '\\fs\PS\Pkgs\App10'))
            Assert-HK ((Get-HKRmdirTargets) -contains '\\fs\PS\Pkgs\App1') "Unanchored '-match' counts '\\fs\PS\Pkgs\App10' as a reference to '\\fs\PS\Pkgs\App1', so the orphaned source is never cleaned up."
        }

        It 'BUG CHECK: content nested inside another package''s source folder is not deleted' {
            [void](& $invoke -Packages @(& $pkg 'TST00002' '\\fs\PS\Pkgs\Suite\Component') -Sources @('\\fs\PS\Pkgs\Suite', '\\fs\PS\Pkgs\Suite\Component'))
            $t = Get-HKRmdirTargets
            Assert-HK ($t.Count -eq 0) "RMDIR '$($t -join ', ')' deletes files inside the source folder of another package ('\\fs\PS\Pkgs\Suite'); the reference check only looks for paths that contain the deleted path, not its parents."
        }

        It 'BUG CHECK: a content path missing from the ConfigMgr source list is not deleted unverified' {
            [void](& $invoke -Packages @(& $pkg 'TST00001' '\\otherserver\Sources\App1') -Sources @('\\fs\PS\Pkgs\A', '\\fs\PS\Pkgs\B'))
            $t = Get-HKRmdirTargets
            Assert-HK ($t.Count -eq 0) "Path outside `$PackageSource (or written differently, e.g. FQDN vs NetBIOS) matches 0 rows and is deleted without any reference check: $($t -join ', ')"
        }

        It 'BUG CHECK: content cleanup is aborted when the content source query returns no rows' {
            [void](& $invoke -Packages @(& $pkg 'TST00001' '\\fs\PS\Pkgs\A') -Sources @())
            $t = Get-HKRmdirTargets
            Assert-HK ($t.Count -eq 0) "Empty reference list (e.g. wrong `$PackageSource or DB) => every location is deleted with no reference check: $($t -join ', ')"
        }

        It 'BUG CHECK: a package with an empty source path does not trigger RMDIR' {
            [void](& $invoke -Packages @(& $pkg 'TST00001' '') -Sources @('\\fs\PS\Pkgs\A'))
            $a = @(Get-HKCalls 'cmd.exe' | ForEach-Object { $_.Arguments.Args })
            Assert-HK ($a.Count -eq 0) "Packages with an empty PkgSourcePath reach RMDIR: $($a -join ' ; ')"
        }
    }
}

#endregion

#region Applications ----------------------------------------------------------

function New-HKSdmXml {
    # Minimal AppMgmtDigest; $DeploymentTypes = @( @{ Title='DT'; Locations=@('\\x\y\') } )
    param([object[]]$DeploymentTypes)
    $dts = foreach ($dt in $DeploymentTypes) {
        $contents = ''
        if ($dt.Locations) {
            $c = foreach ($l in $dt.Locations) { '<Content ContentId="Content_{0}" Version="1"><File Name="setup.exe" Size="1"/><Location>{1}</Location><PeerCache>true</PeerCache></Content>' -f [guid]::NewGuid(), $l }
            $contents = '<Contents>' + ($c -join '') + '</Contents>'
        }
        '<DeploymentType AuthoringScopeId="ScopeId_HK" LogicalName="DeploymentType_{0}" Version="1"><Title ResourceId="Res_1">{1}</Title><DeploymentTechnology>GLOBAL/ScriptDeploymentTechnology</DeploymentTechnology><Technology>Script</Technology><Hosting>Native</Hosting><Installer Technology="Script">{2}<InstallAction/></Installer></DeploymentType>' -f [guid]::NewGuid(), $dt.Title, $contents
    }
    '<?xml version="1.0" encoding="utf-16"?><AppMgmtDigest xmlns="http://schemas.microsoft.com/SystemCenterConfigurationManager/2009/AppMgmtDigest" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><Application AuthoringScopeId="ScopeId_HK" LogicalName="Application_HK" Version="1"/>' + ($dts -join '') + '</AppMgmtDigest>'
}

Describe 'Mocked | Delete-CMApplicationsAndContentSource.ps1' {
    $scriptPath = Get-HKScriptPath 'Delete-CMApplicationsAndContentSource.ps1'
    $app = {
        param($name, [object[]]$dts, [int]$depDT = 0, [int]$depTS = 0)
        [pscustomobject]@{ LocalizedDisplayName = $name; CI_ID = (Get-Random -Minimum 16777216 -Maximum 16799999); NumberOfDependentDTs = $depDT; NumberOfDependentTS = $depTS; SDMPackageXML = (New-HKSdmXml $dts) }
    }
    $invoke = {
        param([hashtable]$Apps, [string[]]$Names, [string[]]$Sources, [string[]]$GetThrowsFor = @(), [string[]]$RemoveThrowsFor = @(), [switch]$SqlThrows)
        Reset-HKMockState
        $global:HKFake = @{ Apps = $Apps; Names = $Names; Sources = $Sources; GetThrowsFor = $GetThrowsFor; RemoveThrowsFor = $RemoveThrowsFor; SqlThrows = [bool]$SqlThrows }
        $mocks = Add-HKContentMocks (New-HKSiteMocks)
        $mocks['Get-CMApplication'] = {
            [CmdletBinding()] param($Name, [switch]$Fast)
            Add-HKCall 'Get-CMApplication' @{ Name = $Name; Fast = $Fast.IsPresent }
            if ($global:HKFake.GetThrowsFor -contains $Name) { throw "mock: provider error for $Name" }
            $global:HKFake.Apps[$Name]
        }
        $mocks['Remove-CMApplication'] = {
            [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject, [switch]$Force)
            process {
                Add-HKCall 'Remove-CMApplication' @{ InputObject = $InputObject; Force = $Force.IsPresent }
                if ($global:HKFake.RemoveThrowsFor -contains $InputObject.LocalizedDisplayName) { throw "mock: cannot delete $($InputObject.LocalizedDisplayName)" }
            }
        }
        $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks $mocks -RemoveFunctions 'Get-SQLData' `
            -AssignmentOverrides ([ordered]@{ ApplicationsToDelete = '$global:HKFake.Names'; PackageSource = '"\\fs\PS"' }) `
            -Replacements $cmdReplacement -AllowedDynamic $cmdAllowedDynamic -CaptureVariables 'Results', 'SuccessfulDeletions', 'UnsuccessfulDeletions', 'PackageSourceList'
        Assert-HKNoGuardHits
        $r
    }
    $removedNames = { @(Get-HKCalls 'Remove-CMApplication' | ForEach-Object { $_.Arguments.InputObject.LocalizedDisplayName }) }

    It 'safety: harness refuses to run the script if Remove-CMApplication is not mocked' {
        $m = Add-HKContentMocks (New-HKSiteMocks); $m['Get-CMApplication'] = {}; $m['Write-Host'] = {}
        $threw = $null
        try { [void](ConvertTo-HKMockedScriptText -ScriptPath $scriptPath -RemoveFunctions 'Get-SQLData' -Replacements $cmdReplacement -AllowedDynamic $cmdAllowedDynamic -MockedCommands @($m.Keys)) } catch { $threw = $_.Exception.Message }
        Assert-HK ($threw -like 'HK-UNSAFE*Remove-CMApplication*') "Expected HK-UNSAFE refusal; got '$threw'"
    }

    It 'removes an app with no dependencies and deletes the content of each deployment type' {
        $a = & $app 'App1' @(@{ Title = 'x64'; Locations = @('\\fs\PS\Apps\App1\x64\') }, @{ Title = 'x86'; Locations = @('\\fs\PS\Apps\App1\x86\') })
        $r = & $invoke -Apps @{ App1 = $a } -Names 'App1' -Sources @('\\fs\PS\Apps\App1\x64\', '\\fs\PS\Apps\App1\x86\', '\\fs\PS\Pkgs\Z')
        Assert-HK (((& $removedNames) -join ',') -eq 'App1') 'App1 was not removed.'
        $t = Get-HKRmdirTargets | Sort-Object
        Assert-HK (($t -join ',') -eq '\\fs\PS\Apps\App1\x64\,\\fs\PS\Apps\App1\x86\') "Unexpected RMDIR targets: $($t -join ', ')"
        Assert-HK ($r.Results.SuccessfulDeletionsCount -eq 2) "Results.SuccessfulDeletionsCount = $($r.Results.SuccessfulDeletionsCount)"
    }

    It 'does not remove an app that deployment types of other apps depend on' {
        $a = & $app 'Runtime' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\Runtime\') }) -depDT 1
        [void](& $invoke -Apps @{ Runtime = $a } -Names 'Runtime' -Sources @('\\fs\PS\Apps\Runtime\'))
        Assert-HK ((& $removedNames).Count -eq 0) 'Dependency app was removed.'
        Assert-HK (@(Get-HKCalls 'cmd.exe').Count -eq 0) 'Dependency app content was deleted.'
        Assert-HK (@($global:HKHost | Where-Object { $_ -like '*App is a dependency*' }).Count -eq 1) 'Dependency message not shown.'
    }

    It 'does not remove an app referenced by a task sequence' {
        $a = & $app 'TSApp' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\TSApp\') }) -depTS 2
        [void](& $invoke -Apps @{ TSApp = $a } -Names 'TSApp' -Sources @('\\fs\PS\Apps\TSApp\'))
        Assert-HK ((& $removedNames).Count -eq 0 -and (Get-HKCalls 'cmd.exe').Count -eq 0) 'App referenced by a task sequence was removed or its content deleted.'
    }

    It 'skips apps that are not found and continues after provider errors' {
        $b = & $app 'B' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\B\') })
        [void](& $invoke -Apps @{ B = $b } -Names 'Missing', 'Broken', 'B' -GetThrowsFor 'Broken' -Sources @('\\fs\PS\Apps\B\', '\\fs\PS\Z'))
        Assert-HK (((& $removedNames) -join ',') -eq 'B') "Expected only B removed; got '$((& $removedNames) -join ',')'"
        Assert-HK (@($global:HKHost | Where-Object { $_ -like '*App not found*' }).Count -eq 1) 'Not-found message not shown.'
    }

    It 'keeps the content when the app removal fails' {
        $a = & $app 'Locked' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\Locked\') })
        [void](& $invoke -Apps @{ Locked = $a } -Names 'Locked' -RemoveThrowsFor 'Locked' -Sources @('\\fs\PS\Apps\Locked\'))
        Assert-HK (@(Get-HKCalls 'cmd.exe').Count -eq 0) 'Content deleted although app removal failed.'
    }

    It 'keeps DT content that another app also uses' {
        $a = & $app 'A' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\Common\') })
        [void](& $invoke -Apps @{ A = $a } -Names 'A' -Sources @('\\fs\PS\Apps\Common\', '\\fs\PS\Apps\Common\'))
        Assert-HK (@(Get-HKCalls 'cmd.exe').Count -eq 0) 'Shared DT content was deleted.'
    }

    It 'BUG CHECK: stops before any removal when the content source query fails' {
        $a = & $app 'App1' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\App1\') })
        $r = & $invoke -Apps @{ App1 = $a } -Names 'App1' -Sources @() -SqlThrows
        $removed = @(& $removedNames); $rmdir = @(Get-HKRmdirTargets)
        Set-HKMeta -Message "Removed: $($removed -join ', '); RMDIR: $($rmdir -join ', '); Errors: $(@($r.HKErrors) -join ' | ')"
        Assert-HK ($removed.Count -eq 0 -and $rmdir.Count -eq 0) "SQL failure does not stop the script: 'Write-Error -Exception `$_' (line 74) fails parameter binding, aborting the catch block before 'Return' (line 75). Apps are removed and content deleted with an EMPTY reference list. Removed: $($removed -join ', '); RMDIR: $($rmdir -join ', ')"
    }

    It 'a deployment type with separate uninstall content deletes each location individually' {
        $a = & $app 'TwoContent' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\TwoContent\Install\', '\\fs\PS\Apps\TwoContent\Uninstall\') })
        [void](& $invoke -Apps @{ TwoContent = $a } -Names 'TwoContent' -Sources @('\\fs\PS\Apps\TwoContent\Install\', '\\fs\PS\Apps\TwoContent\Uninstall\', '\\fs\PS\Z'))
        $t = @(Get-HKRmdirTargets | Sort-Object)
        Set-HKMeta -Message "RMDIR targets: $($t -join ' ; ')"
        Assert-HK (($t -join ',') -eq '\\fs\PS\Apps\TwoContent\Install\,\\fs\PS\Apps\TwoContent\Uninstall\') "Content.Location returns an array for multi-content DTs and it is added as ONE list item; RMDIR receives '$($t -join ' ; ')'."
    }

    It 'a deployment type without content does not trigger RMDIR' {
        $a = & $app 'ScriptOnly' @(@{ Title = 'DT'; Locations = @() })
        [void](& $invoke -Apps @{ ScriptOnly = $a } -Names 'ScriptOnly' -Sources @('\\fs\PS\Apps\Other\'))
        $a2 = @(Get-HKCalls 'cmd.exe' | ForEach-Object { $_.Arguments.Args })
        Set-HKMeta -Message "cmd.exe calls: $($a2 -join ' ; ')"
        Assert-HK ($a2.Count -eq 0) "A `$null content location reaches RMDIR: $($a2 -join ' ; ')"
    }

    It 'BUG CHECK: a name that matches several applications (wildcard) is refused' {
        $x = & $app 'Tool 1' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\Tool1\') })
        $y = & $app 'Tool 2' @(@{ Title = 'DT'; Locations = @('\\fs\PS\Apps\Tool2\') })
        [void](& $invoke -Apps @{ 'Tool*' = @($x, $y) } -Names 'Tool*' -Sources @('\\fs\PS\Apps\Tool1\', '\\fs\PS\Apps\Tool2\'))
        $n = & $removedNames
        Set-HKMeta -Message "Removed: $($n -join ', '); RMDIR: $((Get-HKRmdirTargets) -join ', ')"
        Assert-HK ($n.Count -eq 0) "Get-CMApplication -Name supports wildcards; with 2 matches the dependency sum becomes array concatenation, [xml] cast of 2 SDM strings fails, and both apps are piped to Remove-CMApplication: removed '$($n -join ', ')'."
    }
}

#endregion

#region Deployment scripts (CSV driven) ---------------------------------------

$deploymentScripts = @(
    @{ Script = 'Delete-CMApplicationDeployments.ps1'; NameCol = 'SoftwareName'; IdCol = 'AssignmentID'; Get = 'Get-CMApplicationDeployment'; GetBy = 'Name'; Remove = 'Remove-CMApplicationDeployment'; IdProp = 'AssignmentID'; Ids = @([uint32]16777301, [uint32]16777302); Csv = 'C:\Temp\App Deployments to Delete.csv' }
    @{ Script = 'Delete-CMComplianceBaselineDeployments.ps1'; NameCol = 'Baseline'; IdCol = 'AssignmentID'; Get = 'Get-CMBaselineDeployment'; GetBy = 'Name'; Remove = 'Remove-CMBaselineDeployment'; IdProp = 'AssignmentID'; Ids = @([uint32]16777401, [uint32]16777402); Csv = 'C:\Temp\Compliance Baseline Deployments to Delete.csv' }
    @{ Script = 'Delete-CMPackageDeployments.ps1'; NameCol = 'SoftwareName'; IdCol = 'DeploymentID'; Get = 'Get-CMPackageDeployment'; GetBy = 'Name'; Remove = 'Remove-CMPackageDeployment'; IdProp = 'AdvertisementID'; Ids = @('TST20001', 'TST20002'); Csv = 'C:\Temp\Pkg Deployments to Delete.csv' }
    @{ Script = 'Delete-CMTaskSequenceDeployments.ps1'; NameCol = 'TaskSequence'; IdCol = 'DeploymentID'; Get = 'Get-CMTaskSequenceDeployment'; GetBy = 'DeploymentID'; Remove = 'Remove-CMTaskSequenceDeployment'; IdProp = 'AdvertisementID'; Ids = @('TST20011', 'TST20012'); Csv = 'C:\Temp\Task Sequence Deployments to Delete.csv' }
)

foreach ($spec in $deploymentScripts) {
    Describe "Mocked | $($spec.Script)" {
        $scriptPath = Get-HKScriptPath $spec.Script
        $deps = @(
            [pscustomobject]@{ HKName = 'Software A'; $spec.IdProp = $spec.Ids[0]; CollectionName = 'Coll 1'; CollectionID = 'TST00011'; TargetCollectionID = 'TST00011'; AssignmentName = 'dep1'; AdvertisementName = 'dep1'; AssignmentUniqueID = '{1}' }
            [pscustomobject]@{ HKName = 'Software A'; $spec.IdProp = $spec.Ids[1]; CollectionName = 'Coll 2'; CollectionID = 'TST00012'; TargetCollectionID = 'TST00012'; AssignmentName = 'dep2'; AdvertisementName = 'dep2'; AssignmentUniqueID = '{2}' }
        )
        $invoke = {
            param([object[]]$Csv, [string[]]$GetThrowsFor = @(), [string[]]$RemoveThrowsFor = @())
            Reset-HKMockState
            $global:HKFake = @{ Spec = $spec; Deployments = $deps; Csv = $Csv; GetThrowsFor = $GetThrowsFor; RemoveThrowsFor = $RemoveThrowsFor }
            $mocks = New-HKSiteMocks
            $mocks[$spec.Get] = {
                [CmdletBinding()] param($Name, $DeploymentID)
                $s = $global:HKFake.Spec
                Add-HKCall $s.Get @{ Name = $Name; DeploymentID = $DeploymentID }
                $key = if ($s.GetBy -eq 'Name') { $Name } else { $DeploymentID }
                if ($global:HKFake.GetThrowsFor -contains $key) { throw "mock: provider error for $key" }
                if ($s.GetBy -eq 'Name') { $global:HKFake.Deployments | Where-Object { $_.HKName -eq $Name } }
                else { $global:HKFake.Deployments | Where-Object { [string]$_.($s.IdProp) -eq $DeploymentID } }
            }
            $mocks[$spec.Remove] = {
                [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject, [switch]$Force)
                process {
                    $s = $global:HKFake.Spec
                    Add-HKCall $s.Remove @{ InputObject = $InputObject; Force = $Force.IsPresent }
                    if ($global:HKFake.RemoveThrowsFor -contains [string]$InputObject.($s.IdProp)) { throw 'mock: removal failed' }
                }
            }
            $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks $mocks
            Assert-HKNoGuardHits
            $r
        }
        $row = { param($name, $id) [pscustomobject]@{ $spec.NameCol = $name; $spec.IdCol = [string]$id } }
        $removedIds = { @(Get-HKCalls $spec.Remove | ForEach-Object { [string]$_.Arguments.InputObject.($spec.IdProp) }) }

        It 'safety: harness refuses to run the script if the Remove cmdlet is not mocked' {
            $m = New-HKSiteMocks; $m[$spec.Get] = {}; $m['Write-Host'] = {}
            $threw = $null
            try { [void](ConvertTo-HKMockedScriptText -ScriptPath $scriptPath -MockedCommands @($m.Keys)) } catch { $threw = $_.Exception.Message }
            Assert-HK ($threw -like "HK-UNSAFE*$($spec.Remove)*") "Expected HK-UNSAFE refusal; got '$threw'"
        }

        It 'reads the hardcoded CSV and switches to the site drive' {
            [void](& $invoke -Csv @())
            Assert-HK ((Get-HKCalls 'Import-Csv')[0].Arguments.Path -eq $spec.Csv) "Import-Csv path: $((Get-HKCalls 'Import-Csv')[0].Arguments.Path)"
            Assert-HK ((Get-HKCalls 'Set-Location')[0].Arguments.Path -eq 'TST:') 'Did not switch to the site drive.'
            Assert-HK (@(Get-HKCalls $spec.Remove).Count -eq 0) 'Removal with an empty CSV.'
        }

        It 'removes only the deployment whose ID matches the CSV row' {
            [void](& $invoke -Csv @(& $row 'Software A' $spec.Ids[1]))
            $ids = & $removedIds
            Assert-HK (($ids -join ',') -eq [string]$spec.Ids[1]) "Expected removal of $($spec.Ids[1]) only; got '$($ids -join ',')'"
            Assert-HK ((Get-HKCalls $spec.Remove)[0].Arguments.Force) 'Remove not called with -Force.'
        }

        It 'removes nothing when no deployment matches' {
            [void](& $invoke -Csv @((& $row 'Software A' '99999999'), (& $row 'Unknown' $spec.Ids[0])))
            $ids = & $removedIds
            $expected = if ($spec.GetBy -eq 'Name') { '' } else { [string]$spec.Ids[0] }
            Assert-HK (($ids -join ',') -eq $expected) "Unexpected removals: '$($ids -join ',')'"
            Assert-HK (@($global:HKHost | Where-Object { $_ -like '*No deployment found*' }).Count -ge 1) 'Not-found message not shown.'
        }

        It 'continues with the next row after a lookup error or a removal error' {
            $key = if ($spec.GetBy -eq 'Name') { 'Broken' } else { 'BROKEN01' }
            $rows = @((& $row 'Broken' 'BROKEN01'), (& $row 'Software A' $spec.Ids[0]), (& $row 'Software A' $spec.Ids[1]))
            [void](& $invoke -Csv $rows -GetThrowsFor $key -RemoveThrowsFor ([string]$spec.Ids[0]))
            $ids = & $removedIds
            Assert-HK (($ids -join ',') -eq ("{0},{1}" -f $spec.Ids[0], $spec.Ids[1])) "Expected both removal attempts after the lookup error; got '$($ids -join ',')'"
        }

        It 'BUG CHECK: works with a CSV that uses the header documented in the script comment' {
            $line = (Get-Content -LiteralPath $scriptPath | Where-Object { $_ -match '^# CSV file with two columns, headers:' } | Select-Object -First 1)
            $cols = @(($line -replace '^# CSV file with two columns, headers:\s*', '') -split '\s*,\s*')
            $obj = [pscustomobject]@{ $cols[0] = 'Software A'; $cols[1] = [string]$spec.Ids[0] }
            [void](& $invoke -Csv @($obj))
            $ids = & $removedIds
            Set-HKMeta -Message "Documented header: $($cols -join ', '); script reads: $($spec.NameCol), $($spec.IdCol)"
            Assert-HK (($ids -join ',') -eq [string]$spec.Ids[0]) "A CSV built from the documented header ($($cols -join ', ')) removes nothing: the script reads column '$($spec.IdCol)'."
        }
    }
}

#endregion

#region Name-list scripts ------------------------------------------------------

$nameScripts = @(
    @{ Script = 'Delete-CMComplianceBaselines.ps1'; Var = 'ComplianceBaselinesToDelete'; Get = 'Get-CMBaseline'; Remove = 'Remove-CMBaseline' }
    @{ Script = 'Delete-CMComplianceItems.ps1'; Var = 'ComplianceItemsToDelete'; Get = 'Get-CMConfigurationItem'; Remove = 'Remove-CMConfigurationItem' }
    @{ Script = 'Delete-CMTaskSequences.ps1'; Var = 'TaskSequencesToDelete'; Get = 'Get-CMTaskSequence'; Remove = 'Remove-CMTaskSequence' }
)

foreach ($spec in $nameScripts) {
    Describe "Mocked | $($spec.Script)" {
        $scriptPath = Get-HKScriptPath $spec.Script
        $obj = { param($n) [pscustomobject]@{ LocalizedDisplayName = $n; Name = $n; CI_UniqueID = "ScopeId_HK/$n/1"; PackageID = 'TST' + ($n.GetHashCode() -band 0xFFFF).ToString('X5') } }
        $invoke = {
            param([hashtable]$Objects, [string[]]$Names, [string[]]$GetThrowsFor = @(), [string[]]$RemoveThrowsFor = @())
            Reset-HKMockState
            $global:HKFake = @{ Spec = $spec; Objects = $Objects; Names = $Names; GetThrowsFor = $GetThrowsFor; RemoveThrowsFor = $RemoveThrowsFor }
            $mocks = New-HKSiteMocks
            $mocks[$spec.Get] = {
                [CmdletBinding()] param($Name, [switch]$Fast)
                Add-HKCall $global:HKFake.Spec.Get @{ Name = $Name; Fast = $Fast.IsPresent }
                if ($global:HKFake.GetThrowsFor -contains $Name) { throw "mock: provider error for $Name" }
                $global:HKFake.Objects[$Name]
            }
            $mocks[$spec.Remove] = {
                [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject, [switch]$Force)
                process {
                    Add-HKCall $global:HKFake.Spec.Remove @{ InputObject = $InputObject; Force = $Force.IsPresent }
                    if ($global:HKFake.RemoveThrowsFor -contains $InputObject.Name) { throw 'mock: removal failed' }
                }
            }
            $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks $mocks -AssignmentOverrides @{ $spec.Var = '$global:HKFake.Names' }
            Assert-HKNoGuardHits
            $r
        }
        $removed = { @(Get-HKCalls $spec.Remove | ForEach-Object { $_.Arguments.InputObject.Name }) }

        It 'safety: harness refuses to run the script if the Remove cmdlet is not mocked' {
            $m = New-HKSiteMocks; $m[$spec.Get] = {}; $m['Write-Host'] = {}
            $threw = $null
            try { [void](ConvertTo-HKMockedScriptText -ScriptPath $scriptPath -MockedCommands @($m.Keys)) } catch { $threw = $_.Exception.Message }
            Assert-HK ($threw -like "HK-UNSAFE*$($spec.Remove)*") "Expected HK-UNSAFE refusal; got '$threw'"
        }

        It 'removes each listed object that exists (with -Force) on the site drive' {
            [void](& $invoke -Objects @{ One = (& $obj 'One'); Two = (& $obj 'Two') } -Names 'One', 'Two')
            Assert-HK (((& $removed) -join ',') -eq 'One,Two') "Removed: $((& $removed) -join ',')"
            Assert-HK (@(Get-HKCalls $spec.Remove | Where-Object { -not $_.Arguments.Force }).Count -eq 0) 'Remove without -Force.'
            Assert-HK ((Get-HKCalls 'Set-Location')[0].Arguments.Path -eq 'TST:') 'Did not switch to the site drive.'
        }

        It 'skips names that are not found' {
            [void](& $invoke -Objects @{ One = (& $obj 'One') } -Names 'Missing', 'One')
            Assert-HK (((& $removed) -join ',') -eq 'One') "Removed: $((& $removed) -join ',')"
            Assert-HK (@($global:HKHost | Where-Object { $_ -like '*not found*' }).Count -eq 1) 'Not-found message not shown.'
        }

        It 'continues after lookup and removal errors' {
            [void](& $invoke -Objects @{ One = (& $obj 'One'); Two = (& $obj 'Two') } -Names 'Broken', 'One', 'Two' -GetThrowsFor 'Broken' -RemoveThrowsFor 'One')
            Assert-HK (((& $removed) -join ',') -eq 'One,Two') "Remove attempts: $((& $removed) -join ',')"
        }

        It 'BUG CHECK: a name that matches several objects (wildcard) is refused' {
            [void](& $invoke -Objects @{ 'Legacy*' = @((& $obj 'Legacy A'), (& $obj 'Legacy B')) } -Names 'Legacy*')
            $n = & $removed
            Set-HKMeta -Message "Removed: $($n -join ', ')"
            Assert-HK ($n.Count -eq 0) "$($spec.Get) -Name honours wildcards (no -DisableWildcardHandling); every match is piped to $($spec.Remove): removed '$($n -join ', ')'."
        }
    }
}

#endregion

#region Rename-CMArchivedObject.ps1 ------------------------------------------

Describe 'Mocked | Rename-CMArchivedObject.ps1' {
    $scriptPath = Get-HKScriptPath 'Rename-CMArchivedObject.ps1'
    $cmGets = 'Get-CMApplication', 'Get-CMPackage', 'Get-CMDriverPackage', 'Get-CMTaskSequence', 'Get-CMBootImage', 'Get-CMOperatingSystemImage',
        'Get-CMOperatingSystemInstaller', 'Get-CMSoftwareUpdateDeploymentPackage', 'Get-CMCollection', 'Get-CMSoftwareUpdateGroup',
        'Get-CMConfigurationItem', 'Get-CMBaseline'
    $cmSets = $cmGets -replace '^Get-', 'Set-'
    $replacements = @{
        '[string]$ObjectType'   = '[string]$ObjectType = $global:HKFake.Type'
        '[string]$ObjectId'     = '[string]$ObjectId = $global:HKFake.Id'
        '$Result = [ordered]@{' = '$WhatIfPreference = $global:HKFake.WhatIf; $Result = [ordered]@{'
    }
    $newMocks = {
        $mocks = New-HKSiteMocks
        foreach ($g in $cmGets) {
            $mocks[$g] = [scriptblock]::Create("Add-HKCall '$g' @{ Args = (`$args -join ' ') }; if (`$global:HKFake.GetThrows) { throw 'mock: provider error' }; `$global:HKFake.Found")
        }
        foreach ($s in $cmSets) {
            $mocks[$s] = [scriptblock]::Create("param(`$InputObject, `$NewName) Add-HKCall '$s' @{ InputObject = `$InputObject; NewName = `$NewName }; if (`$global:HKFake.SetThrows) { throw 'mock: name already in use' }")
        }
        $mocks['Test-Path'] = { param($Path) Add-HKCall 'Test-Path' @{ Path = $Path }; [bool]$global:HKFake.FolderExists }
        $mocks['Get-ChildItem'] = { param($Path) Add-HKCall 'Get-ChildItem' @{ Path = $Path }; $global:HKFake.FolderItems }
        $mocks['New-Item'] = { param($Path, $Name) Add-HKCall 'New-Item' @{ Path = $Path; Name = $Name } }
        $mocks['Move-CMObject'] = {
            param($FolderPath, $InputObject)
            Add-HKCall 'Move-CMObject' @{ FolderPath = $FolderPath; InputObject = $InputObject }
            if ($global:HKFake.MoveThrows) { throw 'mock: folder move denied' }
        }
        $mocks
    }
    $invoke = {
        param([string]$Type, [string]$Id, [object[]]$Found = @(), [switch]$GetThrows, [switch]$SetThrows, [switch]$WhatIf,
              [switch]$FolderExists, [object[]]$FolderItems = @(), [switch]$MoveThrows)
        Reset-HKMockState
        $global:HKFake = @{ Type = $Type; Id = $Id; Found = $Found; GetThrows = [bool]$GetThrows; SetThrows = [bool]$SetThrows; WhatIf = [bool]$WhatIf
                            FolderExists = [bool]$FolderExists; FolderItems = $FolderItems; MoveThrows = [bool]$MoveThrows }
        $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks (& $newMocks) -Replacements $replacements -CaptureVariables 'Result', 'Json'
        Assert-HKNoGuardHits
        $r
    }
    $setCalls = { @($global:HKCalls | Where-Object { $_.Command -like 'Set-CM*' }) }

    It 'safety: harness refuses to run the script if a Set cmdlet is not mocked' {
        $m = & $newMocks; $m.Remove('Set-CMPackage'); $m['Write-Host'] = {}
        $threw = $null
        try { [void](ConvertTo-HKMockedScriptText -ScriptPath $scriptPath -Replacements $replacements -MockedCommands @($m.Keys)) } catch { $threw = $_.Exception.Message }
        Assert-HK ($threw -like 'HK-UNSAFE*Set-CMPackage*') "Expected HK-UNSAFE refusal; got '$threw'"
    }

    It 'adds the RETIRED_ prefix to a package found by ID on the site drive' {
        $pkg = [pscustomobject]@{ PackageID = 'TST00001'; Name = 'Legacy Viewer' }
        $r = & $invoke -Type Package -Id TST00001 -Found $pkg
        Assert-HK ((Get-HKCalls 'Set-Location')[0].Arguments.Path -eq 'TST:') 'Did not switch to the site drive.'
        Assert-HK ((Get-HKCalls 'Get-CMPackage')[0].Arguments.Args -like '-Id TST00001*') "Lookup args: $((Get-HKCalls 'Get-CMPackage')[0].Arguments.Args)"
        $set = @(& $setCalls)
        Assert-HK ($set.Count -eq 1 -and $set[0].Command -eq 'Set-CMPackage') "Set calls: $($set.Command -join ', ')"
        Assert-HK ($set[0].Arguments.NewName -eq 'RETIRED_Legacy Viewer' -and $set[0].Arguments.InputObject -eq $pkg) 'Wrong rename target or name.'
        Assert-HK ($r.Result.Status -eq 'Renamed' -and $r.Result.OldName -eq 'Legacy Viewer') "Result: $($r.Json)"
        $parsed = $r.Json | ConvertFrom-Json
        Assert-HK ($parsed.NewName -eq 'RETIRED_Legacy Viewer') "JSON: $($r.Json)"
    }

    It 'uses LocalizedDisplayName for applications looked up by model name and emits ASCII-only JSON' {
        $app = [pscustomobject]@{ ModelName = 'ScopeId_HK/Application_1'; LocalizedDisplayName = "Caf$([char]0xE9) App"; Name = 'ignored' }
        $r = & $invoke -Type Application -Id 'ScopeId_HK/Application_1' -Found $app
        Assert-HK ((Get-HKCalls 'Get-CMApplication')[0].Arguments.Args -like '-ModelName ScopeId_HK/Application_1*') 'Application not looked up by -ModelName.'
        Assert-HK ((& $setCalls)[0].Arguments.NewName -eq "RETIRED_Caf$([char]0xE9) App") "NewName: $((& $setCalls)[0].Arguments.NewName)"
        Assert-HK ($r.Json -notmatch '[^\x00-\x7F]' -and ($r.Json | ConvertFrom-Json).NewName -eq "RETIRED_Caf$([char]0xE9) App") "JSON: $($r.Json)"
    }

    It 'renames only the configuration item whose ModelName matches' {
        $cis = @([pscustomobject]@{ ModelName = 'ScopeId_HK/CI_A'; LocalizedDisplayName = 'CI A' }, [pscustomobject]@{ ModelName = 'ScopeId_HK/CI_B'; LocalizedDisplayName = 'CI B' })
        [void](& $invoke -Type ConfigurationItem -Id 'ScopeId_HK/CI_B' -Found $cis)
        $set = @(& $setCalls)
        Assert-HK ($set.Count -eq 1 -and $set[0].Arguments.NewName -eq 'RETIRED_CI B') "Set calls: $(($set | ForEach-Object { $_.Arguments.NewName }) -join ', ')"
    }

    It 'does not rename again when the name already has the prefix (any case)' {
        $r = & $invoke -Type Collection -Id TST00101 -Found ([pscustomobject]@{ Name = 'retired_Old Pilots' })
        Assert-HK ((& $setCalls).Count -eq 0) 'Already-retired object was renamed again.'
        Assert-HK ($r.Result.Status -eq 'AlreadyRetired') "Status: $($r.Result.Status)"
    }

    It 'reports not found, ambiguous, lookup and rename errors without renaming' {
        $r = & $invoke -Type TaskSequence -Id TST00042
        Assert-HK ($r.Result.Status -eq 'NotFound' -and (& $setCalls).Count -eq 0) "Not found: $($r.Result.Status)"
        $two = @([pscustomobject]@{ Name = 'A' }, [pscustomobject]@{ Name = 'B' })
        $r = & $invoke -Type DriverPackage -Id TST00002 -Found $two
        Assert-HK ($r.Result.Status -eq 'Ambiguous' -and (& $setCalls).Count -eq 0) "Ambiguous: $($r.Result.Status)"
        $r = & $invoke -Type Package -Id TST00001 -GetThrows
        Assert-HK ($r.Result.Status -eq 'Failed' -and $r.Result.Message -like '*provider error*') "Get error: $($r.Json)"
        $r = & $invoke -Type Package -Id TST00001 -Found ([pscustomobject]@{ Name = 'Pkg' }) -SetThrows
        Assert-HK ($r.Result.Status -eq 'Failed' -and $r.Result.Message -like '*already in use*') "Set error: $($r.Json)"
    }

    It 'skips deployments, which have no editable name, without loading the ConfigMgr module' {
        $r = & $invoke -Type Deployment -Id 16777301
        Assert-HK ($r.Result.Status -eq 'NotSupported') "Status: $($r.Result.Status)"
        Assert-HK ((Get-HKCalls 'Import-Module').Count -eq 0 -and (& $setCalls).Count -eq 0) 'Deployment touched ConfigMgr.'
    }

    It 'honours WhatIf' {
        $r = & $invoke -Type Package -Id TST00001 -Found ([pscustomobject]@{ Name = 'Pkg' }) -WhatIf
        Assert-HK ((& $setCalls).Count -eq 0 -and $r.Result.Status -eq 'WhatIf') "WhatIf: $($r.Result.Status)"
        Assert-HK ($r.Result.FolderStatus -eq 'WhatIf' -and (Get-HKCalls 'Move-CMObject').Count -eq 0 -and (Get-HKCalls 'New-Item').Count -eq 0) "Folder: $($r.Json)"
    }

    It 'creates the Retired folder under the object node and moves the renamed object into it' {
        $pkg = [pscustomobject]@{ PackageID = 'TST00001'; Name = 'Legacy Viewer' }
        $r = & $invoke -Type Package -Id TST00001 -Found $pkg
        $new = @(Get-HKCalls 'New-Item')
        Assert-HK ($new.Count -eq 1 -and $new[0].Arguments.Path -eq 'TST:\Package' -and $new[0].Arguments.Name -eq 'Retired') "New-Item: $($new | ForEach-Object { $_.Arguments.Path })"
        $move = @(Get-HKCalls 'Move-CMObject')
        Assert-HK ($move.Count -eq 1 -and $move[0].Arguments.FolderPath -eq 'TST:\Package\Retired' -and $move[0].Arguments.InputObject -eq $pkg) 'Wrong move target.'
        $parsed = $r.Json | ConvertFrom-Json
        Assert-HK ($parsed.Status -eq 'Renamed' -and $parsed.FolderStatus -eq 'Moved' -and $parsed.FolderPath -eq 'TST:\Package\Retired') "JSON: $($r.Json)"
    }

    It 'uses the device collection node and does not move an object already in the Retired folder' {
        $col = [pscustomobject]@{ CollectionID = 'TST00101'; Name = 'RETIRED_Old Pilots'; CollectionType = 2 }
        $r = & $invoke -Type Collection -Id TST00101 -Found $col -FolderExists -FolderItems @([pscustomobject]@{ CollectionID = 'TST00101' })
        Assert-HK ((Get-HKCalls 'Get-ChildItem')[0].Arguments.Path -eq 'TST:\DeviceCollection\Retired') "Listed: $((Get-HKCalls 'Get-ChildItem')[0].Arguments.Path)"
        Assert-HK ((Get-HKCalls 'Move-CMObject').Count -eq 0 -and (Get-HKCalls 'New-Item').Count -eq 0) 'Object already in the folder was moved again.'
        Assert-HK ($r.Result.Status -eq 'AlreadyRetired' -and $r.Result.FolderStatus -eq 'AlreadyInFolder') "Result: $($r.Json)"
    }

    It 'moves an already-prefixed object into an existing folder, and reports a failed move without undoing the rename' {
        $col = [pscustomobject]@{ CollectionID = 'TST00102'; Name = 'RETIRED_Users'; CollectionType = 1 }
        $r = & $invoke -Type Collection -Id TST00102 -Found $col -FolderExists -FolderItems @([pscustomobject]@{ CollectionID = 'TST00999' })
        Assert-HK ((Get-HKCalls 'New-Item').Count -eq 0 -and (Get-HKCalls 'Move-CMObject')[0].Arguments.FolderPath -eq 'TST:\UserCollection\Retired') 'Wrong user collection move.'
        Assert-HK ($r.Result.FolderStatus -eq 'Moved') "Result: $($r.Json)"
        $r = & $invoke -Type Package -Id TST00001 -Found ([pscustomobject]@{ PackageID = 'TST00001'; Name = 'Pkg' }) -MoveThrows
        Assert-HK ($r.Result.Status -eq 'Renamed' -and $r.Result.FolderStatus -eq 'Failed' -and $r.Result.FolderMessage -like '*folder move denied*') "Move error: $($r.Json)"
    }

    It 'does not try to move objects after a failed rename or for types without a console folder' {
        [void](& $invoke -Type Package -Id TST00001 -Found ([pscustomobject]@{ Name = 'Pkg' }) -SetThrows)
        Assert-HK ((Get-HKCalls 'Move-CMObject').Count -eq 0) 'Moved after a failed rename.'
        $r = & $invoke -Type SoftwareUpdateGroup -Id 1234 -Found ([pscustomobject]@{ LocalizedDisplayName = 'SUG' })
        Assert-HK ($r.Result.Status -eq 'Renamed' -and $r.Result.FolderStatus -eq 'NotSupported' -and (Get-HKCalls 'Move-CMObject').Count -eq 0) "SUG: $($r.Json)"
    }
}

#endregion

#region Remove-CMArchivedObject.ps1 ------------------------------------------

Describe 'Mocked | Remove-CMArchivedObject.ps1' {
    $scriptPath = Get-HKScriptPath 'Remove-CMArchivedObject.ps1'
    $cmGets = 'Get-CMApplication', 'Get-CMPackage', 'Get-CMDriverPackage', 'Get-CMTaskSequence', 'Get-CMBootImage', 'Get-CMOperatingSystemImage',
        'Get-CMOperatingSystemInstaller', 'Get-CMSoftwareUpdateDeploymentPackage', 'Get-CMCollection', 'Get-CMSoftwareUpdateGroup',
        'Get-CMConfigurationItem', 'Get-CMBaseline'
    $cmRemoves = $cmGets -replace '^Get-', 'Remove-'
    $replacements = @{
        '[string]$ObjectType'   = '[string]$ObjectType = $global:HKFake.Type'
        '[string]$ObjectId'     = '[string]$ObjectId = $global:HKFake.Id'
        '$Result = [ordered]@{' = '$WhatIfPreference = $global:HKFake.WhatIf; $Result = [ordered]@{'
    }
    $newMocks = {
        $mocks = New-HKSiteMocks
        foreach ($g in $cmGets) {
            $mocks[$g] = [scriptblock]::Create("Add-HKCall '$g' @{ Args = (`$args -join ' ') }; if (`$global:HKFake.GetThrows) { throw 'mock: provider error' }; `$global:HKFake.Found")
        }
        foreach ($r in $cmRemoves) {
            $mocks[$r] = [scriptblock]::Create("param([Parameter(ValueFromPipeline)]`$InputObject, [switch]`$Force) process { Add-HKCall '$r' @{ InputObject = `$InputObject; Force = [bool]`$Force }; if (`$global:HKFake.RemoveThrows) { throw 'mock: object has deployments' } }")
        }
        $mocks
    }
    $invoke = {
        param([string]$Type, [string]$Id, [object[]]$Found = @(), [switch]$GetThrows, [switch]$RemoveThrows, [switch]$WhatIf)
        Reset-HKMockState
        $global:HKFake = @{ Type = $Type; Id = $Id; Found = $Found; GetThrows = [bool]$GetThrows; RemoveThrows = [bool]$RemoveThrows; WhatIf = [bool]$WhatIf }
        $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks (& $newMocks) -Replacements $replacements -CaptureVariables 'Result', 'Json'
        Assert-HKNoGuardHits
        $r
    }
    $removeCalls = { @($global:HKCalls | Where-Object { $_.Command -like 'Remove-CM*' }) }

    It 'safety: harness refuses to run the script if a Remove cmdlet is not mocked' {
        $m = & $newMocks; $m.Remove('Remove-CMPackage'); $m['Write-Host'] = {}
        $threw = $null
        try { [void](ConvertTo-HKMockedScriptText -ScriptPath $scriptPath -Replacements $replacements -MockedCommands @($m.Keys)) } catch { $threw = $_.Exception.Message }
        Assert-HK ($threw -like 'HK-UNSAFE*Remove-CMPackage*') "Expected HK-UNSAFE refusal; got '$threw'"
    }

    It 'deletes a package found by ID on the site drive and reports it as JSON' {
        $pkg = [pscustomobject]@{ PackageID = 'TST00001'; Name = 'RETIRED_Legacy Viewer'; Description = 'Old viewer' }
        $r = & $invoke -Type Package -Id TST00001 -Found $pkg
        Assert-HK ((Get-HKCalls 'Set-Location')[0].Arguments.Path -eq 'TST:') 'Did not switch to the site drive.'
        $removed = @(& $removeCalls)
        Assert-HK ($removed.Count -eq 1 -and $removed[0].Command -eq 'Remove-CMPackage' -and $removed[0].Arguments.InputObject -eq $pkg -and $removed[0].Arguments.Force) "Remove calls: $($removed.Command -join ', ')"
        $parsed = $r.Json | ConvertFrom-Json
        Assert-HK ($parsed.Status -eq 'Deleted' -and $parsed.Name -eq 'RETIRED_Legacy Viewer') "JSON: $($r.Json)"
    }

    It 'does not delete objects whose comment or description contains SkipAutomationRemoval (any case)' {
        $cases = @(
            @{ Type = 'Collection'; Found = [pscustomobject]@{ Name = 'RETIRED_Pilots'; Comment = 'keep: skipautomationremoval' } }
            @{ Type = 'TaskSequence'; Found = [pscustomobject]@{ Name = 'RETIRED_Win10'; Description = 'SkipAutomationRemoval - DR build' } }
            @{ Type = 'Application'; Found = [pscustomobject]@{ LocalizedDisplayName = 'RETIRED_App'; LocalizedDescription = 'SkipAutomationRemoval' } }
        )
        foreach ($case in $cases) {
            $r = & $invoke -Type $case.Type -Id TST00009 -Found $case.Found
            Assert-HK ($r.Result.Status -eq 'Protected' -and (& $removeCalls).Count -eq 0) "$($case.Type): $($r.Json)"
        }
    }

    It 'reports not found, ambiguous, lookup and delete errors' {
        $r = & $invoke -Type TaskSequence -Id TST00042
        Assert-HK ($r.Result.Status -eq 'NotFound' -and (& $removeCalls).Count -eq 0) "Not found: $($r.Result.Status)"
        $r = & $invoke -Type DriverPackage -Id TST00002 -Found @([pscustomobject]@{ Name = 'A' }, [pscustomobject]@{ Name = 'B' })
        Assert-HK ($r.Result.Status -eq 'Ambiguous' -and (& $removeCalls).Count -eq 0) "Ambiguous: $($r.Result.Status)"
        $r = & $invoke -Type Package -Id TST00001 -GetThrows
        Assert-HK ($r.Result.Status -eq 'Failed' -and $r.Result.Message -like '*provider error*') "Get error: $($r.Json)"
        $r = & $invoke -Type Application -Id 'ScopeId_HK/Application_1' -Found ([pscustomobject]@{ LocalizedDisplayName = 'App' }) -RemoveThrows
        Assert-HK ($r.Result.Status -eq 'Failed' -and $r.Result.Message -like '*has deployments*') "Remove error: $($r.Json)"
    }

    It 'skips deployments without loading the ConfigMgr module, and honours WhatIf' {
        $r = & $invoke -Type Deployment -Id 16777301
        Assert-HK ($r.Result.Status -eq 'NotSupported' -and (Get-HKCalls 'Import-Module').Count -eq 0) "Deployment: $($r.Json)"
        $r = & $invoke -Type Package -Id TST00001 -Found ([pscustomobject]@{ Name = 'Pkg' }) -WhatIf
        Assert-HK ((& $removeCalls).Count -eq 0 -and $r.Result.Status -eq 'WhatIf') "WhatIf: $($r.Result.Status)"
    }
}

#endregion

#region Invoke-PackageSourceCleanup.ps1 ---------------------------------------

Describe 'Mocked | Invoke-PackageSourceCleanup.ps1' {
    $scriptPath = Get-HKScriptPath 'Invoke-PackageSourceCleanup.ps1'
    $invoke = {
        param([string[]]$Lines, [string[]]$RemoveFails = @(), [int]$CmdExitCode = 0)
        Reset-HKMockState
        $global:HKFake = @{ Lines = $Lines; RemoveFails = $RemoveFails; CmdExitCode = $CmdExitCode }
        $mocks = @{
            'Get-Content'   = { param([Parameter(Position = 0)]$Path, $ReadCount) Add-HKCall 'Get-Content' @{ Path = $Path; ReadCount = $ReadCount }; , [object[]]$global:HKFake.Lines }
            'Remove-Item'   = {
                [CmdletBinding()] param([string]$Path, [string]$LiteralPath, [switch]$Recurse, [switch]$Force)
                Add-HKCall 'Remove-Item' @{ Path = $Path; LiteralPath = $LiteralPath; Recurse = $Recurse.IsPresent; Force = $Force.IsPresent; Bound = (@($PSBoundParameters.Keys) -join ',') }
                if ($global:HKFake.RemoveFails -contains "$Path$LiteralPath") { throw "mock: Access to the path '$Path$LiteralPath' is denied." }
            }
            'Start-Process' = {
                # Real Start-Process without -PassThru does not report the child's exit code.
                [CmdletBinding()] param($FilePath, [object[]]$ArgumentList, [switch]$NoNewWindow, [switch]$Wait, [switch]$PassThru)
                Add-HKCall 'Start-Process' @{ FilePath = $FilePath; ArgumentList = $ArgumentList; CommandLine = ($ArgumentList -join ' '); SimulatedExitCode = $global:HKFake.CmdExitCode }
                if ($PassThru) { [pscustomobject]@{ ExitCode = $global:HKFake.CmdExitCode } }
            }
        }
        $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks $mocks -CaptureVariables 'SuccessfulDeletions', 'UnsuccessfulDeletions'
        Assert-HKNoGuardHits
        $r
    }

    It 'safety: harness refuses to run the script if Remove-Item is not mocked' {
        $threw = $null
        try { [void](ConvertTo-HKMockedScriptText -ScriptPath $scriptPath -MockedCommands 'Get-Content', 'Start-Process', 'Write-Host') } catch { $threw = $_.Exception.Message }
        Assert-HK ($threw -like 'HK-UNSAFE*Remove-Item*') "Expected HK-UNSAFE refusal; got '$threw'"
    }

    It 'reads C:\temp\UnreferencedDirectories.csv and deletes a plain path recursively' {
        $r = & $invoke -Lines '\\fs\PS\Old\App1'
        Assert-HK ((Get-HKCalls 'Get-Content')[0].Arguments.Path -eq 'C:\temp\UnreferencedDirectories.csv') 'Unexpected input path.'
        $c = (Get-HKCalls 'Remove-Item')[0].Arguments
        Assert-HK ("$($c.Path)$($c.LiteralPath)" -eq '\\fs\PS\Old\App1' -and $c.Recurse -and $c.Force) 'Remove-Item not called with the path, -Recurse and -Force.'
        Assert-HK (@($r.SuccessfulDeletions) -contains '\\fs\PS\Old\App1') 'Not reported as successful.'
    }

    It 'records Remove-Item failures as unsuccessful and continues' {
        $r = & $invoke -Lines '\\fs\PS\Old\Locked', '\\fs\PS\Old\Free' -RemoveFails '\\fs\PS\Old\Locked'
        Assert-HK (@($r.UnsuccessfulDeletions).Count -eq 1 -and @($r.UnsuccessfulDeletions)[0].Path -eq '\\fs\PS\Old\Locked') 'Failure not recorded.'
        Assert-HK (@($r.SuccessfulDeletions) -contains '\\fs\PS\Old\Free') 'Did not continue after failure.'
    }

    It 'BUG CHECK: paths containing wildcard characters are removed literally (-LiteralPath)' {
        [void](& $invoke -Lines '\\fs\PS\Old\Tool [x64]')
        $c = (Get-HKCalls 'Remove-Item')[0].Arguments
        Set-HKMeta -Message "Remove-Item bound parameters: $($c.Bound)"
        Assert-HK ($c.LiteralPath -eq '\\fs\PS\Old\Tool [x64]') "Remove-Item -Path treats '[x64]' as a wildcard set: the folder is not found (or, with *, ? or [], other folders can match)."
    }

    It 'BUG CHECK: a path containing a comma reaches RMDIR as one quoted argument' {
        [void](& $invoke -Lines '\\fs\PS\Vendor, Inc\App')
        $cl = (Get-HKCalls 'Start-Process')[0].Arguments.CommandLine
        Set-HKMeta -Message "cmd.exe command line: $cl"
        Assert-HK ($cl -like '*"\\fs\PS\Vendor, Inc\App"*') "Start-Process joins -ArgumentList unquoted => '$cl'. cmd treats space/comma as separators, so RMDIR /S /Q gets '\\fs\PS\Vendor' (a PARENT folder) and 'Inc\App' (relative to the current directory)."
    }

    It 'BUG CHECK: a failing RMDIR (non-zero exit code) is not reported as a successful deletion' {
        $r = & $invoke -Lines '\\fs\PS\Old\A,B' -CmdExitCode 2
        Assert-HK (@($r.SuccessfulDeletions).Count -eq 0) 'Start-Process is called without -PassThru, so the exit code is never checked and every RMDIR is recorded as successful.'
    }

    It 'native evidence: Start-Process passes ArgumentList elements unquoted (harmless ECHO probe)' {
        if (-not (Test-Path -LiteralPath $script:HKWorkDir)) { [void](New-Item -ItemType Directory -Path $script:HKWorkDir) }
        $out = Join-Path $script:HKWorkDir ("echo-{0}.txt" -f [guid]::NewGuid().ToString('N'))
        try {
            Microsoft.PowerShell.Management\Start-Process -FilePath $env:ComSpec -ArgumentList ('/c', 'ECHO', '[', '\\fs\PS\Vendor, Inc\App', ']') -NoNewWindow -Wait -RedirectStandardOutput $out
            $echo = ([IO.File]::ReadAllText($out)).Trim()
        }
        finally { if (Test-Path -LiteralPath $out) { [IO.File]::Delete($out) } }
        Set-HKMeta -Message "cmd.exe received: $echo"
        Assert-HK ($echo -eq '[ \\fs\PS\Vendor, Inc\App ]') "Unexpected echo: $echo"
    }
}

#endregion

#region Identify-OrphanedContentInConfigMgrPackageSource.ps1 -------------------

Describe 'Mocked | Identify-OrphanedContentInConfigMgrPackageSource.ps1' {
    $scriptPath = Get-HKScriptPath 'Identify-OrphanedContentInConfigMgrPackageSource.ps1'
    $invoke = {
        param([string[]]$Dirs, [string[]]$Sources, [switch]$ScanThrows, [switch]$SqlThrows)
        Reset-HKMockState
        $global:HKFake = @{ Dirs = $Dirs; Sources = $Sources; ScanThrows = [bool]$ScanThrows; SqlThrows = [bool]$SqlThrows }
        $mocks = @{
            'Get-ChildItem' = {
                [CmdletBinding()] param($Path, [switch]$Recurse, [switch]$Directory, $Depth)
                Add-HKCall 'Get-ChildItem' @{ Path = $Path; Depth = $Depth }
                if ($global:HKFake.ScanThrows) { throw "mock: Access denied to $Path" }
                $global:HKFake.Dirs | ForEach-Object { [pscustomobject]@{ FullName = $_ } }
            }
            'Out-File'      = {
                [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject, [Parameter(Position = 0)]$FilePath, [switch]$Force)
                begin { $lines = New-Object System.Collections.ArrayList }
                process { if ($null -ne $InputObject) { [void]$lines.Add([string]$InputObject) } }
                end { Add-HKCall 'Out-File' @{ FilePath = $FilePath; Lines = @($lines) } }
            }
        }
        $mocks = Add-HKContentMocks $mocks
        $r = Invoke-HKMockedScript -ScriptPath $scriptPath -Mocks $mocks -RemoveFunctions 'Get-SQLData' `
            -AssignmentOverrides @{ PackageSource = '"\\fs\PS"' } -CaptureVariables 'UnreferencedDirectories', 'AllValidDirectories'
        Assert-HKNoGuardHits
        $r
    }
    $reported = { $o = Get-HKCalls 'Out-File'; if ($o) { @($o[0].Arguments.Lines) } else { @() } }

    It 'reports unreferenced folders only, keeping parents of referenced content' {
        [void](& $invoke -Dirs '\\fs\PS\Apps', '\\fs\PS\Apps\App1', '\\fs\PS\Apps\App1\x64', '\\fs\PS\Apps\Orphan' -Sources '\\fs\PS\Apps\App1')
        $r = & $reported
        Assert-HK (($r -join ',') -eq '\\fs\PS\Apps\Orphan') "Reported: $($r -join ', ')"
        Assert-HK ((Get-HKCalls 'Out-File')[0].Arguments.FilePath -eq 'C:\temp\UnreferencedDirectories.csv') 'Unexpected output path.'
        Assert-HK ((Get-HKCalls 'Get-ChildItem')[0].Arguments.Depth -eq 8) 'Unexpected scan depth.'
    }

    It 'treats the folder of a directly referenced .wim as referenced' {
        [void](& $invoke -Dirs '\\fs\PS\OSD', '\\fs\PS\OSD\Win11', '\\fs\PS\OSD\Old' -Sources '\\fs\PS\OSD\Win11\install.wim')
        $r = & $reported
        Assert-HK (($r -join ',') -eq '\\fs\PS\OSD\Old') "Reported: $($r -join ', ')"
    }

    It 'BUG CHECK: stops without querying SQL or writing output when the share cannot be enumerated' {
        $r = & $invoke -Dirs @() -Sources @() -ScanThrows
        $err = @($r.HKErrors) -join ' | '
        Set-HKMeta -Message "Errors: $err"
        Assert-HK (@(Get-HKCalls 'Get-SQLData').Count -eq 0 -and @(Get-HKCalls 'Out-File').Count -eq 0) "Script continued after the scan failed (SQL queried, output written). Line 21 'Write-Error -Exception `$_' fails parameter binding inside the catch block, which aborts the catch block before 'Break' (line 22) runs. Errors: $err"
    }

    It 'BUG CHECK: does not report every folder as orphaned when the content source query fails' {
        $r = & $invoke -Dirs '\\fs\PS\Apps', '\\fs\PS\Apps\InUse' -Sources '\\fs\PS\Apps\InUse' -SqlThrows
        $rep = & $reported
        Set-HKMeta -Message "Reported: $($rep -join ', '); Errors: $(@($r.HKErrors) -join ' | ')"
        Assert-HK ($rep.Count -eq 0) "SQL failure: 'Write-Error -Exception `$_' (line 65) fails binding, the catch block aborts before 'Break' (line 66), `$Results is empty and EVERY folder is written to the CSV as unreferenced (input for Invoke-PackageSourceCleanup.ps1): $($rep -join ', ')"
    }

    It 'BUG CHECK: a referenced folder whose name contains [ ] is not reported as orphaned' {
        [void](& $invoke -Dirs '\\fs\PS\Apps', '\\fs\PS\Apps\Tool [x64]' -Sources '\\fs\PS\Apps\Tool [x64]')
        $r = & $reported
        Set-HKMeta -Message "Reported: $($r -join ', ')"
        Assert-HK ($r -notcontains '\\fs\PS\Apps\Tool [x64]') "Line 98 uses -like `"`$ContentSourceDirectory*`"; '[x64]' is a wildcard set, so the in-use folder is reported as unreferenced and would be deleted by Invoke-PackageSourceCleanup.ps1."
    }

    It 'BUG CHECK: an orphaned sibling with the same prefix (App1 vs App10) is reported' {
        [void](& $invoke -Dirs '\\fs\PS\Apps\App1', '\\fs\PS\Apps\App10' -Sources '\\fs\PS\Apps\App1')
        $r = & $reported
        Set-HKMeta -Message "Reported: $($r -join ', ')"
        Assert-HK ($r -contains '\\fs\PS\Apps\App10') "Unanchored -match (line 82) marks '\\fs\PS\Apps\App10' as referenced by '\\fs\PS\Apps\App1'; orphaned content is missed."
    }
}

#endregion
