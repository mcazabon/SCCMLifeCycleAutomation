#requires -Version 5.1
# Shared helpers for the ConfigMgr housekeeping Pester (3.4-compatible) suite.
# Dot-source from each *.Tests.ps1 file.

$script:HKTestsRoot = $PSScriptRoot
$script:HKRepoRoot = Split-Path -Parent $PSScriptRoot
$script:HKWorkDir = Join-Path $PSScriptRoot '.work'

if (-not $global:HKMeta) { $global:HKMeta = @{} }
if (-not $global:HKOptions) {
    $global:HKOptions = @{
        SqlServer            = 'configmgr-sql.example'
        Database             = 'CM_CAS'
        SiteCode             = 'CAS'
        PackageSourceShare   = '\\configmgr.example\SMS_CAS'
        IncludeLiveConfigMgr = $false
        SkipSql              = $false
        SkipLiveFileSystem   = $false
        OrphanScanDepth      = 3
        ResultsDir           = Join-Path $PSScriptRoot 'results'
    }
}

function Get-HKRepoRoot { $script:HKRepoRoot }

function Get-HKScriptPath {
    param([Parameter(Mandatory)][string]$Name)
    $candidates = @(
        (Join-Path $script:HKRepoRoot $Name),
        (Join-Path (Join-Path $script:HKRepoRoot 'PowerShell Scripts') $Name)
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    throw "Script '$Name' not found in repo."
}

function Get-HKRepoScripts {
    # Every .ps1 in the repo except .git, the concurrently edited reporting\ folder and this tests\ folder.
    Get-ChildItem -LiteralPath $script:HKRepoRoot -Recurse -File -Filter *.ps1 |
        Where-Object { $_.FullName -notmatch '\\(\.git|reporting|tests)\\' } |
        Sort-Object FullName
}

function Get-HKCurrentTestKey {
    $stack = @(Get-PSCallStack)
    $itFrame = $stack | Where-Object { $_.Command -eq 'It' } | Select-Object -First 1
    $dFrame = $stack | Where-Object { $_.Command -eq 'Describe' } | Select-Object -First 1
    if (-not $itFrame -or -not $dFrame) { throw 'Set-HKMeta must be called from inside an It block.' }
    '{0}|{1}' -f $dFrame.GetFrameVariables()['Name'].Value, $itFrame.GetFrameVariables()['Name'].Value
}

function Set-HKMeta {
    # Attaches Message / RowCount to the currently running test for latest.json.
    param([AllowEmptyString()][AllowNull()][string]$Message, [AllowNull()][object]$RowCount, [string]$Key)
    if (-not $Key) { $Key = Get-HKCurrentTestKey }
    $entry = $global:HKMeta[$Key]
    if (-not $entry) { $entry = @{}; $global:HKMeta[$Key] = $entry }
    if ($PSBoundParameters.ContainsKey('Message')) { $entry.Message = $Message }
    if ($PSBoundParameters.ContainsKey('RowCount')) { $entry.RowCount = $RowCount }
}

function Set-HKSkipReason {
    param([Parameter(Mandatory)][string]$Describe, [Parameter(Mandatory)][string]$It, [Parameter(Mandatory)][string]$Reason)
    Set-HKMeta -Key "$Describe|$It" -Message $Reason
}

#region Mock harness ---------------------------------------------------------

# Commands that are allowed to run for real inside a mocked script: no side effects
# outside the PowerShell session.
$script:HKSafeCommands = @(
    'Write-Error', 'Write-Warning', 'Write-Verbose', 'Write-Output', 'Write-Debug',
    'Where-Object', 'Where', '?', 'Select-Object', 'Select', 'ForEach-Object', '%', 'foreach',
    'Sort-Object', 'Format-List', 'fl', 'Format-Table', 'ft', 'New-Object', 'Out-Null',
    'Measure-Object', 'Out-String', 'ConvertTo-Json'
)

# Guard functions: defined (and overridden only by explicit mocks) for every command
# that could touch ConfigMgr, the file system or other processes. Each guard records
# the attempt in $global:HKGuardHits *before* throwing, because the scripts under test
# wrap calls in try/catch and would otherwise swallow the guard exception.
$script:HKGuardNames = @(
    'Remove-Item', 'Remove-ItemProperty', 'Move-Item', 'Rename-Item', 'Clear-Content', 'Set-Content', 'Add-Content',
    'Out-File', 'Export-Csv', 'New-Item', 'Copy-Item', 'Start-Process', 'Invoke-Expression', 'iex', 'Invoke-Command',
    'cmd', 'cmd.exe', 'rmdir', 'rd', 'del', 'erase', 'rm', 'ri', 'robocopy', 'robocopy.exe', 'Invoke-Sqlcmd',
    'Import-Module', 'Set-Location', 'Push-Location', 'cd', 'sl', 'Get-PSDrive', 'New-PSDrive', 'Import-Csv', 'Get-Content', 'Get-ChildItem',
    'Get-WmiObject', 'Invoke-WmiMethod', 'Remove-WmiObject', 'Set-WmiInstance', 'Get-CimInstance', 'Invoke-CimMethod', 'Remove-CimInstance', 'Set-CimInstance',
    'Get-CMApplication', 'Get-CMApplicationDeployment', 'Get-CMBaseline', 'Get-CMBaselineDeployment', 'Get-CMConfigurationItem',
    'Get-CMDriverPackage', 'Get-CMPackage', 'Get-CMPackageDeployment', 'Get-CMTaskSequence', 'Get-CMTaskSequenceDeployment',
    'Remove-CMApplication', 'Remove-CMApplicationDeployment', 'Remove-CMBaseline', 'Remove-CMBaselineDeployment',
    'Remove-CMConfigurationItem', 'Remove-CMDriverPackage', 'Remove-CMPackage', 'Remove-CMPackageDeployment',
    'Remove-CMTaskSequence', 'Remove-CMTaskSequenceDeployment', 'Remove-CMContentDistribution', 'Remove-CMDeployment',
    'Set-CMApplication', 'Set-CMPackage', 'Set-CMTaskSequence', 'Set-CMBaseline', 'New-CMApplicationDeployment', 'New-CMPackageDeployment',
    'Get-CMCollection', 'Get-CMBootImage', 'Get-CMOperatingSystemImage', 'Get-CMOperatingSystemInstaller', 'Get-CMSoftwareUpdateGroup',
    'Get-CMSoftwareUpdateDeploymentPackage', 'Set-CMDriverPackage', 'Set-CMCollection', 'Set-CMConfigurationItem', 'Set-CMBootImage',
    'Set-CMOperatingSystemImage', 'Set-CMOperatingSystemInstaller', 'Set-CMSoftwareUpdateGroup', 'Set-CMSoftwareUpdateDeploymentPackage',
    'Start-CMContentDistribution', 'Invoke-CMContentRedistribution', 'Move-CMObject'
)

$script:HKForbiddenTypePattern = '^(System\.)?(IO\.(File|Directory|FileInfo|DirectoryInfo|FileSystemInfo)|Diagnostics\.Process|Management\.ManagementObject|Microsoft\.VisualBasic\.FileIO.*|Activator)$'

function Reset-HKMockState {
    $global:HKCalls = New-Object System.Collections.ArrayList
    $global:HKHost = New-Object System.Collections.ArrayList
    $global:HKGuardHits = New-Object System.Collections.ArrayList
    $global:HKFake = @{}
    $global:HKFakeCmdExitCode = 0
}

function Add-HKCall {
    param([string]$Command, [hashtable]$Arguments = @{})
    [void]$global:HKCalls.Add([pscustomobject]@{ Command = $Command; Arguments = $Arguments })
}

function Get-HKCalls {
    param([string]$Command)
    @($global:HKCalls | Where-Object { $_.Command -eq $Command })
}

function New-HKSourceTable {
    # Mimics the DataTable returned by the scripts' Get-SQLData (single 'Source' column).
    param([string[]]$Source = @())
    $t = New-Object System.Data.DataTable
    [void]$t.Columns.Add('Source', [string])
    foreach ($s in $Source) { [void]$t.Rows.Add($s) }
    , $t
}

function Get-HKTopLevelAssignment {
    param($Ast, [string]$VariableName)
    @($Ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                ($n.Left.VariablePath.UserPath -replace '^(?i:script|global|local):', '') -eq $VariableName -and
                $n.Parent -is [System.Management.Automation.Language.NamedBlockAst] -and
                $n.Parent.Parent -eq $Ast
            }, $true))
}

function ConvertTo-HKMockedScriptText {
    <#
        Produces the text that will be executed:
          - removes named function definitions (e.g. the real Get-SQLData) so mocks are used
          - overrides the right-hand side of top-level variable assignments (hardcoded inputs)
          - applies literal text replacements (each anchor must occur exactly once)
        Then verifies, by AST, that every command invoked by the transformed script is either
        mocked or on the side-effect-free allowlist. Throws 'HK-UNSAFE' otherwise.
    #>
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$RemoveFunctions = @(),
        [System.Collections.IDictionary]$AssignmentOverrides = @{},
        [System.Collections.IDictionary]$Replacements = @{},
        [string[]]$MockedCommands = @(),
        [string[]]$AllowedDynamic = @()
    )
    $text = [IO.File]::ReadAllText($ScriptPath)
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tok, [ref]$err)
    if ($err) { throw "Parse errors in ${ScriptPath}: $($err[0].Message)" }

    $edits = New-Object System.Collections.ArrayList
    foreach ($fn in $RemoveFunctions) {
        $defs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn }, $true))
        if ($defs.Count -ne 1) { throw "Expected exactly one definition of function '$fn', found $($defs.Count)." }
        [void]$edits.Add(@{ Start = $defs[0].Extent.StartOffset; End = $defs[0].Extent.EndOffset; Text = "# [HK] function $fn removed by test harness" })
    }
    foreach ($var in $AssignmentOverrides.Keys) {
        $as = @(Get-HKTopLevelAssignment -Ast $ast -VariableName $var)
        if ($as.Count -lt 1) { throw "No top-level assignment to `$$var found." }
        $first = $as | Sort-Object { $_.Extent.StartOffset } | Select-Object -First 1
        [void]$edits.Add(@{ Start = $first.Right.Extent.StartOffset; End = $first.Right.Extent.EndOffset; Text = [string]$AssignmentOverrides[$var] })
    }
    foreach ($e in ($edits | Sort-Object { $_.Start } -Descending)) {
        $text = $text.Remove($e.Start, $e.End - $e.Start).Insert($e.Start, $e.Text)
    }
    foreach ($k in $Replacements.Keys) {
        $count = ([regex]::Matches($text, [regex]::Escape($k))).Count
        if ($count -ne 1) { throw "Replacement anchor '$k' found $count times (expected 1)." }
        $text = $text.Replace($k, [string]$Replacements[$k])
    }

    # Safety verification of the transformed script.
    $err = $null
    $ast2 = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tok, [ref]$err)
    if ($err) { throw "Transformed script does not parse: $($err[0].Message)" }
    foreach ($cmd in $ast2.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $name = $cmd.GetCommandName()
        $line = $cmd.Extent.StartLineNumber
        if (-not $name) {
            if ($AllowedDynamic -notcontains $cmd.Extent.Text) { throw "HK-UNSAFE: dynamic invocation '$($cmd.Extent.Text)' (line $line) is not allowed." }
            continue
        }
        if ($MockedCommands -contains $name) { continue }
        if ($script:HKSafeCommands -contains $name) {
            if ($name -eq 'New-Object' -and $cmd.Extent.Text -match 'SqlClient|Odbc|OleDb|WebClient|Process|FileInfo|DirectoryInfo|Management') {
                throw "HK-UNSAFE: '$($cmd.Extent.Text)' (line $line) creates an object with external side effects."
            }
            continue
        }
        throw "HK-UNSAFE: command '$name' (line $line) is neither mocked nor on the safe allowlist."
    }
    foreach ($m in $ast2.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Static }, $true)) {
        $typeName = $m.Expression.TypeName.FullName
        if ($typeName -match $script:HKForbiddenTypePattern) { throw "HK-UNSAFE: static call [$typeName]::$($m.Member) (line $($m.Extent.StartLineNumber))." }
    }
    if ($text -match 'SqlClient') { throw 'HK-UNSAFE: transformed script still references SqlClient.' }
    $text
}

function Invoke-HKMockedScript {
    <#
        Runs a repo script with every external command replaced by a mock.
        - Guard functions are defined first for all dangerous command names.
        - $Mocks (name -> scriptblock) override guards/cmdlets in the same child scope
          (functions take precedence over cmdlets and native commands).
        - The transformed text is written under tests\.work and dot-sourced inside a
          do{}while($false) so stray break/continue cannot escape into Pester.
        Returns a hashtable of the requested script variables.
    #>
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][hashtable]$Mocks,
        [string[]]$RemoveFunctions = @(),
        [System.Collections.IDictionary]$AssignmentOverrides = @{},
        [System.Collections.IDictionary]$Replacements = @{},
        [string[]]$AllowedDynamic = @(),
        [string[]]$CaptureVariables = @()
    )
    if (-not $Mocks.ContainsKey('Write-Host')) {
        $Mocks['Write-Host'] = { param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, $ForegroundColor) [void]$global:HKHost.Add(($Object -join ' ')) }
    }
    $text = ConvertTo-HKMockedScriptText -ScriptPath $ScriptPath -RemoveFunctions $RemoveFunctions `
        -AssignmentOverrides $AssignmentOverrides -Replacements $Replacements -MockedCommands @($Mocks.Keys) -AllowedDynamic $AllowedDynamic

    if (-not (Test-Path -LiteralPath $script:HKWorkDir)) { [void](New-Item -ItemType Directory -Path $script:HKWorkDir) }
    $work = Join-Path $script:HKWorkDir ('{0}.{1}.ps1' -f [IO.Path]::GetFileNameWithoutExtension($ScriptPath), [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($work, $text, (New-Object System.Text.UTF8Encoding $true))
    $location = Get-Location
    # The script runs in a nested pipeline (same runspace, new local scope) so that Pester's enclosing
    # try/catch does not turn statement-terminating errors into script-terminating ones: the script
    # behaves as it would when run interactively. Errors are returned in HKErrors.
    $runner = @'
param($__hkMocks, $__hkWork, $__hkCapture, $__hkGuards)
$ErrorActionPreference = 'Continue'
foreach ($__g in $__hkGuards) {
    $__body = [scriptblock]::Create(('[void]$global:HKGuardHits.Add(''{0}''); throw ''HK-GUARD: blocked un-mocked call to {0}''' -f $__g))
    Set-Item -Path "function:$__g" -Value $__body
}
foreach ($__k in $__hkMocks.Keys) { Set-Item -Path "function:$__k" -Value $__hkMocks[$__k] }
do { $null = . $__hkWork } while ($false)
$__out = @{}
foreach ($__v in $__hkCapture) { $__out[$__v] = Get-Variable -Name $__v -ValueOnly -ErrorAction SilentlyContinue }
$__out
'@
    $ps = [powershell]::Create([System.Management.Automation.RunspaceMode]::CurrentRunspace)
    try {
        [void]$ps.AddScript($runner, $true).AddArgument($Mocks).AddArgument($work).AddArgument($CaptureVariables).AddArgument($script:HKGuardNames)
        $errors = New-Object System.Collections.ArrayList
        $result = $null
        try { $result = @($ps.Invoke() | Where-Object { $_ -is [hashtable] })[-1] }
        catch { [void]$errors.Add($(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message })) }
        foreach ($e in $ps.Streams.Error) { [void]$errors.Add($e.Exception.Message) }
        if (-not $result) { $result = @{} }
        $result['HKErrors'] = @($errors)
        $result
    }
    finally {
        $ps.Dispose()
        if ((Get-Location).Path -ne $location.Path) { Set-Location -LiteralPath $location.Path }
        [IO.File]::Delete($work)
    }
}

#endregion

#region SQL (read-only) --------------------------------------------------------

function Get-HKSqlBody {
    # Strips comments and string literals so keyword checks only see executable T-SQL.
    param([string]$Sql)
    $s = [regex]::Replace($Sql, '/\*.*?\*/', ' ', 'Singleline')
    $s = [regex]::Replace($s, '--[^\r\n]*', ' ')
    $s = [regex]::Replace($s, "'(?:[^']|'')*'", "''")
    $s
}

function Test-HKSqlIsReadOnly {
    # Returns $null when the text is a pure SELECT/WITH query, otherwise the reason.
    param([string]$Sql)
    $body = (Get-HKSqlBody $Sql).Trim()
    if (-not $body) { return 'empty query' }
    if ($body -notmatch '^(?i)(select|with)\b') { return 'does not start with SELECT/WITH' }
    $m = [regex]::Match($body, '(?i)\b(insert|update|delete|merge|drop|alter|create|truncate|exec|execute|grant|revoke|deny|backup|restore|dbcc|shutdown|kill|openrowset|opendatasource|openquery|xp_\w+|sp_\w+|into|waitfor|use|begin|commit|rollback|set)\b')
    if ($m.Success) { return "contains non-SELECT keyword '$($m.Value)'" }
    if ($body -match ';\s*\S') { return 'contains multiple statements' }
    $null
}

function Invoke-HKReadOnlySql {
    <#
        Executes a SELECT inside a transaction that is always rolled back.
        Refuses anything that is not a pure SELECT (Test-HKSqlIsReadOnly).
        Returns @{ Table = DataTable; RowCount = int }.
    #>
    param([Parameter(Mandatory)][string]$Sql, [int]$TimeoutSeconds = 300)
    $reason = Test-HKSqlIsReadOnly $Sql
    if ($reason) { throw "HK-UNSAFE SQL refused: $reason" }
    $cs = 'Server={0};Database={1};Integrated Security=SSPI;Application Name=ConfigMgrHousekeepingTests;ApplicationIntent=ReadOnly' -f $global:HKOptions.SqlServer, $global:HKOptions.Database
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    $conn.Open()
    try {
        $tran = $conn.BeginTransaction([System.Data.IsolationLevel]::ReadCommitted)
        try {
            $cmd = $conn.CreateCommand()
            $cmd.Transaction = $tran
            $cmd.CommandTimeout = $TimeoutSeconds
            $cmd.CommandText = $Sql
            $table = New-Object System.Data.DataTable
            $reader = $cmd.ExecuteReader()
            try { $table.Load($reader) } finally { $reader.Dispose() }
        }
        finally { $tran.Rollback() }
    }
    finally { $conn.Dispose() }
    @{ Table = $table; RowCount = $table.Rows.Count }
}

function Get-HKEmbeddedQuery {
    # Returns the expanded value of the top-level $Query string in a repo script, with $PackageSource substituted.
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$PackageSource)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
    $as = @(Get-HKTopLevelAssignment -Ast $ast -VariableName 'Query')
    if ($as.Count -ne 1) { throw "Expected one top-level `$Query assignment, found $($as.Count)." }
    $expr = $as[0].Right.Expression
    if ($expr -isnot [System.Management.Automation.Language.ExpandableStringExpressionAst]) { throw '$Query is not an expandable string.' }
    $vars = @($expr.NestedExpressions | ForEach-Object { $_.Extent.Text } | Sort-Object -Unique)
    if (@($vars | Where-Object { $_ -ne '$PackageSource' }).Count) { throw "Unexpected variables in query: $($vars -join ', ')" }
    $expr.Value.Replace('$PackageSource', $PackageSource)
}

#endregion

#region Static lint (PSScriptAnalyzer substitute) ------------------------------

function Get-HKLintFindings {
    <#
        AST rules approximating the PSScriptAnalyzer rules relevant to these scripts plus
        housekeeping-specific safety rules. Severity: Warning (fails the test) or Information.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tok, [ref]$err)
    $f = New-Object System.Collections.ArrayList
    function Add-F($Severity, $Rule, $Line, $Text) { [void]$f.Add([pscustomobject]@{ Severity = $Severity; Rule = $Rule; Line = $Line; Text = $Text }) }

    $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
    $destructive = @($cmds | Where-Object { $_.GetCommandName() -match '^(Remove-|Clear-|cmd(\.exe)?$|Start-Process$)' })
    $hasShouldProcess = $ast.ParamBlock -and ($ast.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' -and $_.Extent.Text -match 'SupportsShouldProcess' })
    if ($destructive.Count -and -not $hasShouldProcess) {
        Add-F 'Warning' 'HK-DestructiveWithoutShouldProcess' $destructive[0].Extent.StartLineNumber "Destructive commands ($((@($destructive | ForEach-Object { $_.GetCommandName() }) | Sort-Object -Unique) -join ', ')) without [CmdletBinding(SupportsShouldProcess)] / -WhatIf (PSUseShouldProcessForStateChangingFunctions)."
    }
    if (-not $ast.ParamBlock -and ($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Value -match '^(\\\\|[A-Za-z]:\\)' }, $true)).Count) {
        $s = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Value -match '^(\\\\|[A-Za-z]:\\)' }, $true) | Select-Object -First 1
        Add-F 'Information' 'HK-HardcodedInput' $s.Extent.StartLineNumber "Hardcoded path '$($s.Value)' and no param() block; inputs must be edited in the script."
    }
    foreach ($c in $cmds | Where-Object { $_.GetCommandName() -eq 'Remove-Item' }) {
        if ($c.Extent.Text -notmatch '-LiteralPath') { Add-F 'Warning' 'HK-RemoveItemWithoutLiteralPath' $c.Extent.StartLineNumber 'Remove-Item -Path treats [ ] * ? as wildcards; use -LiteralPath.' }
    }
    foreach ($c in $cmds | Where-Object { $_.GetCommandName() -eq 'Start-Process' -and $_.Extent.Text -match '-ArgumentList' }) {
        # A single (pre-quoted) string is passed through verbatim; only argument arrays are joined unquoted.
        $argList = $null
        for ($i = 0; $i -lt $c.CommandElements.Count; $i++) {
            $e = $c.CommandElements[$i]
            if ($e -is [System.Management.Automation.Language.CommandParameterAst] -and 'ArgumentList' -like "$($e.ParameterName)*") {
                $argList = if ($e.Argument) { $e.Argument } elseif ($i + 1 -lt $c.CommandElements.Count) { $c.CommandElements[$i + 1] }
            }
        }
        $isSingleString = $argList -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $argList -is [System.Management.Automation.Language.ExpandableStringExpressionAst]
        if (-not $isSingleString) {
            Add-F 'Warning' 'HK-StartProcessUnquotedArgs' $c.Extent.StartLineNumber 'Start-Process (PS 5.1) joins -ArgumentList with spaces without quoting; paths with spaces/commas are split. Pass one pre-quoted string instead.'
        }
        if ($c.Extent.Text -notmatch '-PassThru') { Add-F 'Warning' 'HK-ExitCodeIgnored' $c.Extent.StartLineNumber 'Start-Process without -PassThru: exit code is never checked, failures are recorded as success.' }
    }
    foreach ($b in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.BinaryExpressionAst] -and $n.Operator -in 'Imatch', 'Match', 'Cmatch', 'Ilike', 'Like', 'Clike' -and $n.Right -isnot [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
        Add-F 'Warning' 'HK-UnanchoredPathMatch' $b.Extent.StartLineNumber "Path comparison '$($b.Extent.Text)' uses an unanchored/wildcard pattern built from a path (prefix, substring or [ ] wildcard false matches)."
    }
    foreach ($v in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq '?' }, $true)) {
        Add-F 'Warning' 'HK-NativeStatusViaDollarQuestion' $v.Extent.StartLineNumber 'Native command success checked with $? and failure text taken from $Error[0] (native failures do not populate $Error); use $LASTEXITCODE and capture stderr.'
    }
    foreach ($br in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.BreakStatementAst] }, $true)) {
        $p = $br.Parent; $inLoop = $false
        while ($p) { if ($p -is [System.Management.Automation.Language.LoopStatementAst] -or $p -is [System.Management.Automation.Language.SwitchStatementAst]) { $inLoop = $true; break }; if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { break }; $p = $p.Parent }
        if (-not $inLoop) { Add-F 'Warning' 'HK-BreakOutsideLoop' $br.Extent.StartLineNumber "'break' outside a loop: exits the caller's enclosing loop/script instead of just this script (use 'return'/'exit')." }
    }
    foreach ($c in $cmds) {
        $n = $c.GetCommandName()
        if ($n -in 'Where', 'Select', 'fl', '%', '?', 'ft') { Add-F 'Information' 'PSAvoidUsingCmdletAliases' $c.Extent.StartLineNumber "Alias '$n'." }
    }
    $wh = @($cmds | Where-Object { $_.GetCommandName() -eq 'Write-Host' })
    if ($wh.Count) { Add-F 'Information' 'PSAvoidUsingWriteHost' $wh[0].Extent.StartLineNumber "Write-Host used $($wh.Count) times; results are not pipeline output." }
    foreach ($r in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ReturnStatementAst] -and $n.Pipeline -and $n.Pipeline.Extent.Text -match '\|\s*(fl|Format-List)\s*$' }, $true)) {
        Add-F 'Information' 'HK-ReturnsFormatData' $r.Extent.StartLineNumber 'Returns Format-List output instead of objects; $Results is only available if the script is dot-sourced.'
    }
    @($f)
}

#endregion
