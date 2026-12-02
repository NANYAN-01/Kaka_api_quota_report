# quota.ps1 - unified free-quota CLI across bailian / tencent / volcengine.
# Help is generated from lib/registry.ps1, which is the only place that knows
# the channel list, aliases and CLI names.

$script:QuotaVersion = '2.0.1'
$script:SchemaVersion = 2
$script:QuotaRoot = $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib\common.ps1')
. (Join-Path $PSScriptRoot 'lib\normalize.ps1')
. (Join-Path $PSScriptRoot 'lib\registry.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_bailian.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_tencent.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_volcengine.ps1')
Set-QuotaEncoding

$script:AllChannels = Get-QuotaChannelNames
$script:AllStates = Get-QuotaStates
$script:StaleHours = 24

# ---------------------------------------------------------------- arg parsing
$opts = @{ command = ''; channel = 'all'; state = ''; json = $false; offline = $false
           limit = 0; out = ''; format = 'csv' }
$valueOpts = @{ 'channel' = 'channel'; 'c' = 'channel'; 'state' = 'state'; 's' = 'state'
                'limit' = 'limit'; 'out' = 'out'; 'o' = 'out'; 'format' = 'format' }

for ($i = 0; $i -lt $args.Count; $i++) {
    $a = [string]$args[$i]
    if ($a -eq '--json')    { $opts.json = $true; continue }
    if ($a -eq '--offline') { $opts.offline = $true; continue }
    if ($a -eq '--help' -or $a -eq '-h') { $opts.command = 'help'; continue }
    if ($a -eq '--version' -or $a -eq '-v') { $opts.command = 'version'; continue }

    $m = [regex]::Match($a, '^-{1,2}([A-Za-z][A-Za-z0-9-]*)(?:=(.*))?$')
    if ($m.Success -and $valueOpts.ContainsKey($m.Groups[1].Value.ToLower())) {
        $key = $valueOpts[$m.Groups[1].Value.ToLower()]
        if ($m.Groups[2].Success) {
            $val = $m.Groups[2].Value
        } else {
            if ($i + 1 -ge $args.Count) { Write-QuotaError "missing value for $a"; exit 3 }
            $val = [string]$args[++$i]
        }
        $opts[$key] = $val
        continue
    }
    if ($m.Success -and $m.Groups[1].Value.ToLower() -in @('json', 'offline')) {
        $opts[$m.Groups[1].Value.ToLower()] = $true; continue
    }
    if (-not $opts.command) { $opts.command = $a.ToLower() }
    else { Write-QuotaError "unexpected argument: $a (try 'help')"; exit 3 }
}

if (-not $opts.command) { $opts.command = 'help' }

# ------------------------------------------------------------- channel/state
$channels = @()
if ($opts.channel -eq 'all') {
    $channels = @($script:AllChannels)
} else {
    foreach ($part in ($opts.channel -split ',')) {
        $p = $part.Trim()
        if (-not $p) { continue }
        $entry = Resolve-QuotaChannelAlias $p
        if (-not $entry) {
            Write-QuotaError "unknown channel '$p' (use $($script:AllChannels -join ' | ') | all)"
            exit 3
        }
        if ($channels -notcontains $entry.name) { $channels += $entry.name }
    }
    if ($channels.Count -eq 0) { Write-QuotaError 'no channel selected'; exit 3 }
}

$states = @()
if ($opts.state) {
    foreach ($part in ($opts.state -split ',')) {
        $p = $part.Trim().ToLower()
        if (-not $p) { continue }
        if ($script:AllStates -notcontains $p) {
            Write-QuotaError "unknown state '$p' (use: $($script:AllStates -join ' | '))"
            exit 3
        }
        if ($states -notcontains $p) { $states += $p }
    }
}

$limit = 0
if ($opts.limit) {
    if (-not ([int]::TryParse($opts.limit, [ref]$limit)) -or $limit -lt 0) {
        Write-QuotaError "--limit expects a non-negative integer, got '$($opts.limit)'"
        exit 3
    }
}

# --limit only means something for per-row output; aggregating it into summary
# would silently report counts of a truncated slice.
if ($limit -gt 0 -and $opts.command -ne 'list' -and $opts.command -ne 'export') {
    Write-QuotaError "--limit is not supported by '$($opts.command)' (it aggregates all rows); use list or export"
    exit 3
}
if ($opts.command -eq 'export' -and $opts.json) {
    Write-QuotaError "--json is not supported by export (it writes a CSV file); drop --json"
    exit 3
}
if ($opts.command -eq 'export' -and $opts.format -ne 'csv') {
    Write-QuotaError "unsupported export format '$($opts.format)' (only csv is available)"
    exit 3
}

$script:SnapshotPath = Join-Path (Get-QuotaReportDir) 'quota_snapshot.json'

# --------------------------------------------------------------- snapshot I/O
function Get-QuotaChannelEntries([string[]]$Names) {
    $out = @()
    foreach ($n in $Names) {
        $e = Resolve-QuotaChannelAlias $n
        if ($e) { $out += $e }
    }
    return , @($out)
}

function Get-QuotaAgeHours([string]$Iso) {
    if (-not $Iso) { return [double]::MaxValue }
    try {
        $dt = [DateTimeOffset]::Parse($Iso, [Globalization.CultureInfo]::InvariantCulture)
        $h = ([DateTimeOffset]::UtcNow - $dt.ToUniversalTime()).TotalHours
        if ($h -lt 0) { return 0 }
        return $h
    } catch { return [double]::MaxValue }
}

function Read-QuotaSnapshot {
    # Supports snapshot schema 1 (no channel_meta) and 2. Schema 1 timestamps
    # are approximated with generated_at, which is the best information it has.
    $snap = $null
    try { $snap = (Get-Content -Path $script:SnapshotPath -Raw -Encoding UTF8) | ConvertFrom-Json } catch {}
    if (-not $snap) { return $null }

    $meta = @{}
    if ($snap.PSObject.Properties['channel_meta'] -and $snap.channel_meta) {
        foreach ($p in $snap.channel_meta.PSObject.Properties) {
            $meta[$p.Name] = @{
                fetched_at = [string]$p.Value.fetched_at
                rows       = $p.Value.rows
            }
        }
    }
    # Older runs could nest a whole channel's rows as one item (a bug that
    # serialized arrays into the snapshot); flatten one level defensively.
    $items = @()
    foreach ($it in @($snap.items)) {
        if ($it -is [System.Array]) { $items += @($it) } else { $items += $it }
    }
    foreach ($it in $items) {
        if (-not $it.channel) { continue }
        [void](ConvertTo-CurrentQuotaRow $it)
        if (-not $meta.ContainsKey($it.channel)) {
            $meta[$it.channel] = @{ fetched_at = [string]$snap.generated_at; rows = $null }
        }
    }
    return [pscustomobject]@{ items = $items; meta = $meta; generated_at = [string]$snap.generated_at }
}

function Save-FetchedSnapshot([object[]]$NewRows, [string[]]$OkChannels) {
    # Snapshot merges per channel: a live run for --channel volcengine must not
    # wipe the cached bailian/tencent rows (otherwise --offline silently lies),
    # and a channel whose auth failed keeps its last-known-good rows too.
    try {
        $oldRows = @()
        $oldMeta = @{}
        $prev = Read-QuotaSnapshot
        if ($prev) {
            $oldRows = @($prev.items | Where-Object { $OkChannels -notcontains $_.channel })
            foreach ($k in $prev.meta.Keys) {
                if ($OkChannels -notcontains $k) { $oldMeta[$k] = $prev.meta[$k] }
            }
        }
        $all = @($oldRows) + @($NewRows)

        $now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        $metaOut = [ordered]@{}
        foreach ($k in $oldMeta.Keys) {
            $metaOut[$k] = [pscustomobject][ordered]@{
                fetched_at = $oldMeta[$k].fetched_at
                rows       = $oldMeta[$k].rows
            }
        }
        foreach ($c in @($OkChannels | Select-Object -Unique)) {
            $metaOut[$c] = [pscustomobject][ordered]@{
                fetched_at = $now
                rows       = @($NewRows | Where-Object { $_.channel -eq $c }).Count
            }
        }

        $covered = @($all | ForEach-Object { $_.channel } | Select-Object -Unique)
        $env = [pscustomobject][ordered]@{
            schema_version = $script:SchemaVersion
            generated_at   = $now
            offline        = $false
            channels       = $covered
            refreshed      = @($OkChannels | Select-Object -Unique)
            channel_meta   = [pscustomobject]$metaOut
            errors         = @()
            item_count     = $all.Count
            items          = @($all)
        }
        Write-QuotaTextFile -Path $script:SnapshotPath -Text ($env | ConvertTo-Json -Depth 8)
    } catch {
        Write-QuotaLog "snapshot save failed: $_"
    }
}

function Get-SnapshotChannelView([object[]]$Items, $Meta, [string[]]$Requested) {
    # covered = requested channels present in the snapshot; stale = covered
    # channels whose data is older than $script:StaleHours.
    $covered = @()
    $metaOut = [ordered]@{}
    $stale = @()
    foreach ($c in $Requested) {
        $rows = @($Items | Where-Object { $_.channel -eq $c })
        if ($rows.Count -eq 0 -and -not ($Meta.ContainsKey($c))) { continue }
        if ($rows.Count -eq 0) { continue }
        $covered += $c
        $fetchedAt = ''
        $rowCount = $rows.Count
        if ($Meta.ContainsKey($c)) {
            $fetchedAt = [string]$Meta[$c].fetched_at
            if ($null -ne $Meta[$c].rows) { $rowCount = $Meta[$c].rows }
        }
        $age = Get-QuotaAgeHours $fetchedAt
        $isStale = ($age -gt $script:StaleHours)
        if ($isStale) { $stale += $c }
        $metaOut[$c] = [pscustomobject][ordered]@{
            fetched_at = $fetchedAt
            rows       = $rowCount
            age_hours  = $(if ($age -eq [double]::MaxValue) { $null } else { [math]::Round($age, 1) })
            stale      = $isStale
        }
    }
    $missing = @($Requested | Where-Object { $covered -notcontains $_ })
    return [pscustomobject]@{ covered = @($covered); missing = @($missing); stale = @($stale); meta = [pscustomobject]$metaOut }
}

# ------------------------------------------------------------------- fetching
function Get-ChannelFetch {
    # Fetch all selected channels, collecting per-channel failures instead of
    # dying on the first one (agents get partial data + structured errors).
    $rows = @()
    $errors = @()
    $ok = @()
    foreach ($ch in (Get-QuotaChannelEntries $channels)) {
        try {
            $rows += & $ch.rows
            $ok += $ch.name
        } catch [QuotaChannelException] {
            $errors += [pscustomobject][ordered]@{
                channel = $ch.name; stage = $_.Exception.Stage
                remedy = $_.Exception.Remedy; message = $_.Exception.Message
            }
            Write-QuotaLog "$($ch.name) $($_.Exception.Stage) failed: $($_.Exception.Message)"
        } catch {
            $errors += [pscustomobject][ordered]@{
                channel = $ch.name; stage = 'run'; remedy = ''
                message = "$_"
            }
            Write-QuotaLog "$($ch.name) run failed: $_"
        }
    }
    $view = [pscustomobject]@{ covered = @($ok); missing = @(); stale = @(); meta = [pscustomobject]@{} }
    $metaOut = [ordered]@{}
    $now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    foreach ($c in $ok) {
        $metaOut[$c] = [pscustomobject][ordered]@{
            fetched_at = $now
            rows       = @($rows | Where-Object { $_.channel -eq $c }).Count
            age_hours  = 0
            stale      = $false
        }
    }
    $view.meta = [pscustomobject]$metaOut
    $view.missing = @($channels | Where-Object { $ok -notcontains $_ })
    return [pscustomobject]@{ rows = @($rows); errors = @($errors); ok = @($ok); view = $view }
}

function Select-QuotaRows([object[]]$Rows) {
    # Channel filtering happens here for BOTH live and snapshot rows: --offline
    # used to return every cached channel regardless of --channel.
    $out = @($Rows | Where-Object { $channels -contains $_.channel })
    if ($states.Count -gt 0) {
        $out = @($out | Where-Object { $states -contains $_.state })
    }
    $out = Sort-QuotaRows $out
    if ($limit -gt 0 -and $out.Count -gt $limit) { $out = @($out | Select-Object -First $limit) }
    return , @($out)
}

function Get-LoadedRows {
    # Live fetch or snapshot read, returns rows + errors + coverage view.
    if ($opts.offline) {
        if (-not (Test-Path $script:SnapshotPath)) {
            Write-QuotaError "no snapshot yet ($script:SnapshotPath) - run once without --offline"
            exit 3
        }
        $snap = Read-QuotaSnapshot
        if (-not $snap) {
            Write-QuotaError "snapshot is corrupt - run once without --offline to rebuild"
            exit 3
        }
        $view = Get-SnapshotChannelView $snap.items $snap.meta $channels
        return [pscustomobject]@{ rows = @($snap.items); errors = @(); offline = $true; ok = @(); view = $view }
    }
    $f = Get-ChannelFetch
    return [pscustomobject]@{ rows = $f.rows; errors = $f.errors; ok = $f.ok; offline = $false; view = $f.view }
}

function New-Envelope([object[]]$Items, [object[]]$Errors, [bool]$Offline, $View) {
    return [pscustomobject][ordered]@{
        schema_version = $script:SchemaVersion
        generated_at   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        offline        = $Offline
        channels       = @($channels)
        covered        = @($View.covered)
        missing        = @($View.missing)
        stale          = @($View.stale)
        channel_meta   = $View.meta
        filter         = [pscustomobject]@{ channel = $opts.channel; state = $(if ($states.Count) { $states } else { $null }); limit = $(if ($limit -gt 0) { $limit } else { $null }) }
        errors         = @($Errors)
        item_count     = @($Items).Count
        items          = @($Items)
    }
}

function Get-ExitCode([object[]]$Errors, [int]$ItemCount) {
    if (@($Errors).Count -gt 0) { return 1 }
    if ($ItemCount -eq 0) { return 2 }
    return 0
}

function Write-QuotaPayload([string]$Text) {
    # PowerShell consumers that pipe our stdout decode it with THEIR
    # [Console]::OutputEncoding (often GBK) and mangle CJK / lose quotes.
    # --out bypasses that path entirely: exact UTF-8 bytes on disk.
    if ($opts.out) {
        try {
            Write-QuotaTextFile -Path $opts.out -Text $Text
        } catch {
            Write-QuotaError "cannot write --out file '$($opts.out)': $_"
            exit 3
        }
        Write-Output (Resolve-Path -Path $opts.out).Path
        return
    }
    Write-Output $Text
}

function Write-ErrorsToStderr([object[]]$Errors) {
    foreach ($e in $Errors) {
        $remedy = ''
        if ($e.remedy) { $remedy = " | remedy: $($e.remedy)" }
        Write-QuotaError "$($e.channel) [$($e.stage)]: $($e.message)$remedy"
    }
}

# ----------------------------------------------------------------------- help
function Get-QuotaHelpText {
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
    foreach ($ch in (Get-QuotaChannelRegistry)) {
        $aliases = ($ch.aliases | Where-Object { $_ -ne $ch.name }) -join ', '
        $lines += ("  {0,-11} {1,-32} CLI: {2}   aliases: {3}" -f $ch.name, $ch.label, $ch.cli, $aliases)
    }
    $lines += ''
    $lines += 'OPTIONS'
    $lines += '  --channel <c>   ' + ($script:AllChannels -join ' | ') + ' | all   (default: all)'
    $lines += '  --state <s>     ' + ($script:AllStates -join ' | ') + '   (comma-separated)'
    $lines += '  --limit <n>     only the first n rows after sorting (list/export only)'
    $lines += '  --json          print a JSON envelope instead of a table'
    $lines += '  --offline       read report/quota_snapshot.json from the last live run'
    $lines += '  --out <path>    data commands: write payload to a UTF-8 (no BOM) file;'
    $lines += '                  export: CSV destination (default report/quota_export.csv, overwritten)'
    $lines += '  --format <f>    export format; only csv is supported'
    $lines += ''
    $lines += 'SNAPSHOT'
    $lines += '  --offline honours --channel and reports per-channel age: envelope.stale[]'
    $lines += "  lists channels older than $($script:StaleHours)h, envelope.missing[] lists requested"
    $lines += '  channels the snapshot has never seen.'
    $lines += ''
    $lines += 'EXIT CODES'
    $lines += '  0 success   1 channel failure (see errors)   2 no data   3 usage/runtime error'
    $lines += ''
    $lines += 'EXAMPLES'
    $lines += '  quota.ps1 list --channel tencent --json'
    $lines += '  quota.ps1 summary'
    $lines += '  quota.ps1 list --state claimable'
    $lines += '  quota.ps1 export --state active --out report\active.csv'
    $lines += '  quota.ps1 channels --json'
    return ($lines -join "`n")
}

# ------------------------------------------------------------------- commands
switch ($opts.command) {

'list' {
    $f = Get-LoadedRows
    $items = Select-QuotaRows $f.rows
    $env = New-Envelope $items $f.errors $f.offline $f.view
    if ($opts.json) { $payload = ConvertTo-QuotaJson $env }
    elseif ($items.Count -gt 0) { $payload = Format-QuotaRows $items }
    else { $payload = "No quota rows matched (channel=$($opts.channel) state=$(if ($states.Count) { $states -join ',' } else { 'any'}))." }
    Write-QuotaPayload $payload
    Write-ErrorsToStderr $f.errors
    if (-not $f.offline -and @($f.ok).Count -gt 0) { Save-FetchedSnapshot @($f.rows) -OkChannels @($f.ok) }
    $code = Get-ExitCode $f.errors $items.Count
    Write-QuotaLog "list channel=$($opts.channel) json=$($opts.json) offline=$($f.offline) items=$($items.Count) errors=$(@($f.errors).Count) exit=$code"
    exit $code
}

'summary' {
    $f = Get-LoadedRows
    $items = Select-QuotaRows $f.rows
    $byChannel = @()
    foreach ($c in $channels) {
        $crows = @($items | Where-Object { $_.channel -eq $c })
        $statesAgg = [ordered]@{}
        foreach ($s in $script:AllStates) {
            $n = @($crows | Where-Object { $_.state -eq $s }).Count
            $statesAgg[$s] = $n
        }
        # quota sums per unit (claimable rows hold no consumed quota yet)
        $quotaUnits = @()
        foreach ($g in (@($crows | Where-Object { $null -ne $_.remaining }) | Group-Object unit)) {
            $t = ($g.Group | Measure-Object total -Sum).Sum
            $u = ($g.Group | Measure-Object used -Sum).Sum
            $r = ($g.Group | Measure-Object remaining -Sum).Sum
            $quotaUnits += [pscustomobject]@{ unit = $g.Name; total = [long]$t; used = [long]$u; remaining = [long]$r }
        }
        $tightest = @($crows | Where-Object { $_.state -eq 'active' -and $null -ne $_.remaining } |
            Sort-Object remaining | Select-Object -First 3 |
            ForEach-Object {
                $pct = 0
                if ($_.total -gt 0) { $pct = [math]::Round($_.remaining / $_.total * 100, 1) }
                [pscustomobject]@{ model_id = $_.model_id; remaining = $_.remaining; total = $_.total; unit = $_.unit; remaining_pct = $pct }
            })
        $claimable = @($crows | Where-Object { $_.state -eq 'claimable' } | ForEach-Object { $_.model_id })
        $byChannel += [pscustomobject][ordered]@{
            channel        = $c
            row_count      = $crows.Count
            states         = [pscustomobject]$statesAgg
            quota_by_unit  = @($quotaUnits)
            claimable      = @($claimable)
            tightest       = @($tightest)
        }
    }
    $env = [pscustomobject][ordered]@{
        schema_version = $script:SchemaVersion
        generated_at   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        offline        = $f.offline
        channels       = @($channels)
        covered        = @($f.view.covered)
        missing        = @($f.view.missing)
        stale          = @($f.view.stale)
        channel_meta   = $f.view.meta
        errors         = @($f.errors)
        summary        = @($byChannel)
    }
    if ($opts.json) { $payload = ConvertTo-QuotaJson $env }
    else {
        $lines = @()
        foreach ($s in $byChannel) {
            $lines += "=== $($s.channel) ==="
            $lines += "  rows: $($s.row_count)   claimable: $($s.claimable.Count)   active: $($s.states.active)   exhausted: $($s.states.exhausted)   expired: $($s.states.expired)   unavailable: $($s.states.unavailable)"
            foreach ($u in $s.quota_by_unit) {
                $lines += "  quota[$($u.unit)]: used $($u.used) / total $($u.total) (remaining $($u.remaining))"
            }
            if ($s.claimable.Count -gt 0) { $lines += "  claimable: $($s.claimable -join ', ')" }
            if ($s.tightest.Count -gt 0) {
                $tt = ($s.tightest | ForEach-Object { "$($_.model_id) ($($_.remaining)/$($_.total) $($_.remaining_pct)%)" }) -join '; '
                $lines += "  tightest: $tt"
            }
            if ($f.view.stale -contains $s.channel) { $lines += '  WARNING: snapshot for this channel is stale' }
            $lines += ''
        }
        if (@($f.view.missing).Count -gt 0) { $lines += "missing channels: $($f.view.missing -join ', ')" }
        $payload = $lines -join "`n"
    }
    Write-QuotaPayload $payload
    Write-ErrorsToStderr $f.errors
    $code = Get-ExitCode $f.errors $items.Count
    if (-not $f.offline -and @($f.ok).Count -gt 0) { Save-FetchedSnapshot @($f.rows) -OkChannels @($f.ok) }
    Write-QuotaLog "summary channel=$($opts.channel) json=$($opts.json) exit=$code"
    exit $code
}

'channels' {
    $infos = @()
    foreach ($ch in (Get-QuotaChannelEntries $channels)) {
        $info = & $ch.auth
        $cliPath = (Get-Command $ch.cli -ErrorAction SilentlyContinue).Source
        $infos += [pscustomobject][ordered]@{
            channel  = $ch.name
            cli      = $ch.cli
            cli_path = $cliPath
            ok       = $info.ok
            detail   = $info.detail
            remedy   = $info.remedy
        }
    }
    $bad = @($infos | Where-Object { -not $_.ok }).Count
    if ($opts.json) {
        $payload = ConvertTo-QuotaJson ([pscustomobject][ordered]@{
            schema_version = $script:SchemaVersion
            generated_at   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
            errors         = @()
            channels       = @($infos)
        })
    } else {
        $payload = ($infos | Select-Object @{ n = 'CHANNEL'; e = { $_.channel } }, @{ n = 'OK'; e = { $_.ok } },
            @{ n = 'DETAIL'; e = { $_.detail } }, @{ n = 'REMEDY'; e = { $_.remedy } } |
            Format-Table -AutoSize | Out-String -Width 240).TrimEnd()
    }
    Write-QuotaPayload $payload
    if ($bad -gt 0) { exit 1 }
    exit 0
}

'export' {
    $f = Get-LoadedRows
    $items = Select-QuotaRows $f.rows
    if ($items.Count -eq 0) {
        Write-QuotaError "no quota rows matched (channel=$($opts.channel))"
        Write-ErrorsToStderr $f.errors
        exit (Get-ExitCode $f.errors 0)
    }

    $rows = @()
    foreach ($r in $items) {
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

    $csvPath = $opts.out
    if (-not $csvPath) {
        # Single fixed report file: every run overwrites the previous report
        # instead of accumulating timestamped copies.
        $csvPath = Join-Path (Get-QuotaReportDir) 'quota_export.csv'
    }
    $csvPath = [System.IO.Path]::GetFullPath($csvPath)
    $dir = Split-Path -Parent $csvPath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $tmp = $csvPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $rows | Export-Csv -Path $tmp -NoTypeInformation -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $csvPath -Force
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        Write-QuotaError "cannot replace '$csvPath' (is it open in Excel?): $_"
        exit 3
    } catch {
        if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        Write-QuotaError "cannot write CSV '$csvPath': $_"
        exit 3
    }

    Write-Output $csvPath
    Write-ErrorsToStderr $f.errors
    if (-not $f.offline -and @($f.ok).Count -gt 0) { Save-FetchedSnapshot @($f.rows) -OkChannels @($f.ok) }
    $code = Get-ExitCode $f.errors $items.Count
    Write-QuotaLog "export channel=$($opts.channel) rows=$($items.Count) path=$csvPath errors=$(@($f.errors).Count) exit=$code"
    exit $code
}

'version' {
    Write-Output "quota $($script:QuotaVersion) (snapshot schema $($script:SchemaVersion))"
    exit 0
}

'help' {
    Write-QuotaPayload (Get-QuotaHelpText)
    exit 0
}

default {
    Write-QuotaError "unknown command '$($opts.command)' (use: list | summary | channels | export | help | version)"
    exit 3
}
}
