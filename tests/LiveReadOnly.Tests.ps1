#requires -Version 5.1
# Read-only live tests against the CAS (SQL SELECTs in rolled-back transactions, directory enumeration,
# and - only with -IncludeLiveConfigMgr - Get-CM* cmdlets). Nothing here writes to ConfigMgr or a share.
. (Join-Path $PSScriptRoot 'HousekeepingTestHelpers.ps1')

$o = $global:HKOptions
$share = $o.PackageSourceShare.TrimEnd('\')

function Invoke-HKChildPowerShell {
    # Runs a script file in a separate Windows PowerShell process; returns output lines and exit code.
    param([Parameter(Mandatory)][string]$File, [string]$WorkingDirectory = $env:SystemRoot)
    if (-not (Test-Path -LiteralPath $script:HKWorkDir)) { [void](New-Item -ItemType Directory -Path $script:HKWorkDir) }
    $id = [guid]::NewGuid().ToString('N')
    $so = Join-Path $script:HKWorkDir "$id.out.txt"; $se = Join-Path $script:HKWorkDir "$id.err.txt"
    try {
        $p = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -WorkingDirectory $WorkingDirectory -NoNewWindow -Wait -PassThru `
            -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$File`"") `
            -RedirectStandardOutput $so -RedirectStandardError $se
        $out = @([IO.File]::ReadAllLines($so)) + @([IO.File]::ReadAllLines($se))
        @{ Output = @($out | Where-Object { $_ -ne '' }); ExitCode = $p.ExitCode }
    }
    finally { foreach ($f in $so, $se) { if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) } } }
}

Describe 'LiveReadOnly | Test-RetiredApplicationReport.ps1' {
    It 'existing self-test passes' {
        $r = Invoke-HKChildPowerShell -File (Get-HKScriptPath 'Test-RetiredApplicationReport.ps1') -WorkingDirectory (Get-HKRepoRoot)
        $text = $r.Output -join "`n"
        Set-HKMeta -Message ("Exit code $($r.ExitCode). " + $text)
        if ($r.ExitCode -ne 0 -or $text -notmatch 'Retired application report tests passed\.') { throw "Self-test failed (exit $($r.ExitCode)): $text" }
    }
}

Describe 'LiveReadOnly | Get-CMRetiredApplicationReport.ps1' {
    $script = Get-HKScriptPath 'Get-CMRetiredApplicationReport.ps1'

    It 'refuses to run outside a ConfigMgr site drive' {
        $r = Invoke-HKChildPowerShell -File $script -WorkingDirectory $env:SystemRoot
        $text = $r.Output -join "`n"
        Set-HKMeta -Message $text
        if ($r.ExitCode -eq 0 -or $text -notmatch 'site drive') { throw "Expected the site-drive guard to stop the script (exit $($r.ExitCode)): $text" }
    }

    $liveName = 'returns the retired applications from the CAS: drive, matching Retired Applications.sql'
    if (-not $o.IncludeLiveConfigMgr) {
        Set-HKSkipReason -Describe 'LiveReadOnly | Get-CMRetiredApplicationReport.ps1' -It $liveName -Reason 'Live Get-CM* access is opt-in (-IncludeLiveConfigMgr). Importing the ConfigurationManager module / Set-Location CAS: was denied in the agent session that built this suite.'
    }
    It $liveName -Skip:(-not $o.IncludeLiveConfigMgr) {
        $wrapper = Join-Path $script:HKWorkDir ('live-retired.{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        if (-not (Test-Path -LiteralPath $script:HKWorkDir)) { [void](New-Item -ItemType Directory -Path $script:HKWorkDir) }
        $text = @"
`$ErrorActionPreference = 'Stop'
Import-Module (`$env:SMS_ADMIN_UI_PATH.Replace('i386','ConfigurationManager.psd1'))
Set-Location '$($o.SiteCode):'
@(& '$($script.Replace("'", "''"))') | ConvertTo-Json -Compress -Depth 2
"@
        [IO.File]::WriteAllText($wrapper, $text, (New-Object System.Text.UTF8Encoding $true))
        try { $r = Invoke-HKChildPowerShell -File $wrapper }
        finally { [IO.File]::Delete($wrapper) }
        if ($r.ExitCode -ne 0) { throw "Report failed (exit $($r.ExitCode)): $($r.Output -join ' ')" }
        $json = ($r.Output -join '').Trim()
        $rows = @(if ($json) { $json | ConvertFrom-Json })
        $msg = "Report returned $($rows.Count) retired application(s)."
        if (-not $o.SkipSql) {
            $sql = [IO.File]::ReadAllText((Join-Path (Join-Path (Get-HKRepoRoot) 'SQL Queries') 'Retired Applications.sql'))
            $db = Invoke-HKReadOnlySql -Sql $sql
            $msg += " Retired Applications.sql returned $($db.RowCount)."
            Set-HKMeta -Message $msg -RowCount $rows.Count
            if ($db.RowCount -ne $rows.Count) { throw "Mismatch: $msg" }
        }
        else { Set-HKMeta -Message $msg -RowCount $rows.Count }
    }
}

$contentScripts = 'Delete-CMPackagesAndContentSource.ps1', 'Delete-CMDriverPackagesAndContentSource.ps1', 'Delete-CMApplicationsAndContentSource.ps1', 'Identify-OrphanedContentInConfigMgrPackageSource.ps1'
foreach ($name in $contentScripts) {
    $d = "LiveReadOnly | $name"
    Describe $d {
        $itName = "embedded content-source SELECT runs against $($o.Database) for $share"
        if ($o.SkipSql) { Set-HKSkipReason -Describe $d -It $itName -Reason 'SQL tests disabled (-SkipSql).' }
        It $itName -Skip:([bool]$o.SkipSql) {
            $q = Get-HKEmbeddedQuery -ScriptPath (Get-HKScriptPath $name) -PackageSource $share
            $r = Invoke-HKReadOnlySql -Sql $q
            $sources = @($r.Table.Rows | ForEach-Object { $_[0] })
            $empty = @($sources | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count
            Set-HKMeta -RowCount $r.RowCount -Message ("{0} content source row(s) under {1}; {2} empty. Sample: {3}" -f $r.RowCount, $share, $empty, (($sources | Select-Object -First 5) -join ' ; '))
        }
    }
}

Describe 'LiveReadOnly | Identify-OrphanedContentInConfigMgrPackageSource.ps1' {
    $itName = "identifies unreferenced folders under $share (depth $($o.OrphanScanDepth)); CSV redirected to tests\results"
    $skip = $null
    if ($o.SkipLiveFileSystem) { $skip = 'Live file-system scan disabled (-SkipLiveFileSystem).' }
    elseif ($o.SkipSql) { $skip = 'SQL tests disabled (-SkipSql).' }
    else {
        try { if (-not (Test-Path -LiteralPath $share -ErrorAction Stop)) { $skip = "Package source share $share is not reachable." } }
        catch { $skip = "Package source share $share cannot be read by $env:USERDOMAIN\$env:USERNAME`: $($_.Exception.Message)" }
    }
    if ($skip) { Set-HKSkipReason -Describe 'LiveReadOnly | Identify-OrphanedContentInConfigMgrPackageSource.ps1' -It $itName -Reason $skip }

    It $itName -Skip:([bool]$skip) {
        $outCsv = Join-Path $o.ResultsDir 'UnreferencedDirectories.csv'
        $global:HKLiveOutCsv = $outCsv
        Reset-HKMockState
        # Read-only stand-ins: real directory enumeration, the script's own SELECT run through the
        # rolled-back read-only helper, and Out-File redirected into tests\results.
        $mocks = @{
            'Get-ChildItem' = {
                [CmdletBinding()] param($Path, [switch]$Recurse, [switch]$Directory, $Depth)
                Add-HKCall 'Get-ChildItem' @{ Path = $Path; Depth = $Depth }
                Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $Path -Recurse:$Recurse -Directory:$Directory -Depth $Depth -ErrorAction Stop
            }
            'Get-SQLData'   = {
                param($Query)
                Add-HKCall 'Get-SQLData' @{ Query = $Query }
                $r = Invoke-HKReadOnlySql -Sql $Query
                return $r.Table
            }
            'Out-File'      = {
                [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject, [Parameter(Position = 0)]$FilePath, [switch]$Force)
                begin { $lines = New-Object System.Collections.ArrayList }
                process { if ($null -ne $InputObject) { [void]$lines.Add([string]$InputObject) } }
                end {
                    Add-HKCall 'Out-File' @{ FilePath = $FilePath; Lines = @($lines) }
                    [IO.File]::WriteAllLines($global:HKLiveOutCsv, [string[]]@($lines), (New-Object System.Text.UTF8Encoding $false))
                }
            }
        }
        $r = Invoke-HKMockedScript -ScriptPath (Get-HKScriptPath 'Identify-OrphanedContentInConfigMgrPackageSource.ps1') -Mocks $mocks -RemoveFunctions 'Get-SQLData' `
            -AssignmentOverrides ([ordered]@{ PackageSource = "'$($share.Replace("'", "''"))'"; SearchDepth = [string][int]$o.OrphanScanDepth }) `
            -CaptureVariables 'UnreferencedDirectories', 'ContentSourceDirectories', 'Results'
        if (@($global:HKGuardHits).Count) { throw "Blocked commands were reached: $($global:HKGuardHits -join ', ')" }
        if (@($r.HKErrors).Count) { throw "Script reported errors: $(@($r.HKErrors) -join ' | ')" }
        $out = @(Get-HKCalls 'Out-File')
        $unref = if ($out.Count) { @($out[0].Arguments.Lines) } else { @() }
        Set-HKMeta -RowCount $unref.Count -Message ("Scanned {0} folder(s); {1} content source row(s); {2} unreferenced folder(s) written to {3} (original target {4} not touched). Sample: {5}" -f @($r.ContentSourceDirectories).Count, @($r.Results).Count, $unref.Count, $outCsv, $(if ($out.Count) { $out[0].Arguments.FilePath } else { '<none>' }), (($unref | Select-Object -First 5) -join ' ; '))
        if (-not $out.Count) { throw 'The script did not produce its CSV output.' }
    }
}
