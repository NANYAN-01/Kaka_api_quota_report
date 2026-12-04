# report.ps1 - output layer: JSON envelope, summary aggregation, tables, CSV
# projection and the shared payload writer.
# Sourced by quota.ps1 after snapshot.ps1.

# ---------------------------------------------------------------- envelope
function New-QuotaEnvelope {
    param(
        [object[]]$Items,
        [object[]]$Errors,
        [bool]$Offline,
        $View,
        [string[]]$Channels,
        $Filter,
        [int]$SchemaVersion = 0
    )
    if ($SchemaVersion -le 0) { $SchemaVersion = $script:QuotaSchemaVersion }
    return [pscustomobject][ordered]@{
        schema_version = $SchemaVersion
        generated_at   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        offline        = $Offline
        channels       = @($Channels)
        covered        = @($View.covered)
        missing        = @($View.missing)
        stale          = @($View.stale)
        channel_meta   = $View.meta
        filter         = $Filter
        errors         = @($Errors)
        item_count     = @($Items).Count
        items          = @($Items)
    }
}

# ------------------------------------------------------- summary aggregation
# Tightest = active rows with the smallest remaining *share*, not the smallest
# absolute number: units are not comparable (50 credits vs 500k tokens), and
# ranking by absolute remaining lists untouched 100% packs as "about to run out".
function Get-QuotaSummaryData {
    param(
        [object[]]$Items,
        [string[]]$Channels,
        [string[]]$States
    )
    $out = @()
    foreach ($c in $Channels) {
        $crows = @($Items | Where-Object { $_.channel -eq $c })
        $statesAgg = [ordered]@{}
        foreach ($s in $States) {
            $statesAgg[$s] = @($crows | Where-Object { $_.state -eq $s }).Count
        }

        # Quota sums per unit; rows whose platform never reported a unit land in
        # a labelled bucket instead of an unnamed one.
        $quotaUnits = @()
        foreach ($g in (@($crows | Where-Object { $null -ne $_.remaining }) | Group-Object unit)) {
            $label = [string]$g.Name
            if (-not $label) { $label = '(unknown)' }
            $t = ($g.Group | Measure-Object total -Sum).Sum
            $u = ($g.Group | Measure-Object used -Sum).Sum
            $r = ($g.Group | Measure-Object remaining -Sum).Sum
            $quotaUnits += [pscustomobject]@{
                unit = $label; total = [long]$t; used = [long]$u; remaining = [long]$r
            }
        }

        $tightest = @($crows |
            Where-Object { $_.state -eq 'active' -and $null -ne $_.remaining -and $null -ne $_.total -and [double]$_.total -gt 0 } |
            ForEach-Object {
                $pct = [math]::Round([double]$_.remaining / [double]$_.total * 100, 1)
                [pscustomobject]@{
                    model_id = $_.model_id; remaining = $_.remaining; total = $_.total
                    unit = $_.unit; remaining_pct = $pct
                }
            } |
            Sort-Object remaining_pct, remaining |
            Select-Object -First 3)

        $claimable = @($crows | Where-Object { $_.state -eq 'claimable' } | ForEach-Object { $_.model_id })
        $out += [pscustomobject][ordered]@{
            channel       = $c
            row_count     = $crows.Count
            states        = [pscustomobject]$statesAgg
            quota_by_unit = @($quotaUnits)
            claimable     = @($claimable)
            tightest      = @($tightest)
        }
    }
    return , @($out)
}

# --------------------------------------------------------------- formatting
function Format-QuotaRows([object[]]$Rows) {
    $view = $Rows | Select-Object `
        @{ n = 'CHANNEL';  e = { $_.channel } },
        @{ n = 'MODEL';    e = { $_.model_id } },
        @{ n = 'NAME';     e = { $_.display_name } },
        @{ n = 'STATE';    e = { $_.state } },
        @{ n = 'USED';     e = { $_.used } },
        @{ n = 'TOTAL';    e = { $_.total } },
        @{ n = 'REMAIN';   e = { $_.remaining } },
        @{ n = 'UNIT';     e = { $_.unit } },
        @{ n = 'EXPIRE';   e = { $_.expire_at } },
        @{ n = 'RESET';    e = { $_.reset_at } }
    return ($view | Format-Table -AutoSize | Out-String -Width 240).TrimEnd()
}

function Format-QuotaSummaryText {
    param([object[]]$Summary, $View, [string[]]$Channels)
    $lines = @()
    foreach ($s in $Summary) {
        $lines += "=== $($s.channel) ==="
        $lines += "  rows: $($s.row_count)   claimable: $($s.claimable.Count)   active: $($s.states.active)   exhausted: $($s.states.exhausted)   expired: $($s.states.expired)   unavailable: $($s.states.unavailable)"
        foreach ($u in $s.quota_by_unit) {
            $lines += "  quota[$($u.unit)]: used $($u.used) / total $($u.total) (remaining $($u.remaining))"
        }
        if ($s.claimable.Count -gt 0) { $lines += "  claimable: $($s.claimable -join ', ')" }
        if ($s.tightest.Count -gt 0) {
            $tt = ($s.tightest | ForEach-Object {
                "$($_.model_id) ($($_.remaining)/$($_.total) $($_.remaining_pct)% $($_.unit))"
            }) -join '; '
            $lines += "  tightest: $tt"
        }
        if (@($View.stale) -contains $s.channel) { $lines += '  WARNING: snapshot for this channel is stale' }
        $lines += ''
    }
    if (@($View.missing).Count -gt 0) { $lines += "missing channels: $($View.missing -join ', ')" }
    # CRLF, not LF: a lone LF moves the console cursor down without returning to
    # column 0, so blocks render glued together ("...images)=== tencent ===").
    return ($lines -join "`r`n")
}

# --------------------------------------------------------- CSV projection
function ConvertTo-QuotaCsvRows {
    param([object[]]$Items)
    $rows = @()
    foreach ($r in $Items) {
        $pct = $null
        if ($null -ne $r.total -and $r.total -gt 0 -and $null -ne $r.remaining) {
            $pct = [math]::Round([double]$r.remaining / [double]$r.total * 100, 1)
        }
        $rows += [pscustomobject][ordered]@{
            channel       = $r.channel
            model_id      = $r.model_id
            display_name  = $r.display_name
            vendor        = $r.vendor
            state         = $r.state
            unit          = $r.unit
            raw_unit      = $r.raw_unit
            total         = $r.total
            used          = $r.used
            remaining     = $r.remaining
            remaining_pct = $pct
            expire_at     = $r.expire_at
            reset_at      = $r.reset_at
            callable_id   = $r.callable_id
            synced_at     = $r.synced_at
        }
    }
    return , @($rows)
}

# ------------------------------------------------------------ payload output
# PowerShell consumers that pipe our stdout decode it with THEIR
# [Console]::OutputEncoding (often GBK) and mangle CJK / lose quotes.
# --out bypasses that path entirely: exact UTF-8 bytes on disk.
#
# Success is reported through -Ok [ref] instead of a return value: a returned
# $true would land in the caller's output stream, and `if (Write-QuotaPayload ...)`
# would then swallow the whole payload (that regression shipped once).
function Write-QuotaPayload {
    param([string]$Text, [string]$OutPath, [ref]$Ok)
    $Ok.Value = $true
    if (-not $OutPath) {
        Write-Output $Text
        return
    }
    try {
        Write-QuotaTextFile -Path $OutPath -Text $Text
    } catch {
        Write-QuotaError "cannot write --out file '$OutPath': $_"
        $Ok.Value = $false
        return
    }
    Write-Output (Resolve-Path -Path $OutPath).Path
}

# ------------------------------------------------------------------- help
function Get-QuotaHelpText {
    param(
        [object[]]$Registry,
        [string[]]$ChannelNames,
        [string[]]$States,
        [int]$StaleHours = 0
    )
    if ($StaleHours -le 0) { $StaleHours = Get-QuotaStaleHours }
    $lines = @()
    $lines += 'quota - unified free-quota CLI'
    $lines += ''
    $lines += 'USAGE'
    $lines += '  powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 <command> [options]'
    $lines += ''
    $lines += 'COMMANDS'
    $lines += '  list        unified quota rows for the selected channel(s)'
    $lines += '  summary     per-channel counts, totals and the tightest remaining models'
    $lines += '  channels    health check: CLI installed, logged in or not (read-only)'
    $lines += '  export      write the filtered rows to a CSV file (UTF-8 with BOM)'
    $lines += '  help        show this text'
    $lines += '  version     print CLI and schema version'
    $lines += ''
    $lines += 'CHANNELS'
    foreach ($ch in $Registry) {
        $aliases = ($ch.aliases | Where-Object { $_ -ne $ch.name }) -join ', '
        $lines += ("  {0,-11} {1,-32} CLI: {2}   aliases: {3}" -f $ch.name, $ch.label, $ch.cli, $aliases)
    }
    $lines += ''
    $lines += 'OPTIONS'
    $lines += '  --channel <c>   ' + ($ChannelNames -join ' | ') + ' | all   (default: all)'
    $lines += '  --state <s>     ' + ($States -join ' | ') + '   (comma-separated)'
    $lines += '  --limit <n>     only the first n rows after sorting (list/export only)'
    $lines += '  --json          print a JSON envelope instead of a table'
    $lines += '  --offline       read report/quota_snapshot.json from the last live run'
    $lines += '  --max-age <n>   serve the snapshot when every requested channel was fetched'
    $lines += '                  within the last n minutes; fetch live otherwise'
    $lines += '                  (list/summary/export only, not with --offline)'
    $lines += '  --out <path>    data commands: write payload to a UTF-8 (no BOM) file;'
    $lines += '                  export: CSV destination (default report/quota_export.csv, overwritten)'
    $lines += ''
    $lines += 'TUNING (environment)'
    $lines += '  QW_QUOTA_TIMEOUT_SEC   per-CLI hard timeout, default 180'
    $lines += "  QW_QUOTA_STALE_HOURS   snapshot staleness threshold, default $StaleHours"
    $lines += '  QW_QUOTA_MAX_AGE_MIN   default for --max-age (minutes); unset or 0 = always live'
    $lines += '  QW_QUOTA_PARALLEL      0 fetches channels sequentially; default fetches them'
    $lines += '                         concurrently, one runspace per channel'
    $lines += '  QW_QUOTA_REPORT_DIR    redirect report/ output (tests, portable copies)'
    $lines += ''
    $lines += 'SNAPSHOT'
    $lines += '  --offline honours --channel and reports per-channel age: envelope.stale[]'
    $lines += "  lists channels older than $StaleHours`h, envelope.missing[] lists requested"
    $lines += '  channels the snapshot has never seen.'
    $lines += ''
    $lines += 'EXIT CODES'
    $lines += '  0 success   1 channel failure (see errors)   2 no data   3 usage/runtime error'
    $lines += ''
    $lines += 'EXAMPLES'
    $lines += '  quota.ps1 list --channel tencent --json'
    $lines += '  quota.ps1 summary'
    $lines += '  quota.ps1 summary --max-age 10   (snapshot reuse when younger than 10 min)'
    $lines += '  quota.ps1 list --state claimable'
    $lines += '  quota.ps1 export --state active --out report\active.csv'
    $lines += '  quota.ps1 channels --json'
    return ($lines -join "`r`n")
}
