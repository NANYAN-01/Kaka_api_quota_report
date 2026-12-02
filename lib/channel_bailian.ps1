# channel_bailian.ps1 - Alibaba Bailian / QianWen (qianwen CLI) quota rows.
# Data source: qianwen models list --all --format json (free_tier.quota blocks).

function Get-BailianCliPath {
    $c = Get-Command 'qianwen' -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

# qianwen is a .ps1 shim; run it in a child PowerShell like the legacy
# report script does, so its helpers cannot leak into this session.
function Invoke-Qianwen([string[]]$CliArgs) {
    $path = Get-BailianCliPath
    if (-not $path) {
        throw [QuotaChannelException]::new('bailian', 'fetch',
            'install the qianwen CLI', 'qianwen not found in PATH')
    }
    if ($path -match '\.ps1$') {
        return Invoke-Native 'powershell' (@('-ExecutionPolicy', 'Bypass', '-File', $path) + $CliArgs)
    }
    return Invoke-Native $path $CliArgs
}

function Test-BailianAuthInfo {
    if (-not (Get-BailianCliPath)) {
        return [pscustomobject]@{ ok = $false; detail = 'qianwen not found in PATH'
            remedy = 'install the qianwen CLI' }
    }
    $r = Invoke-Qianwen @('auth', 'status', '--format', 'json')
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ ok = $false; detail = 'not logged in'; remedy = 'qianwen auth login' }
    }
    $j = ConvertFrom-MixedJson $r.Output
    if ($j -and $j.authenticated -eq $true -and $j.server_verified -eq $true) {
        return [pscustomobject]@{ ok = $true; detail = 'logged in and server-verified'; remedy = '' }
    }
    return [pscustomobject]@{ ok = $false; detail = 'token invalid or unverified'
        remedy = 'qianwen auth login (the report script can auto re-login)' }
}

function Get-BailianRows {
    $auth = Test-BailianAuthInfo
    if (-not $auth.ok) {
        throw [QuotaChannelException]::new('bailian', 'auth', $auth.remedy, $auth.detail)
    }

    $r = Invoke-Qianwen @('models', 'list', '--all', '--format', 'json')
    if ($r.ExitCode -ne 0) {
        throw [QuotaChannelException]::new('bailian', 'fetch', 'run: qianwen auth status',
            "qianwen models list exited $($r.ExitCode)")
    }
    $j = ConvertFrom-MixedJson $r.Output
    if (-not $j) {
        throw [QuotaChannelException]::new('bailian', 'parse', 'run: qianwen auth status',
            'cannot parse qianwen JSON output')
    }

    $synced = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    $stateMap = @{ valid = 'active'; exhaust = 'exhausted'; expire = 'expired' }

    $rows = @()
    foreach ($m in @($j.models)) {
        if (-not $m.free_tier) { continue }
        $q = $m.free_tier.quota
        if (-not $q -or $null -eq $q.remaining -or -not $q.total) { continue }
        $status = [string]$q.status
        if (-not $stateMap.ContainsKey($status)) { continue }
        $state = $stateMap[$status]

        $total = [long]$q.total
        $rem   = [long]$q.remaining
        $name  = [string]$m.id
        if ($m.PSObject.Properties['display_name'] -and $m.display_name) { $name = [string]$m.display_name }

        $expire = ''
        if ($q.resetDate) { $expire = ([string]$q.resetDate).Substring(0, 10) }

        $vendor = ''
        if ($m.PSObject.Properties['provider'] -and $m.provider) { $vendor = [string]$m.provider }

        $rows += New-QuotaRow -Channel 'bailian' -ModelId ([string]$m.id) -DisplayName $name `
            -Vendor $vendor -State $state -Unit ([string]$q.unit) `
            -Total $total -Used ($total - $rem) -Remaining $rem `
            -ExpireAt $expire -CallableId ([string]$m.id) -SyncedAt $synced
    }
    return , @($rows)
}
