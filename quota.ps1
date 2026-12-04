# quota.ps1 - unified free-quota CLI across bailian / tencent / volcengine.
# Entry point: argument parsing + command dispatch. Everything else lives in
# lib/: registry (channel metadata), snapshot (state), report (output),
# channel_* (fetch + pure row mapping).
#
# Help is generated from lib/registry.ps1, which is the only place that knows
# the channel list, aliases and CLI names.

$script:QuotaVersion = '2.2.0'
$script:QuotaRoot = $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib\common.ps1')
. (Join-Path $PSScriptRoot 'lib\normalize.ps1')
. (Join-Path $PSScriptRoot 'lib\registry.ps1')
. (Join-Path $PSScriptRoot 'lib\snapshot.ps1')
. (Join-Path $PSScriptRoot 'lib\report.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_bailian.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_tencent.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_volcengine.ps1')
Set-QuotaEncoding

$script:AllChannels = Get-QuotaChannelNames
$script:AllStates = Get-QuotaStates

# ---------------------------------------------------------------- arg parsing
$opts = @{ command = ''; channel = 'all'; state = ''; json = $false; offline = $false
           limit = 0; maxage = ''; out = '' }
$valueOpts = @{ 'channel' = 'channel'; 'c' = 'channel'; 'state' = 'state'; 's' = 'state'
                'limit' = 'limit'; 'max-age' = 'maxage'; 'out' = 'out'; 'o' = 'out' }
$flagOpts = @('json', 'offline')

for ($i = 0; $i -lt $args.Count; $i++) {
    $a = [string]$args[$i]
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
    if ($m.Success -and $flagOpts -contains $m.Groups[1].Value.ToLower()) {
        $key = $m.Groups[1].Value.ToLower()
        $flag = $true
        if ($m.Groups[2].Success) {
            $raw = $m.Groups[2].Value.ToLowerInvariant()
            if ($raw -eq 'false' -or $raw -eq '0' -or $raw -eq 'no') { $flag = $false }
        }
        $opts[$key] = $flag
        continue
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

# --max-age n: serve the snapshot instead of fetching live when every requested
# channel was fetched within the last n minutes. The default comes from
# QW_QUOTA_MAX_AGE_MIN; 0 (the default) means always fetch live.
$maxAgeMin = 0
$maxAgeExplicit = $false
if ($opts.maxage) {
    $maxAgeExplicit = $true
    if (-not ([int]::TryParse($opts.maxage, [ref]$maxAgeMin)) -or $maxAgeMin -lt 0) {
        Write-QuotaError "--max-age expects a non-negative integer (minutes), got '$($opts.maxage)'"
        exit 3
    }
} elseif ($env:QW_QUOTA_MAX_AGE_MIN) {
    $n = 0
    if ([int]::TryParse($env:QW_QUOTA_MAX_AGE_MIN, [ref]$n) -and $n -gt 0) { $maxAgeMin = $n }
}
if ($maxAgeExplicit) {
    if ($opts.offline) {
        Write-QuotaError "--max-age cannot be combined with --offline (that already reads the snapshot)"
        exit 3
    }
    if (@('list', 'summary', 'export') -notcontains $opts.command) {
        Write-QuotaError "--max-age is not supported by '$($opts.command)'; use list, summary or export"
        exit 3
    }
}

$script:SnapshotPath = Get-QuotaSnapshotPath

# --------------------------------------------------------------- helpers
function Get-QuotaChannelEntries([string[]]$Names) {
    $out = @()
    foreach ($n in $Names) {
        $e = Resolve-QuotaChannelAlias $n
        if ($e) { $out += $e }
    }
    return , @($out)
}

function Invoke-ChannelInline($Ch) {
    # Fetch one channel in the current session (sequential path, and fallback
    # when a runspace could not be started). Returns the same result shape as
    # the runspace wrapper: @{ channel; ok; rows; stage; remedy; message }.
    try {
        # Assign first, wrap second: the adapters return comma-wrapped arrays,
        # and @( & fn ) would nest the whole array into ONE element.
        $rws = & $Ch.rows
        return [pscustomobject]@{ channel = $Ch.name; ok = $true; rows = @($rws)
                                  stage = ''; remedy = ''; message = '' }
    } catch [QuotaChannelException] {
        return [pscustomobject]@{ channel = $Ch.name; ok = $false; rows = @()
            stage = $_.Exception.Stage; remedy = $_.Exception.Remedy
            message = $_.Exception.Message }
    } catch {
        return [pscustomobject]@{ channel = $Ch.name; ok = $false; rows = @()
            stage = 'run'; remedy = ''; message = "$_" }
    }
}

function New-QuotaFetchResult([object[]]$Results) {
    # Turn per-channel results (inline or runspace, any order) into rows +
    # errors + coverage view, collecting per-channel failures instead of dying
    # on the first one (agents get partial data + structured errors).
    $rows = @()
    $errors = @()
    $ok = @()
    foreach ($r in @($Results)) {
        if ($r.ok) {
            $rows += @($r.rows)
            $ok += [string]$r.channel
        } else {
            $errors += [pscustomobject][ordered]@{
                channel = [string]$r.channel; stage = [string]$r.stage
                remedy = [string]$r.remedy; message = [string]$r.message
            }
            Write-QuotaLog "$($r.channel) $($r.stage) failed: $($r.message)"
        }
    }
    $now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    $meta = @{}
    foreach ($c in $ok) {
        $meta[$c] = @{ fetched_at = $now; rows = @($rows | Where-Object { $_.channel -eq $c }).Count }
    }
    $view = New-QuotaChannelView -Items $rows -Meta $meta -Requested $channels
    return [pscustomobject]@{ rows = @($rows); errors = @($errors); ok = @($ok); view = $view }
}

function Get-ChannelFetch {
    # 2+ channels are fetched concurrently, one runspace each: wall time
    # becomes ~max(channels) instead of sum(channels). QW_QUOTA_PARALLEL=0
    # restores the old sequential loop; a channel whose runspace cannot start
    # falls back to an inline fetch, so no data is lost either way.
    # Get-QuotaChannelEntries returns a comma-wrapped array (unrolling-proof),
    # so enumerate it with foreach instead of @(): @() would keep the whole
    # array as ONE element and the dispatch below would see a single "channel"
    # whose name is all three.
    $entries = @()
    foreach ($e in (Get-QuotaChannelEntries $channels)) { $entries += $e }
    $inline = @()
    $results = @()
    if ($entries.Count -ge 2 -and (Get-QuotaParallelEnabled)) {
        $handles = @()
        foreach ($ch in $entries) {
            $h = $null
            try {
                $h = Start-QuotaRunspace -Root $script:QuotaRoot -FnName $ch.rows -ChannelName $ch.name
            } catch {
                Write-QuotaLog "$($ch.name): runspace start failed, fetching inline: $_"
                $h = $null
            }
            if ($h) { $handles += $h } else { $inline += $ch }
        }
        if ($handles.Count -gt 0) {
            # A channel can legitimately spend up to ~3 sequential CLI calls
            # (fetch + catalog/auth probe), each allowed the full per-call
            # timeout - the parallel budget must not be tighter than the
            # sequential mode's legitimate worst case, or slow networks would
            # fail in parallel and succeed with QW_QUOTA_PARALLEL=0.
            $budget = (Get-QuotaProcessTimeoutSec) * 3 + 60
            $results += @(Get-QuotaRunspaceResults -Handles $handles -TimeoutSec $budget)
        }
    } else {
        $inline = $entries
    }
    foreach ($ch in $inline) { $results += (Invoke-ChannelInline $ch) }
    return New-QuotaFetchResult $results
}

function Select-QuotaRows {
    # Channel filtering happens here for BOTH live and snapshot rows: --offline
    # used to return every cached channel regardless of --channel.
    param([object[]]$Rows, [string[]]$Channels, [string[]]$States, [int]$Limit = 0)
    $out = @($Rows | Where-Object { $Channels -contains $_.channel })
    if (@($States).Count -gt 0) {
        $out = @($out | Where-Object { $States -contains $_.state })
    }
    $out = Sort-QuotaRows $out
    if ($Limit -gt 0 -and $out.Count -gt $Limit) { $out = @($out | Select-Object -First $Limit) }
    return , @($out)
}

function Get-QuotaFreshSnapshotRows {
    # --max-age: serve the snapshot only when it covers EVERY requested channel
    # and each of them was fetched less than $maxAgeMin minutes ago. Anything
    # else returns $null and the caller fetches live.
    if (-not (Test-Path $script:SnapshotPath)) { return $null }
    $snap = Read-QuotaSnapshot $script:SnapshotPath
    if (-not $snap) { return $null }
    foreach ($c in $channels) {
        if (-not $snap.meta.ContainsKey($c)) { return $null }
        $ageMin = (Get-QuotaAgeHours ([string]$snap.meta[$c].fetched_at)) * 60
        if ($ageMin -ge $maxAgeMin) { return $null }
    }
    Write-QuotaLog "max-age cache hit: snapshot covers $($channels -join ',') within ${maxAgeMin}m"
    $view = New-QuotaChannelView -Items $snap.items -Meta $snap.meta -Requested $channels
    return [pscustomobject]@{ rows = @($snap.items); errors = @(); offline = $true; ok = @(); view = $view }
}

function Get-LoadedRows {
    # Live fetch, snapshot read or max-age cache hit; returns rows + errors +
    # coverage view.
    if ($opts.offline) {
        if (-not (Test-Path $script:SnapshotPath)) {
            Write-QuotaError "no snapshot yet ($script:SnapshotPath) - run once without --offline"
            exit 3
        }
        $snap = Read-QuotaSnapshot $script:SnapshotPath
        if (-not $snap) {
            Write-QuotaError "snapshot is corrupt - run once without --offline to rebuild"
            exit 3
        }
        $view = New-QuotaChannelView -Items $snap.items -Meta $snap.meta -Requested $channels
        return [pscustomobject]@{ rows = @($snap.items); errors = @(); offline = $true; ok = @(); view = $view }
    }
    if ($maxAgeMin -gt 0) {
        $cached = Get-QuotaFreshSnapshotRows
        if ($cached) { return $cached }
    }
    $f = Get-ChannelFetch
    return [pscustomobject]@{ rows = $f.rows; errors = $f.errors; ok = $f.ok; offline = $false; view = $f.view }
}

function Save-QuotaRunSnapshot($Fetch) {
    if ($Fetch.offline) { return }
    if (@($Fetch.ok).Count -eq 0) { return }
    Save-QuotaSnapshot -Path $script:SnapshotPath -NewRows @($Fetch.rows) -OkChannels @($Fetch.ok)
}

function Get-ExitCode([object[]]$Errors, [int]$ItemCount) {
    if (@($Errors).Count -gt 0) { return 1 }
    if ($ItemCount -eq 0) { return 2 }
    return 0
}

function Write-ErrorsToStderr([object[]]$Errors) {
    foreach ($e in $Errors) {
        $remedy = ''
        if ($e.remedy) { $remedy = " | remedy: $($e.remedy)" }
        Write-QuotaError "$($e.channel) [$($e.stage)]: $($e.message)$remedy"
    }
}

function Get-QuotaFilter {
    $stateOut = $null
    if ($states.Count -gt 0) { $stateOut = @($states) }
    $limitOut = $null
    if ($limit -gt 0) { $limitOut = $limit }
    $maxAgeOut = $null
    if ($maxAgeMin -gt 0) { $maxAgeOut = $maxAgeMin }
    return [pscustomobject][ordered]@{
        channel = $opts.channel; state = $stateOut; limit = $limitOut
        max_age_min = $maxAgeOut
    }
}

# ------------------------------------------------------------------- commands
switch ($opts.command) {

'list' {
    $f = Get-LoadedRows
    $items = Select-QuotaRows -Rows $f.rows -Channels $channels -States $states -Limit $limit
    $env = New-QuotaEnvelope -Items $items -Errors $f.errors -Offline $f.offline `
        -View $f.view -Channels $channels -Filter (Get-QuotaFilter)
    if ($opts.json) { $payload = ConvertTo-QuotaJson $env }
    elseif ($items.Count -gt 0) { $payload = Format-QuotaRows $items }
    else {
        $stateText = 'any'
        if ($states.Count) { $stateText = $states -join ',' }
        $payload = "No quota rows matched (channel=$($opts.channel) state=$stateText)."
    }
    $ok = $true
    Write-QuotaPayload -Text $payload -OutPath $opts.out -Ok ([ref]$ok)
    if (-not $ok) { exit 3 }
    Write-ErrorsToStderr $f.errors
    Save-QuotaRunSnapshot $f
    $code = Get-ExitCode $f.errors $items.Count
    Write-QuotaLog "list channel=$($opts.channel) json=$($opts.json) offline=$($f.offline) items=$($items.Count) errors=$(@($f.errors).Count) exit=$code"
    exit $code
}

'summary' {
    $f = Get-LoadedRows
    $items = Select-QuotaRows -Rows $f.rows -Channels $channels -States $states -Limit $limit
    $summary = Get-QuotaSummaryData -Items $items -Channels $channels -States $script:AllStates
    $env = [pscustomobject][ordered]@{
        schema_version = $script:QuotaSchemaVersion
        generated_at   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        offline        = $f.offline
        channels       = @($channels)
        covered        = @($f.view.covered)
        missing        = @($f.view.missing)
        stale          = @($f.view.stale)
        channel_meta   = $f.view.meta
        errors         = @($f.errors)
        summary        = @($summary)
    }
    if ($opts.json) { $payload = ConvertTo-QuotaJson $env }
    else { $payload = Format-QuotaSummaryText -Summary $summary -View $f.view -Channels $channels }
    $ok = $true
    Write-QuotaPayload -Text $payload -OutPath $opts.out -Ok ([ref]$ok)
    if (-not $ok) { exit 3 }
    Write-ErrorsToStderr $f.errors
    $code = Get-ExitCode $f.errors $items.Count
    Save-QuotaRunSnapshot $f
    Write-QuotaLog "summary channel=$($opts.channel) json=$($opts.json) exit=$code"
    exit $code
}

'channels' {
    # Health check. One broken channel must not hide the others: every auth
    # probe is contained, and failures are mirrored into errors[] so an agent
    # reading the exit-1 contract gets a cause, not an empty array.
    $infos = @()
    $errors = @()
    foreach ($ch in (Get-QuotaChannelEntries $channels)) {
        $info = $null
        try {
            $info = & $ch.auth
        } catch [QuotaChannelException] {
            $info = [pscustomobject]@{
                ok = $false; detail = $_.Exception.Message
                remedy = $_.Exception.Remedy; stage = $_.Exception.Stage
            }
        } catch {
            $info = [pscustomobject]@{
                ok = $false; detail = "$($_.Exception.Message)"
                remedy = (Get-QuotaLoginCommandText $ch); stage = 'auth'
            }
        }
        if (-not $info) {
            $info = [pscustomobject]@{ ok = $false; detail = 'no status returned'; remedy = ''; stage = 'auth' }
        }

        # stage stays '' for healthy channels (it describes failures only); a
        # broken probe defaults to 'auth' unless the adapter classified it
        # more precisely (fetch/parse/timeout).
        $stage = ''
        if ($info.ok -ne $true) {
            $stage = 'auth'
            if ($info.PSObject.Properties['stage'] -and $info.stage) { $stage = [string]$info.stage }
        }
        $cliPath = (Get-Command $ch.cli -ErrorAction SilentlyContinue).Source
        # stage is part of the JSON contract: the interactive launcher only
        # pops a login window for stage=auth, never for a transient fetch
        # failure that re-login would not fix.
        $infos += [pscustomobject][ordered]@{
            channel  = $ch.name
            cli      = $ch.cli
            cli_path = $cliPath
            ok       = ($info.ok -eq $true)
            detail   = $info.detail
            remedy   = $info.remedy
            stage    = $stage
        }
        if ($info.ok -ne $true) {
            $errors += [pscustomobject][ordered]@{
                channel = $ch.name; stage = $stage
                remedy = [string]$info.remedy; message = [string]$info.detail
            }
        }
    }
    $bad = @($infos | Where-Object { -not $_.ok }).Count
    if ($opts.json) {
        $payload = ConvertTo-QuotaJson ([pscustomobject][ordered]@{
            schema_version = $script:QuotaSchemaVersion
            generated_at   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
            errors         = @($errors)
            channels       = @($infos)
        })
    } else {
        $payload = ($infos | Select-Object @{ n = 'CHANNEL'; e = { $_.channel } }, @{ n = 'OK'; e = { $_.ok } },
            @{ n = 'DETAIL'; e = { $_.detail } }, @{ n = 'REMEDY'; e = { $_.remedy } } |
            Format-Table -AutoSize | Out-String -Width 240).TrimEnd()
    }
    $ok = $true
    Write-QuotaPayload -Text $payload -OutPath $opts.out -Ok ([ref]$ok)
    if (-not $ok) { exit 3 }
    Write-ErrorsToStderr $errors
    if ($bad -gt 0) { exit 1 }
    exit 0
}

'export' {
    $f = Get-LoadedRows
    $items = Select-QuotaRows -Rows $f.rows -Channels $channels -States $states -Limit $limit
    if ($items.Count -eq 0) {
        Write-QuotaError "no quota rows matched (channel=$($opts.channel))"
        Write-ErrorsToStderr $f.errors
        exit (Get-ExitCode $f.errors 0)
    }

    $rows = ConvertTo-QuotaCsvRows $items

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
    Save-QuotaRunSnapshot $f
    $code = Get-ExitCode $f.errors $items.Count
    Write-QuotaLog "export channel=$($opts.channel) rows=$($items.Count) path=$csvPath errors=$(@($f.errors).Count) exit=$code"
    exit $code
}

'version' {
    Write-Output "quota $($script:QuotaVersion) (snapshot schema $($script:QuotaSchemaVersion))"
    exit 0
}

'help' {
    $text = Get-QuotaHelpText -Registry (Get-QuotaChannelRegistry) -ChannelNames $script:AllChannels `
        -States $script:AllStates -StaleHours (Get-QuotaStaleHours)
    $ok = $true
    Write-QuotaPayload -Text $text -OutPath $opts.out -Ok ([ref]$ok)
    if (-not $ok) { exit 3 }
    exit 0
}

default {
    Write-QuotaError "unknown command '$($opts.command)' (use: list | summary | channels | export | help | version)"
    exit 3
}
}
