#requires -Version 5.1
# Executes every file in "SQL Queries\" against the site database. Each query must be a pure SELECT
# (checked first) and is run inside a transaction that is always rolled back.
. (Join-Path $PSScriptRoot 'HousekeepingTestHelpers.ps1')

$o = $global:HKOptions
$sqlDir = Join-Path (Get-HKRepoRoot) 'SQL Queries'

foreach ($file in Get-ChildItem -LiteralPath $sqlDir -Filter *.sql -File | Sort-Object Name) {
    $d = "SqlQuery | $($file.Name)"
    Describe $d {
        $sql = [IO.File]::ReadAllText($file.FullName)
        $roReason = Test-HKSqlIsReadOnly $sql

        It 'is a pure SELECT statement' {
            Set-HKMeta -Message ([string]$roReason)
            if ($roReason) { throw "Not a pure SELECT: $roReason" }
        }

        $execName = "executes against $($o.Database) on $($o.SqlServer)"
        $skip = $null
        if ($o.SkipSql) { $skip = 'SQL tests disabled (-SkipSql).' }
        elseif ($roReason) { $skip = "Not executed: query is not a pure SELECT ($roReason)." }
        if ($skip) { Set-HKSkipReason -Describe $d -It $execName -Reason $skip }
        It $execName -Skip:([bool]$skip) {
            try { $r = Invoke-HKReadOnlySql -Sql $sql }
            catch {
                $e = $_.Exception
                while ($e.InnerException -and $e -isnot [System.Data.SqlClient.SqlException]) { $e = $e.InnerException }
                Set-HKMeta -Message $e.Message
                throw $e.Message
            }
            $cols = @($r.Table.Columns | ForEach-Object ColumnName)
            $dupes = @($cols | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)
            $msg = "Columns: $($cols -join ', ')"
            if ($dupes.Count) { $msg += " | Duplicate column names: $($dupes -join ', ')" }
            Set-HKMeta -RowCount $r.RowCount -Message $msg
        }
    }
}
