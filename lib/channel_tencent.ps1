# channel_tencent.ps1 - Tencent Cloud TokenHub (thcli) quota rows.
# Contract: Get-TencentRows returns unified rows or throws QuotaChannelException.
#           Get-TencentChannelInfo returns read-only auth/CLI status.

function Test-TencentCli {
    return [bool](Get-Command 'thcli' -ErrorAction SilentlyContinue)
}

function Get-TencentAuthInfo {
    if (-not (Test-TencentCli)) {
        return [pscustomobject]@{ ok = $false; detail = 'thcli not found in PATH'
            remedy = 'npm i -g tencent-tokenhub-cli' }
    }
    $r = Invoke-Native 'thcli' @('auth', 'status')
    if ($r.ExitCode -eq 0) {
        return [pscustomobject]@{ ok = $true; detail = 'logged in'; remedy = '' }
    }
    return [pscustomobject]@{ ok = $false; detail = 'credential expired or not logged in'
        remedy = 'thcli auth login' }
}

# Page through a thcli list command until all items are collected.
function Get-TencentPages([string[]]$BaseArgs, [string]$SetProperty) {
    $all = @()
    $offset = 0
    while ($true) {
        $r = Invoke-Native 'thcli' ($BaseArgs + @('--json', '--limit', '100', '--offset', "$offset"))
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

function Get-TencentRows {
    $auth = Get-TencentAuthInfo
    if (-not $auth.ok) {
        throw [QuotaChannelException]::new('tencent', 'auth', $auth.remedy, $auth.detail)
    }

    $endpoints = Get-TencentPages @('endpoint', 'list') 'ModelEndpointSet'
    $models    = Get-TencentPages @('models', 'list')   'ModelSet'
    $synced    = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')

    # model id -> unit / free-trial / brand lookups (join against models list).
    $unitById = @{}; $trialById = @{}; $metaById = @{}
    foreach ($m in $models) {
        $ids = @($m.ModelId) + @($m.ExtraModelIds)
        foreach ($id in $ids) {
            if (-not $id) { continue }
            if ($m.FreeTrialInfo -and -not $unitById.ContainsKey($id)) { $unitById[$id] = $m.FreeTrialInfo.Unit }
            if ($m.FreeTrialInfo -and -not $trialById.ContainsKey($id)) { $trialById[$id] = $m.FreeTrialInfo }
            if (-not $metaById.ContainsKey($id)) { $metaById[$id] = $m }
        }
    }

    $rows = @()
    foreach ($e in $endpoints) {
        $id = $e.ModelId
        $meta = $null
        if ($metaById.ContainsKey($id)) { $meta = $metaById[$id] }
        $name = $e.ModelName
        if (-not $name -and $meta) { $name = $meta.DisplayName }
        if (-not $name) { $name = $id }
        $vendor = ''
        if ($meta -and $meta.Brand) { $vendor = $meta.Brand }
        $unit = ''
        if ($unitById.ContainsKey($id)) { $unit = $unitById[$id] }

        $quota = $null
        if ($e.ChargeDetail) {
            try { $quota = ($e.ChargeDetail | ConvertFrom-Json).FreeQuota } catch {}
        }

        if ($e.FreeTrialAvailable -and -not $e.FreeTrialClaimed) {
            # Free trial exists on a model that was never claimed.
            $cap = $null; $days = $null
            if ($trialById.ContainsKey($id)) {
                $cap  = [long]$trialById[$id].CapacitySize
                $days = $trialById[$id].ValidityDays
                if (-not $unit) { $unit = $trialById[$id].Unit }
            }
            $rows += New-QuotaRow -Channel 'tencent' -ModelId $id -DisplayName $name `
                -Vendor $vendor -State 'claimable' -Unit $unit `
                -Total $cap -Used $null -Remaining $null -SyncedAt $synced
            continue
        }

        if (-not $quota) { continue }  # no free tier on this endpoint

        $state = 'active'
        if ($e.StopReason -eq 'FREE_QUOTA_EXHAUSTED') { $state = 'exhausted' }
        elseif ($e.Status -ne 'ACTIVE') { $state = 'unavailable' }  # model pre-offline/offline

        $total = [long]$quota.TotalQuota
        $used  = [long]$quota.UsedQuota
        $expire = ''
        if ($quota.ExpireTime) { $expire = ([string]$quota.ExpireTime).Substring(0, 10) }

        $rows += New-QuotaRow -Channel 'tencent' -ModelId $id -DisplayName $name `
            -Vendor $vendor -State $state -Unit $unit `
            -Total $total -Used $used -Remaining ($total - $used) `
            -ExpireAt $expire -SyncedAt $synced
    }
    return , @($rows)
}
