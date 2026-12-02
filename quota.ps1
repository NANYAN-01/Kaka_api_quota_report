# quota.ps1 - unified free-quota CLI across bailian / tencent / volcengine.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File quota.ps1 <command> [options]
#
# Commands:
#   list                 unified quota rows (default sort: state urgency, then remaining asc)
#   summary              one-screen answer: counts + totals + tightest models per channel
#   channels             read-only health check: CLI present? logged in?
#   help                 this text
#
# Options:
#   --channel <c>        tencent | volcengine | bailian | all   (default: all; alias: volc, qianwen)
#   --state <s>          claimable | active | exhausted | expired | unavailable (comma-separated)
#   --limit <n>          only the first n rows after sorting
#   --json               machine-readable JSON envelope on stdout
#   --offline            read the last live snapshot instead of hitting the APIs
#   --out <path>         write the payload to a UTF-8 file (no console decoding)
#
# Exit codes:
#   0  success
#   1  one or more channels failed (details in envelope.errors / stderr)
#   2  no data matched
#   3  usage or runtime error

$script:QuotaRoot = $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib\common.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_bailian.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_tencent.ps1')
. (Join-Path $PSScriptRoot 'lib\channel_volcengine.ps1')
Set-QuotaEncoding

$script:ChannelAliases = @{
    'all' = 'all'; 'tencent' = 'tencent'; 'tc' = 'tencent'; 'thcli' = 'tencent'
    'volcengine' = 'volcengine'; 'volc' = 'volcengine'; 'ark' = 'volcengine'
    'bailian' = 'bailian'; 'qianwen' = 'bailian'; 'qw' = 'bailian'
}
$script:AllChannels = @('bailian', 'tencent', 'volcengine')
$script:AllStates = @('claimable', 'active', 'exhausted', 'expired', 'unavailable')

$script:HelpText = @'
quota - unified free-quota CLI (bailian / tencent / volcengine)

USAGE
  powershell -ExecutionPolicy Bypass -File quota.ps1 <command> [options]

COMMANDS
  list        unified quota rows for the selected channel(s)
  summary     per-channel counts, totals and the tightest remaining models
  channels    health check: CLI installed, logged in or not (read-only)
  help        show this text

OPTIONS
  --channel <c>   tencent | volcengine | bailian | all   (default: all)
  --state <s>     claimable | active | exhausted | expired | unavailable
                  (comma-separated, e.g. --state claimable,active)
  --limit <n>     only the first n rows after sorting
  --json          print a JSON envelope instead of a table
  --offline       read report/quota_snapshot.json from the last live run
  --out <path>    write payload to a UTF-8 file (no BOM) instead of stdout;
                  stdout then prints only the file path. Use this from
                  PowerShell to avoid console-codepage mangling of CJK text.

EXIT CODES
  0 success   1 channel failure (see errors)   2 no data   3 usage/runtime error

EXAMPLES
  quota.ps1 list --channel tencent --json
  quota.ps1 summary
  quota.ps1 list --state claimable
  quota.ps1 channels --json
'@

# ---------------------------------------------------------------- arg parsing
$opts = @{ command = ''; channel = 'all'; state = ''; json = $false; offline = $false; limit = 0; out = '' }
$valueOpts = @{ 'channel' = 'channel'; 'c' = 'channel'; 'state' = 'state'; 's' = 'state'
                'limit' = 'limit'; 'out' = 'out'; 'o' = 'out' }

for ($i = 0; $i -lt $args.Count; $i++) {
    $a = [string]$args[$i]
    if ($a -eq '--json')    { $opts.json = $true; continue }
    if ($a -eq '--offline') { $opts.offline = $true; continue }
    if ($a -eq '--help' -or $a -eq '-h') { $opts.command = 'help'; continue }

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
    $channels = $script:AllChannels
} else {
    foreach ($part in ($opts.channel -split ',')) {
        $p = $part.Trim().ToLower()
        if (-not $p) { continue }
        if (-not $script:ChannelAliases.ContainsKey($p)) {
            Write-QuotaError "unknown channel '$p' (use tencent | volcengine | bailian | all)"
            exit 3
        }
        $c = $script:ChannelAliases[$p]
        if ($c -ne 'all' -and $channels -notcontains $c) { $channels += $c }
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

$script:SnapshotPath = Join-Path (Get-QuotaReportDir) 'quota_snapshot.json'

function Save-FetchedSnapshot([object[]]$NewRows, [string[]]$OkChannels) {
    # Snapshot merges per channel: a live run for --channel volcengine must not
    # wipe the cached bailian/tencent rows (otherwise --offline silently lies),
    # and a channel whose auth failed keeps its last-known-good rows too.
    try {
        $old = @()
        if (Test-Path $script:SnapshotPath) {
            try {
                $prev = (Get-Content -Path $script:SnapshotPath -Raw -Encoding UTF8) | ConvertFrom-Json
                $old  = @(@($prev.items) | Where-Object { $OkChannels -notcontains $_.channel })
            } catch { $old = @() }  # corrupt snapshot: rebuild from this run
        }
        $all = @($old) + @($NewRows)
        $covered = @($all | ForEach-Object { $_.channel } | Select-Object -Unique)
        $savedAt = @($OkChannels | Select-Object -Unique)
        $env = [pscustomobject][ordered]@{
            generated_at = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
            offline      = $false
            channels     = $covered
            refreshed    = $savedAt
            errors       = @()
            item_count   = $all.Count
            items        = @($all)
        }
        $env | ConvertTo-Json -Depth 8 | Set-Content -Path $script:SnapshotPath -Encoding UTF8
    } catch {
        Write-QuotaLog "snapshot save failed: $_"
    }
}

function Get-ChannelFetch {
    # Fetch all selected channels, collecting per-channel failures instead of
    # dying on the first one (agents get partial data + structured errors).
    # ok lists channels that succeeded, so the snapshot can refresh only those
    # and keep last-known-good rows for channels whose auth just expired.
    $rows = @()
    $errors = @()
    $ok = @()
    foreach ($c in $channels) {
        try {
            switch ($c) {
                'tencent'     { $rows += Get-TencentRows }
                'volcengine'  { $rows += Get-VolcengineRows }
                'bailian'     { $rows += Get-BailianRows }
            }
            $ok += $c
        } catch [QuotaChannelException] {
            $errors += [pscustomobject][ordered]@{
                channel = $c; stage = $_.Exception.Stage
                remedy = $_.Exception.Remedy; message = $_.Exception.Message
            }
            Write-QuotaLog "$c $($_.Exception.Stage) failed: $($_.Exception.Message)"
        } catch {
            $errors += [pscustomobject][ordered]@{
                channel = $c; stage = 'run'; remedy = ''
                message = "$_"
            }
            Write-QuotaLog "$c run failed: $_"
        }
    }
    return [pscustomobject]@{ rows = @($rows); errors = @($errors); ok = @($ok) }
}

function Select-QuotaRows([object[]]$Rows) {
    # Rows already only cover the fetched (selected) channels.
    $out = @($Rows)
    if ($states.Count -gt 0) {
        $out = @($out | Where-Object { $states -contains $_.state })
    }
    $out = Sort-QuotaRows $out
    if ($limit -gt 0 -and $out.Count -gt $limit) { $out = @($out | Select-Object -First $limit) }
    return , @($out)
}

function Get-LoadedRows {
    # Live fetch or snapshot read, returns rows + errors (+ offline flag).
    if ($opts.offline) {
        if (-not (Test-Path $script:SnapshotPath)) {
            Write-QuotaError "no snapshot yet ($script:SnapshotPath) - run once without --offline"
            exit 3
        }
        $snap = $null
        try { $snap = (Get-Content -Path $script:SnapshotPath -Raw -Encoding UTF8) | ConvertFrom-Json } catch {}
        if (-not $snap) {
            Write-QuotaError "snapshot is corrupt - run once without --offline to rebuild"
            exit 3
        }
        return [pscustomobject]@{ rows = @($snap.items); errors = @(); offline = $true }
    }
    $f = Get-ChannelFetch
    return [pscustomobject]@{ rows = $f.rows; errors = $f.errors; ok = $f.ok; offline = $false }
}

function New-Envelope([object[]]$Items, [object[]]$Errors, [bool]$Offline) {
    return [pscustomobject][ordered]@{
        generated_at = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        offline      = $Offline
        channels     = $channels
        filter       = [pscustomobject]@{ channel = $opts.channel; state = $(if ($states.Count) { $states } else { $null }); limit = $(if ($limit -gt 0) { $limit } else { $null }) }
        errors       = @($Errors)
        item_count   = @($Items).Count
        items        = @($Items)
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
        $dir = Split-Path -Parent $opts.out
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
        try {
            [System.IO.File]::WriteAllText($opts.out, $Text, (New-Object System.Text.UTF8Encoding($false)))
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

# ------------------------------------------------------------------ commands
switch ($opts.command) {

'list' {
    $f = Get-LoadedRows
    $items = Select-QuotaRows $f.rows
    $env = New-Envelope $items $f.errors $f.offline
    if ($opts.json) { $payload = ConvertTo-QuotaJson $env }
    elseif ($items.Count -gt 0) { $payload = Format-QuotaRows $items }
    else { $payload = "No quota rows matched (channel=$($opts.channel) state=$(if ($states.Count) { $states -join ',' } else { 'any'}))." }
    Write-QuotaPayload $payload
    Write-ErrorsToStderr $f.errors
    if (-not $f.offline -and $f.ok -and @($f.ok).Count -gt 0) { Save-FetchedSnapshot @($f.rows) -OkChannels @($f.ok) }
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
        generated_at = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        offline      = $f.offline
        channels     = $channels
        errors       = @($f.errors)
        summary      = @($byChannel)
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
            $lines += ''
        }
        $payload = $lines -join "`n"
    }
    Write-QuotaPayload $payload
    Write-ErrorsToStderr $f.errors
    $code = Get-ExitCode $f.errors $items.Count
    if (-not $f.offline -and $f.ok -and @($f.ok).Count -gt 0) { Save-FetchedSnapshot @($f.rows) -OkChannels @($f.ok) }
    Write-QuotaLog "summary channel=$($opts.channel) json=$($opts.json) exit=$code"
    exit $code
}

'channels' {
    $infos = @()
    foreach ($c in $channels) {
        $info = $null
        switch ($c) {
            'tencent'    { $info = Get-TencentAuthInfo }
            'volcengine' { $info = Test-VolcengineAuthInfo }
            'bailian'    { $info = Test-BailianAuthInfo }
        }
        $cliName = @{ tencent = 'thcli'; volcengine = 'arkcli'; bailian = 'qianwen' }[$c]
        $cliPath = (Get-Command $cliName -ErrorAction SilentlyContinue).Source
        $infos += [pscustomobject][ordered]@{
            channel = $c
            cli     = $cliName
            cli_path = $cliPath
            ok      = $info.ok
            detail  = $info.detail
            remedy  = $info.remedy
        }
    }
    $bad = @($infos | Where-Object { -not $_.ok }).Count
    if ($opts.json) {
        $payload = ConvertTo-QuotaJson ([pscustomobject][ordered]@{
            generated_at = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
            errors       = @()
            channels     = @($infos)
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

'help' {
    Write-Output $script:HelpText
    exit 0
}

default {
    Write-QuotaError "unknown command '$($opts.command)' (use: list | summary | channels | help)"
    exit 3
}
}
