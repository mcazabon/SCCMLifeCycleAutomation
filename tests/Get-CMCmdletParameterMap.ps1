#requires -Version 5.1
<#
.SYNOPSIS
    Offline (no site connection) parameter map of ConfigMgr cmdlets.
.DESCRIPTION
    Loads AdminUI.PS.dll by reflection only to read [Cmdlet]/[Parameter]/[Alias]
    attributes. It does not import the ConfigurationManager module, create the
    site PSDrive, or contact the SMS Provider. Run it in a child process so the
    loaded assembly does not stay in the test session.
    Output: JSON object { "Verb-Noun": ["Param", "Alias", ...], ... }
#>
[CmdletBinding()]
param([string[]]$CmdletName)

$ErrorActionPreference = 'Stop'
if (-not $env:SMS_ADMIN_UI_PATH) { throw 'SMS_ADMIN_UI_PATH is not set; ConfigMgr console not installed.' }
$bin = Split-Path -Parent $env:SMS_ADMIN_UI_PATH
$asm = [Reflection.Assembly]::LoadFrom((Join-Path $bin 'AdminUI.PS.dll'))
try { $types = $asm.GetTypes() } catch [Reflection.ReflectionTypeLoadException] { $types = @($_.Exception.Types | Where-Object { $_ }) }

$map = [ordered]@{}
foreach ($t in $types) {
    $ca = $t.GetCustomAttributes([System.Management.Automation.CmdletAttribute], $false) | Select-Object -First 1
    if (-not $ca) { continue }
    $name = '{0}-{1}' -f $ca.VerbName, $ca.NounName
    if ($CmdletName -and $CmdletName -notcontains $name) { continue }
    $params = New-Object System.Collections.Generic.List[string]
    foreach ($p in $t.GetProperties()) {
        if (-not $p.GetCustomAttributes([System.Management.Automation.ParameterAttribute], $true)) { continue }
        $params.Add($p.Name)
        foreach ($a in $p.GetCustomAttributes([System.Management.Automation.AliasAttribute], $true)) {
            foreach ($n in $a.AliasNames) { $params.Add($n) }
        }
    }
    $map[$name] = @($params | Sort-Object -Unique)
}
$map | ConvertTo-Json -Depth 3 -Compress
