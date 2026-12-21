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

    It 'archives every approved candidate when no target is given, as the current user by default' {
        $output = & $runner -Stage Archive -PythonPath $python -Confirm:$false
        $output[1] | Should Be "-m collector archive --all --actor $env:USERDOMAIN\$env:USERNAME"
        $output = & $runner -Stage Archive -Actor 'Lifecycle Reviewer' -PythonPath $python -Confirm:$false
        $output[1] | Should Be '-m collector archive --all --actor "Lifecycle Reviewer"'
    }

    It 'lists bulk archive candidates with -WhatIf instead of archiving them' {
        $output = & $runner -Stage Archive -Actor 'Reviewer' -PythonPath $python -WhatIf
        $output[1] | Should Be '-m collector archive --all --actor Reviewer --dry-run'
    }

    It 'previews deletion of every due archived object unless -Apply is given' {
        $output = & $runner -Stage Delete -Actor 'Reviewer' -PythonPath $python
        $output[1] | Should Be '-m collector delete --actor Reviewer --dry-run'
        $output = & $runner -Stage Delete -Actor 'Reviewer' -Apply -PythonPath $python -WhatIf
        $output[1] | Should Be '-m collector delete --actor Reviewer --dry-run'
    }

    It 'deletes every due archived object with -Apply, as the current user by default' {
        $output = & $runner -Stage Delete -Apply -PythonPath $python -Confirm:$false
        $output[1] | Should Be "-m collector delete --actor $env:USERDOMAIN\$env:USERNAME"
        { & $runner -Stage Delete -Group Package -Actor 'Reviewer' -WhatIf } | Should Throw 'cannot be combined with -Group'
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

    Context 'Library\Resources.xml' {
        $libraryDir = Join-Path $TestDrive 'Library'
        [void](New-Item -ItemType Directory -Path $libraryDir -Force)
        Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot) 'Library\Resources.ps1') -Destination $libraryDir
        $xmlPath = Join-Path $TestDrive 'Resources.test.xml'
        Set-Content -LiteralPath $xmlPath -Encoding UTF8 -Value @'
<sites>
  <site1 uat="" sccmsqldbname="SCCM" sqlserver="UATSQL\INST" site="cas" sccmserver="uat.example"></site1>
  <site1 prod="" sccmsqldbname="CM_PR1" sqlserver="PRODSQL" site="PR1" sccmserver="prod.example"></site1>
  <reportingsql prod="" sqlserver="PRODREP\INST" sqldbname="ConfigMgrHousekeeping"></reportingsql>
  <site1 dev="" sccmsqldbname="CM_DV1" sqlserver="DEVSQL" site="DV1" sccmserver="dev.example"></site1>
  <reportingsql dev="" sqlserver="DEVREP" sqldbname="HousekeepingDev"></reportingsql>
  <spdwsql spdwsql="" sqlserver="X" sqldbname="Y"></spdwsql>
</sites>
'@
        $envPython = Join-Path $TestDrive 'collector env.cmd'
        Set-Content -LiteralPath $envPython -Encoding ASCII -Value @'
@echo off
echo HK=%HK_DB_CONN%
echo CM=%CM_DB_CONN%
echo ENV=%HK_ENVIRONMENT%
exit /b 0
'@
        $resourceVars = 'HK_ENVIRONMENT', 'CM_SQL_SERVER', 'CM_SQL_DATABASE', 'HK_SITE_CODE', 'HK_SITE_SERVER', 'EPP_DB_CONN'

        It 'reads the environment site and reporting nodes, defaulting the reporting database to the site SQL server' {
            . (Join-Path $libraryDir 'Resources.ps1')
            $uat = Get-HKResource -Path $xmlPath
            $uat.SiteCode | Should Be 'CAS'
            $uat.CMSqlServer | Should Be 'UATSQL\INST'
            $uat.ReportingSqlServer | Should Be 'UATSQL\INST'
            $uat.ReportingDatabase | Should Be 'ConfigMgrHousekeeping'
            $prod = Get-HKResource -Environment PROD -Path $xmlPath
            "$($prod.SiteServer)|$($prod.CMDatabase)|$($prod.ReportingSqlServer)|$($prod.ReportingDatabase)" |
                Should Be 'prod.example|CM_PR1|PRODREP\INST|ConfigMgrHousekeeping'
            { Get-HKResource -Environment DEV -Path $xmlPath } |
                Should Throw "names database 'HousekeepingDev'; only ConfigMgrHousekeeping is supported"
        }

        It 'fills missing connections from Resources.xml for the collector run only' {
            $env:HK_DB_CONN = $null
            $env:CM_DB_CONN = $null
            foreach ($name in $resourceVars) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
            $output = & $runner -Stage Discover -Environment PROD -ResourcesPath $xmlPath -PythonPath $envPython -Confirm:$false
            $output[0] | Should Match '^HK=.*Server=PRODREP\\INST;Database=ConfigMgrHousekeeping;'
            $output[1] | Should Match '^CM=.*Server=PRODSQL;Database=CM_PR1;.*ApplicationIntent=ReadOnly;'
            $output[2] | Should Be 'ENV=PROD'
            $env:HK_DB_CONN | Should BeNullOrEmpty
            $env:CM_DB_CONN | Should BeNullOrEmpty
            foreach ($name in $resourceVars) { [Environment]::GetEnvironmentVariable($name) | Should BeNullOrEmpty }
        }

        It 'keeps connections already set in the session' {
            $output = & $runner -Stage Discover -ResourcesPath $xmlPath -PythonPath $envPython -Confirm:$false
            $output[0] | Should Be 'HK=mock reporting database'
            $output[1] | Should Be 'CM=mock ConfigMgr database'
        }
    }
}
