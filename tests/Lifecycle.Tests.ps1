#requires -Version 5.1

Describe 'Mocked | Invoke-CMHousekeepingLifecycle.ps1' {
    $runner = Join-Path $TestDrive 'Invoke-CMHousekeepingLifecycle.ps1'
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot) 'Invoke-CMHousekeepingLifecycle.ps1') -Destination $runner
    $collectorDir = Join-Path $TestDrive 'reporting\collector'
    $scriptsDir = Join-Path $TestDrive 'PowerShell Scripts'
    [void](New-Item -ItemType Directory -Path $collectorDir, $scriptsDir -Force)

    $python = Join-Path $TestDrive 'collector stub.cmd'
    Set-Content -LiteralPath $python -Encoding ASCII -Value @'
@echo off
echo %CD%
echo %*
exit /b 0
'@
    $failingPython = Join-Path $TestDrive 'collector failure.cmd'
    Set-Content -LiteralPath $failingPython -Encoding ASCII -Value @'
@echo off
echo Traceback (most recent call last): 1>&2
echo RuntimeError: mock collector failure 1>&2
exit /b 2
'@

    Set-Content -LiteralPath (Join-Path $scriptsDir 'Delete-CMPackagesAndContentSource.ps1') -Value @'
[CmdletBinding(SupportsShouldProcess)]
param()
$WhatIfPreference
Set-Location -LiteralPath $PSScriptRoot
'@

    BeforeEach {
        $originalHkConnection = $env:HK_DB_CONN
        $originalCmConnection = $env:CM_DB_CONN
        $env:HK_DB_CONN = 'mock reporting database'
        $env:CM_DB_CONN = 'mock ConfigMgr database'
    }

    AfterEach {
        $env:HK_DB_CONN = $originalHkConnection
        $env:CM_DB_CONN = $originalCmConnection
    }

    It 'dispatches discovery and reconciliation to the same collector command from its module directory' {
        foreach ($stage in 'Discover', 'Reconcile') {
            $output = & $runner -Stage $stage -PythonPath $python -Confirm:$false
            $output[0] | Should Be $collectorDir
            $output[1] | Should Be '-m collector discover'
        }
    }

    It 'archives the exact object with the supplied actor without bypassing review' {
        $output = & $runner -Stage Archive -ObjectKey 'Package:XYZ00001' -Actor 'Lifecycle Reviewer' -PythonPath $python -Confirm:$false
        $output[1] | Should Be '-m collector archive Package:XYZ00001 --actor "Lifecycle Reviewer"'
    }

    It 'archives the selected collection by ID without bypassing review' {
        $output = & $runner -Stage Archive -CollectionId 'xyz00002' -Actor 'Lifecycle Reviewer' -PythonPath $python -Confirm:$false
        $output[1] | Should Be '-m collector archive Collection:XYZ00002 --actor "Lifecycle Reviewer"'
    }

    It 'rejects ambiguous collection targets before running the collector' {
        { & $runner -Stage Archive -ObjectKey 'Package:XYZ00001' -CollectionId 'XYZ00002' -Actor 'Reviewer' -WhatIf } |
            Should Throw 'cannot be combined with -ObjectKey'
        { & $runner -Stage Retire -CollectionId 'XYZ00002' -WhatIf } | Should Throw 'only be used with -Stage Archive'
    }

    It 'archives the selected task sequence by ID without bypassing review' {
        $output = & $runner -Stage Archive -TaskSequenceId 'xyz00003' -Actor 'Lifecycle Reviewer' -PythonPath $python -Confirm:$false
        $output[1] | Should Be '-m collector archive TaskSequence:XYZ00003 --actor "Lifecycle Reviewer"'
    }

    It 'rejects a task sequence ID combined with another target or stage' {
        { & $runner -Stage Archive -CollectionId 'XYZ00002' -TaskSequenceId 'XYZ00003' -Actor 'Reviewer' -WhatIf } |
            Should Throw 'cannot be combined with -ObjectKey or -CollectionId'
        { & $runner -Stage Retire -TaskSequenceId 'XYZ00003' -WhatIf } | Should Throw 'only be used with -Stage Archive'
    }

    It 'runs the RETIRED_ rename sweep, optionally for one object' {
        (& $runner -Stage Retire -PythonPath $python -Confirm:$false)[1] | Should Be '-m collector retire'
        $output = & $runner -Stage Retire -ObjectKey 'Package:XYZ00001' -Actor 'Lifecycle Reviewer' -PythonPath $python -Confirm:$false
        $output[1] | Should Be '-m collector retire --object Package:XYZ00001 --actor "Lifecycle Reviewer"'
    }

    It 'preserves the full collector error, reports its exit code, and restores the original location' {
        $initialLocation = (Get-Location).Path
        $output = @(& {
            try { & $runner -Stage Discover -PythonPath $failingPython -Confirm:$false }
            catch { $_.Exception.Message }
        } 2>&1)
        $output.Count | Should Be 3
        $output[0].ToString().TrimEnd() | Should Be 'Traceback (most recent call last):'
        $output[1].ToString().TrimEnd() | Should Be 'RuntimeError: mock collector failure'
        $output[2] | Should Match 'Collector Discover failed \(exit code 2\)'
        (Get-Location).Path | Should Be $initialLocation
    }

    It 'names the missing connection settings instead of starting the collector with examples' {
        $env:HK_DB_CONN = $null
        $env:CM_DB_CONN = $null
        { & $runner -Stage Discover -PythonPath $failingPython -Confirm:$false } | Should Throw 'Set HK_DB_CONN and CM_DB_CONN'
    }

    It 'skips collector execution under WhatIf' {
        { & $runner -Stage Discover -PythonPath $failingPython -WhatIf } | Should Not Throw
    }

    It 'previews by default, applies only on request, and restores the original location' {
        $initialLocation = (Get-Location).Path
        (& $runner -Stage Delete -Group Package -WarningAction SilentlyContinue) | Should Be $true
        (& $runner -Stage Delete -Group Package -Apply -Confirm:$false -WarningAction SilentlyContinue) | Should Be $false
        (& $runner -Stage Delete -Group Package -Apply -WhatIf -WarningAction SilentlyContinue) | Should Be $true
        (Get-Location).Path | Should Be $initialLocation
    }
}
