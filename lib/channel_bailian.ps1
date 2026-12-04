# channel_bailian.ps1 - Alibaba Bailian / QianWen (qianwen CLI) quota rows.
# Data source: qianwen models list --all --format json (free_tier.quota blocks).
# Contract: Get-BailianRows returns unified rows or throws QuotaChannelException.
#           Get-BailianAuthInfo returns read-only auth status.

function Get-BailianCliPath {
    $c = Get-Command 'qianwen' -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

# qianwen is an npm shim; Invoke-Native runs .ps1 shims in a child PowerShell
# (and prefers the faster .cmd twin when one sits next to it), so the CLI's
# helpers cannot leak into this session either way.
function Invoke-Qianwen([string[]]$CliArgs) {
    $path = Get-BailianCliPath
    if (-not $path) {
        throw [QuotaChannelException]::new('bailian', 'fetch',
            'install the qianwen CLI', 'qianwen not found in PATH')
    }
    return Invoke-Native $path $CliArgs -Channel 'bailian'
}

function Get-BailianAuthInfo {
    # definitive = the answer is trustworthy enough to tell the user to log in.
    # An unparsable auth payload is NOT definitive: telling someone to re-login
    # because a JSON blob was empty is worse than reporting a fetch failure.
    # stage feeds the channels JSON and the launcher's popup filter: only
    # stage=auth may open a login window.
    if (-not (Get-BailianCliPath)) {
        # stage=fetch, not auth: a missing CLI is fixed by installing it, and
        # the launcher must not try to open a login window for it.
        return [pscustomobject]@{ ok = $false; definitive = $true; stage = 'fetch'
            detail = 'qianwen not found in PATH'
            remedy = 'install the qianwen CLI' }
    }
    $r = Invoke-Qianwen @('auth', 'status', '--format', 'json')
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ ok = $false; definitive = $true; stage = 'auth'
            detail = 'not logged in'
            remedy = 'qianwen auth login' }
    }
    $j = ConvertFrom-MixedJson $r.Output
    if (-not $j) {
        return [pscustomobject]@{ ok = $false; definitive = $false; stage = 'fetch'
            detail = 'auth status returned no parsable JSON'
            remedy = 'qianwen auth status' }
    }
    if ($j.authenticated -eq $true -and $j.server_verified -eq $true) {
        return [pscustomobject]@{ ok = $true; definitive = $true; stage = ''
            detail = 'logged in and server-verified'; remedy = '' }
    }
    if ($j.authenticated -eq $true) {
        # The token exists locally; only the online re-verification failed.
        # That is usually a transient network blip - popping a login window
        # for a perfectly valid token is exactly the false prompt users see
        # as "logged in but asked to log in again".
        return [pscustomobject]@{ ok = $false; definitive = $false; stage = 'fetch'
            detail = 'local token present but server verification failed (transient?)'
            remedy = 're-run later: qianwen auth status' }
    }
    if ($null -eq $j.authenticated) {
        return [pscustomobject]@{ ok = $false; definitive = $false; stage = 'fetch'
            detail = 'auth status payload has no authenticated field'
            remedy = 'qianwen auth status' }
    }
    return [pscustomobject]@{ ok = $false; definitive = $true; stage = 'auth'
        detail = 'token invalid or unverified'
        remedy = 'qianwen auth login (the report script can auto re-login)' }
}

# Pure mapping: qianwen models JSON -> unified rows (testable without network).
# Bailian reports a quota RESET date, not an expiry date, so expire_at stays
# empty and resetDate lands in reset_at.
# An unknown status word maps to 'unavailable' instead of dropping the row:
# a platform-side rename must never make quota silently disappear from the
# report, and 'unavailable' already means "listed but not usable".
function ConvertTo-BailianRows($Json, [string]$SyncedAt = '') {
    $stateMap = @{ valid = 'active'; exhaust = 'exhausted'; expire = 'expired' }
    $rows = @()
    if (-not $Json) { return , @($rows) }
    foreach ($m in @($Json.models)) {
        if (-not $m -or -not $m.free_tier) { continue }
        $q = $m.free_tier.quota
        if (-not $q -or $null -eq $q.remaining -or -not $q.total) { continue }
        $status = [string]$q.status
        $state = 'unavailable'
        if ($stateMap.ContainsKey($status)) { $state = $stateMap[$status] }

        $total = [long]$q.total
        $rem   = [long]$q.remaining
        $name  = [string]$m.id
        if ($m.PSObject.Properties['display_name'] -and $m.display_name) { $name = [string]$m.display_name }

        $vendor = ''
        if ($m.PSObject.Properties['provider'] -and $m.provider) { $vendor = [string]$m.provider }

        $rawUnit = [string]$q.unit
        $rows += New-QuotaRow -Channel 'bailian' -ModelId ([string]$m.id) -DisplayName $name `
            -Vendor (Get-QuotaVendor $vendor ([string]$m.id)) -State $state `
            -Unit (ConvertTo-QuotaUnit $rawUnit) -RawUnit $rawUnit `
            -Total $total -Used ($total - $rem) -Remaining $rem `
            -ExpireAt '' -ResetAt (ConvertTo-QuotaDate ([string]$q.resetDate)) `
            -CallableId ([string]$m.id) -SyncedAt $SyncedAt
    }
    return , @($rows)
}

function Get-BailianRows {
    # Fetch first, classify only on failure: a healthy run costs ONE child
    # process, and the old auth probe is not in the happy path (it can also
    # fail transiently while `models list` still works).
    $r = Invoke-Qianwen @('models', 'list', '--all', '--format', 'json')
    if ($r.ExitCode -ne 0) {
        $auth = Get-BailianAuthInfo
        # Only a *definitive* "not authenticated" becomes an auth error; an
        # inconclusive probe keeps the fetch failure, so a transient hiccup
        # never tells the user to log in again.
        if (-not $auth.ok -and ($auth.definitive -ne $false)) {
            throw [QuotaChannelException]::new('bailian', 'auth', $auth.remedy, $auth.detail)
        }
        Write-QuotaLog "bailian: models list failed but auth probe was inconclusive ($($auth.detail))"
        throw [QuotaChannelException]::new('bailian', 'fetch', 'run: qianwen auth status',
            "qianwen models list exited $($r.ExitCode)")
    }
    $j = ConvertFrom-MixedJson $r.Output
    if (-not $j) {
        throw [QuotaChannelException]::new('bailian', 'parse', 'run: qianwen auth status',
            'cannot parse qianwen JSON output')
    }

    return ConvertTo-BailianRows $j -SyncedAt ((Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'))
}
