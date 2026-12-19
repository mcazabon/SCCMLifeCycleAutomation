#requires -Version 5.1
# Static checks for every .ps1 in the repo (excluding reporting\ and tests\).
. (Join-Path $PSScriptRoot 'HousekeepingTestHelpers.ps1')

$commonParams = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
$cmParamMap = $null
$cmParamMapError = $null
try {
    # Offline reflection over AdminUI.PS.dll in a child process (no module import, no site connection).
    $json = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Get-CMCmdletParameterMap.ps1')
    if ($LASTEXITCODE -ne 0) { throw "exit code $LASTEXITCODE" }
    $cmParamMap = ($json -join '') | ConvertFrom-Json
}
catch { $cmParamMapError = "Could not build ConfigMgr cmdlet parameter map: $_" }

$psaAvailable = [bool](Get-Module -ListAvailable PSScriptAnalyzer)

foreach ($file in Get-HKRepoScripts) {
    $describeName = "Static | $($file.Name)"
    Describe $describeName {
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)

        It 'parses without errors' {
            $msg = ($parseErrors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; '
            Set-HKMeta -Message $msg
            @($parseErrors).Count | Should Be 0
        }

        if (-not $psaAvailable) {
            Set-HKSkipReason -Describe $describeName -It 'PSScriptAnalyzer has no Error-severity findings' -Reason 'PSScriptAnalyzer is not installed (Install-Module was not permitted in this session); custom AST lint rules below are used instead.'
        }
        It 'PSScriptAnalyzer has no Error-severity findings' -Skip:(-not $psaAvailable) {
            $r = @(Invoke-ScriptAnalyzer -Path $file.FullName)
            Set-HKMeta -Message (($r | ForEach-Object { "[$($_.Severity)] $($_.RuleName) line $($_.Line)" }) -join '; ') -RowCount $r.Count
            @($r | Where-Object { $_.Severity -eq 'Error' }).Count | Should Be 0
        }

        It 'custom lint has no Warning-severity findings' {
            $findings = @(Get-HKLintFindings -Path $file.FullName)
            $warn = @($findings | Where-Object Severity -eq 'Warning')
            $info = @($findings | Where-Object Severity -eq 'Information')
            $fmt = { param($x) ($x | ForEach-Object { "[$($_.Severity)] $($_.Rule) line $($_.Line): $($_.Text)" }) -join ' | ' }
            $msg = (& $fmt $warn)
            if ($info.Count) { $msg = (@($msg, ('Info: ' + (& $fmt $info))) | Where-Object { $_ }) -join ' || ' }
            Set-HKMeta -Message $msg -RowCount $findings.Count
            if ($warn.Count) { throw "Lint warnings: $(& $fmt $warn)" }
        }

        $cmCommands = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -match '^\w+-CM' }, $true))
        if ($cmCommands.Count) {
            if ($cmParamMapError) { Set-HKSkipReason -Describe $describeName -It 'ConfigMgr cmdlets and parameters exist in the installed module' -Reason $cmParamMapError }
            It 'ConfigMgr cmdlets and parameters exist in the installed module' -Skip:([bool]$cmParamMapError) {
                $problems = New-Object System.Collections.ArrayList
                foreach ($c in $cmCommands) {
                    $name = $c.GetCommandName()
                    $known = $cmParamMap.$name
                    if (-not $known) { [void]$problems.Add("line $($c.Extent.StartLineNumber): cmdlet $name not found"); continue }
                    foreach ($p in $c.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] }) {
                        if ($commonParams -contains $p.ParameterName) { continue }
                        $hits = @($known | Where-Object { $_ -like "$($p.ParameterName)*" })
                        if (-not ($known -contains $p.ParameterName) -and $hits.Count -ne 1) { [void]$problems.Add("line $($c.Extent.StartLineNumber): $name has no parameter -$($p.ParameterName)") }
                    }
                }
                Set-HKMeta -Message ("Checked $($cmCommands.Count) ConfigMgr cmdlet invocation(s) offline against AdminUI.PS.dll. " + ($problems -join '; ')) -RowCount $cmCommands.Count
                $problems.Count | Should Be 0
            }
        }
    }
}
