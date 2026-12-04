# channel_tencent.ps1 - Tencent Cloud TokenHub (thcli) quota rows.
# Contract: Get-TencentRows returns unified rows or throws QuotaChannelException.
#           Get-TencentAuthInfo returns read-only auth/CLI status.

function Test-TencentCli {
    return [bool](Get-Command 'thcli' -ErrorAction SilentlyContinue)
}

function Get-TencentAuthInfo {
    # definitive is always $true here: the answer comes from an exit code, not
    # from parsing a payload, so it can safely drive a "log in again" prompt.
    # (The interactive launcher additionally re-probes before popping a login
    # window, because `thcli auth status` can fail transiently.)
    if (-not (Test-TencentCli)) {
        # stage=fetch, not auth: a missing CLI is fixed by installing it, and
        # the launcher must not try to open a login window for it.
        return [pscustomobject]@{ ok = $false; definitive = $true; stage = 'fetch'
            detail = 'thcli not found in PATH'
            remedy = 'npm i -g tencent-tokenhub-cli' }
    }
    $r = Invoke-Native 'thcli' @('auth', 'status') -Channel 'tencent'
    if ($r.ExitCode -eq 0) {
        return [pscustomobject]@{ ok = $true; definitive = $true; stage = ''
            detail = 'logged in'; remedy = '' }
    }
    # Keep the CLI's own output as evidence: a bare "not logged in" hides
    # whether the credential really expired or the status call just could
    # not reach the server.
    $detail = 'credential expired or not logged in'
    $snippet = (("$($r.Error) $($r.Output)").Trim() -replace '\s+', ' ')
    if ($snippet.Length -gt 160) { $snippet = $snippet.Substring(0, 160) }
    if ($snippet) { $detail = "$detail ($snippet)" }
    return [pscustomobject]@{ ok = $false; definitive = $true; stage = 'auth'
        detail = $detail; remedy = 'thcli auth login' }
}

# Page through a thcli list command until all items are collected.
# Hard page cap: if the API ever ignores --offset, the old loop kept appending
# page 1 forever; better to fail loudly than to hang on a growing array.
$script:TencentMaxPages = 50

function Get-TencentPages([string[]]$BaseArgs, [string]$SetProperty) {
    $all = @()
    $offset = 0
    $pages = 0
    while ($true) {
        $pages++
        if ($pages -gt $script:TencentMaxPages) {
            throw [QuotaChannelException]::new('tencent', 'fetch', 'run: thcli doctor',
                "thcli $($BaseArgs -join ' ') did not finish after $($script:TencentMaxPages) pages (pagination not advancing?)")
        }
        $r = Invoke-Native 'thcli' ($BaseArgs + @('--json', '--limit', '100', '--offset', "$offset")) -Channel 'tencent'
        if ($r.ExitCode -ne 0) {
            throw [QuotaChannelException]::new('tencent', 'fetch', 'run: thcli doctor',
                "thcli $($BaseArgs -join ' ') exited $($r.ExitCode)")
        }
        $j = ConvertFrom-MixedJson $r.Output
        if (-not $j) {
            throw [QuotaChannelException]::new('tencent', 'parse', 'run: thcli doctor',
                'cannot parse thcli JSON output')
        }
        $page = @($j.$SetProperty)
        if ($page.Count -eq 0) { break }
        $all += $page
        $total = $j.TotalCount
        if ($total -and $all.Count -ge [int]$total) { break }
        if ($page.Count -lt 100) { break }
        $offset += 100
    }
    return , @($all)
}

function Get-TencentChargeQuota($Endpoint) {
    if (-not $Endpoint.ChargeDetail) { return $null }
    if ($Endpoint.ChargeDetail -is [string]) {
        try { return ($Endpoint.ChargeDetail | ConvertFrom-Json).FreeQuota } catch { return $null }
    }
    if ($Endpoint.ChargeDetail.PSObject.Properties['FreeQuota']) { return $Endpoint.ChargeDetail.FreeQuota }
    return $null
}

# Pure mapping: endpoints + models JSON -> unified rows (testable offline).
# State precedence is explicit: claimable (never claimed) > exhausted
# (FREE_QUOTA_EXHAUSTED) > unavailable (endpoint not ACTIVE) > active.
# "Exhausted" wins over "unavailable" because the spent quota explains why the
# endpoint was stopped; the row is still marked unavailable via its status text.
function ConvertTo-TencentRows([object[]]$Endpoints, [object[]]$Models, [string]$SyncedAt = '') {
    $unitById = @{}; $trialById = @{}; $metaById = @{}
    foreach ($m in @($Models)) {
        if (-not $m) { continue }
        $ids = @($m.ModelId) + @($m.ExtraModelIds)
        foreach ($id in $ids) {
            if (-not $id) { continue }
            if ($m.FreeTrialInfo -and -not $unitById.ContainsKey($id)) { $unitById[$id] = $m.FreeTrialInfo.Unit }
            if ($m.FreeTrialInfo -and -not $trialById.ContainsKey($id)) { $trialById[$id] = $m.FreeTrialInfo }
            if (-not $metaById.ContainsKey($id)) { $metaById[$id] = $m }
        }
    }

    $rows = @()
    foreach ($e in @($Endpoints)) {
        if (-not $e) { continue }
        $id = $e.ModelId
        $meta = $null
        if ($metaById.ContainsKey($id)) { $meta = $metaById[$id] }
        $name = $e.ModelName
        if (-not $name -and $meta) { $name = $meta.DisplayName }
        if (-not $name) { $name = $id }
        $vendor = ''
        if ($meta -and $meta.Brand) { $vendor = [string]$meta.Brand }
        $rawUnit = ''
        if ($unitById.ContainsKey($id)) { $rawUnit = [string]$unitById[$id] }

        $quota = Get-TencentChargeQuota $e

        if ($e.FreeTrialAvailable -and -not $e.FreeTrialClaimed) {
            $cap = $null
            if ($trialById.ContainsKey($id)) {
                $cap = [long]$trialById[$id].CapacitySize
                if (-not $rawUnit) { $rawUnit = [string]$trialById[$id].Unit }
            }
            $rows += New-QuotaRow -Channel 'tencent' -ModelId $id -DisplayName $name `
                -Vendor (Get-QuotaVendor $vendor $id) -State 'claimable' `
                -Unit (ConvertTo-QuotaUnit $rawUnit) -RawUnit $rawUnit `
                -Total $cap -Used $null -Remaining $null `
                -CallableId $id -SyncedAt $SyncedAt
            continue
        }

        if (-not $quota) { continue }  # no free tier on this endpoint

        $state = 'active'
        if ($e.StopReason -eq 'FREE_QUOTA_EXHAUSTED') { $state = 'exhausted' }
        elseif ($e.Status -ne 'ACTIVE') { $state = 'unavailable' }

        $total = [long]$quota.TotalQuota
        $used  = [long]$quota.UsedQuota
        $rows += New-QuotaRow -Channel 'tencent' -ModelId $id -DisplayName $name `
            -Vendor (Get-QuotaVendor $vendor $id) -State $state `
            -Unit (ConvertTo-QuotaUnit $rawUnit) -RawUnit $rawUnit `
            -Total $total -Used $used -Remaining ($total - $used) `
            -ExpireAt (ConvertTo-QuotaDate ([string]$quota.ExpireTime)) -ResetAt '' `
            -CallableId $id -SyncedAt $SyncedAt
    }
    return , @($rows)
}

function Get-TencentRows {
    # Fetch first, probe auth only when the fetch fails (same rule as bailian:
    # one child process on the happy path, precise staging on the sad one).
    try {
        $endpoints = Get-TencentPages @('endpoint', 'list') 'ModelEndpointSet'
        $models    = Get-TencentPages @('models', 'list')   'ModelSet'
    } catch [QuotaChannelException] {
        if ($_.Exception.Stage -ne 'fetch') { throw }
        $auth = Get-TencentAuthInfo
        if (-not $auth.ok -and ($auth.definitive -ne $false)) {
            throw [QuotaChannelException]::new('tencent', 'auth', $auth.remedy, $auth.detail)
        }
        throw
    }
    return ConvertTo-TencentRows $endpoints $models -SyncedAt ((Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'))
}
