# channel_volcengine.ps1 - Volcengine ARK (arkcli) quota rows.
# Data source: arkcli usage balance --type free-quota (per-model free packs),
#              arkcli models list (catalog join for callable model ids).

function Test-VolcengineCli {
    return [bool](Get-Command 'arkcli' -ErrorAction SilentlyContinue)
}

# Fetch one arkcli JSON payload and classify failures:
# auth (needs `arkcli auth login volc-sso`) vs fetch/parse.
function Get-VolcJson([string[]]$CliArgs) {
    if (-not (Test-VolcengineCli)) {
        throw [QuotaChannelException]::new('volcengine', 'fetch',
            'install arkcli (@volcengine/ark-cli)', 'arkcli not found in PATH')
    }
    $r = Invoke-Native 'arkcli' $CliArgs -Channel 'volcengine'
    # arkcli writes failures as JSON on stderr and successes on stdout.
    $j = ConvertFrom-MixedJson $r.Output
    if (-not $j) { $j = ConvertFrom-MixedJson $r.Error }
    if (-not $j) {
        $snippet = ($r.Output + $r.Error).Trim()
        if ($snippet.Length -gt 200) { $snippet = $snippet.Substring(0, 200) }
        if ($r.ExitCode -ne 0) {
            throw [QuotaChannelException]::new('volcengine', 'fetch', 'run: arkcli doctor',
                "arkcli $($CliArgs -join ' ') exited $($r.ExitCode): $snippet")
        }
        throw [QuotaChannelException]::new('volcengine', 'parse', 'run: arkcli doctor',
            "cannot parse arkcli JSON output: $snippet")
    }
    $hasErr = $j.PSObject.Properties['ok'] -and $j.ok -eq $false
    if ($hasErr) {
        $msg = [string]$j.error.message
        $stage = 'fetch'; $remedy = 'run: arkcli doctor'
        if ($msg -match 'auth login|refresh_token|STS|token|unauthorized|AuthFailure|credential|未登录|鉴权|登录') {
            $stage = 'auth'
            if ($msg -match 'volc-sso') { $remedy = 'arkcli auth login volc-sso' }
            else { $remedy = 'arkcli auth login volc-sso  (or the login command printed by arkcli)' }
        }
        throw [QuotaChannelException]::new('volcengine', $stage, $remedy, $msg)
    }
    return $j
}

function Get-VolcengineAuthInfo {
    if (-not (Test-VolcengineCli)) {
        # stage=fetch, not auth: a missing CLI is fixed by installing it, and
        # the launcher must not try to open a login window for it.
        return [pscustomobject]@{ ok = $false; detail = 'arkcli not found in PATH'
            remedy = 'install @volcengine/ark-cli'; stage = 'fetch' }
    }
    try {
        $null = Get-VolcJson @('usage', 'balance', '--type', 'free-quota', '--page-size', '1', '--format', 'json')
        return [pscustomobject]@{ ok = $true; detail = 'authenticated'; remedy = ''; stage = '' }
    } catch [QuotaChannelException] {
        return [pscustomobject]@{ ok = $false; detail = $_.Exception.Message
            remedy = $_.Exception.Remedy; stage = $_.Exception.Stage }
    } catch {
        return [pscustomobject]@{ ok = $false; detail = "$_"; remedy = 'run: arkcli doctor'; stage = 'fetch' }
    }
}

# Pure mapping: free-quota + catalog JSON -> unified rows (testable offline).
# Precedence: exhausted (remaining <= 0) > unavailable (state != Available) >
# active, so a stopped model with leftover quota is reported as unavailable.
function ConvertTo-VolcengineRows($Free, $Catalog, [string]$SyncedAt = '') {
    $callableByName = @{}
    foreach ($c in @($Catalog.items)) {
        if ($c -and $c.name -and $c.callable_model_id -and -not $callableByName.ContainsKey($c.name)) {
            $callableByName[$c.name] = $c.callable_model_id
        }
    }

    $items = @()
    if ($Free -and $Free.PSObject.Properties['items']) { $items = @($Free.items) }

    $rows = @()
    foreach ($it in $items) {
        if (-not $it) { continue }
        $packs = @()
        if ($it.PSObject.Properties['resource_packs'] -and $it.resource_packs) { $packs = @($it.resource_packs) }
        if ($packs.Count -eq 0 -and $it.PSObject.Properties['free_usage'] -and $it.free_usage) {
            $packs = @($it.free_usage)
        }
        if ($packs.Count -eq 0) { continue }  # no free pack on this model

        $total = 0L; $used = 0L; $rem = 0L; $sync = ''; $expire = ''
        foreach ($p in $packs) {
            if ($null -ne $p.total)     { $total += [long]$p.total }
            if ($null -ne $p.consumed)  { $used  += [long]$p.consumed }
            if ($null -ne $p.remaining) { $rem   += [long]$p.remaining }
            if ($p.sync_time)           { $sync  = [string]$p.sync_time }
            if ($p.PSObject.Properties['expire_time'] -and $p.expire_time) { $expire = [string]$p.expire_time }
        }

        $state = 'unavailable'
        if ($rem -le 0 -and $total -gt 0) { $state = 'exhausted' }
        elseif ($it.state -eq 'Available') { $state = 'active' }

        $name = [string]$it.model
        $callable = ''
        if ($callableByName.ContainsKey($name)) { $callable = $callableByName[$name] }

        $rows += New-QuotaRow -Channel 'volcengine' -ModelId $name `
            -DisplayName ([string]$it.display_name) `
            -Vendor (Get-QuotaVendor ([string]$it.vendor) $name) `
            -State $state -Unit 'tokens' -RawUnit 'tokens' `
            -Total $total -Used $used -Remaining $rem `
            -ExpireAt (ConvertTo-QuotaDate $expire) -ResetAt '' `
            -CallableId $callable -SyncedAt $sync
    }
    # synced_at falls back to fetch time when the API sent no per-pack sync time.
    foreach ($r in $rows) { if (-not $r.synced_at) { $r.synced_at = $SyncedAt } }
    return , @($rows)
}

function Get-VolcengineRows {
    $free = Get-VolcJson @('usage', 'balance', '--type', 'free-quota', '--page-all', '--format', 'json')

    # Catalog join is best-effort: callable ids are nice-to-have, not worth
    # failing the whole channel if `arkcli models list` hiccups.
    $catalog = $null
    try {
        $catalog = Get-VolcJson @('models', 'list', '--page-all', '--format', 'json')
    } catch {
        Write-QuotaLog "volcengine: models catalog join skipped: $_"
    }

    return ConvertTo-VolcengineRows $free $catalog -SyncedAt ((Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'))
}
