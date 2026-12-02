# thcli_quota_report.ps1
# Read-only free-quota report for Tencent Cloud TokenHub (thcli).
# Pulls all endpoints via `thcli endpoint list --json` and models via
# `thcli models list --json`, classifies them into three groups and
# writes one CSV report:
#   claimable      - free trial available but not claimed yet
#   active         - quota claimed and endpoint usable (ACTIVE)
#   claimed-offline- quota claimed but the model is pre-offline/offline
# If the credential expired, opens the thcli login page in the browser
# and waits for confirmation.
# NOTE: this script never claims anything - it only reads.
$ErrorActionPreference = 'Stop'

$outDir = Join-Path $PSScriptRoot 'report'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

$csvFile = Join-Path $outDir ("thcli_quota_report_{0}.csv" -f (Get-Date -Format 'yyyy-MM-dd'))
$logFile = Join-Path $outDir 'run.log'

function Write-Log([string]$msg) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content -Path $logFile -Value "[$ts] $msg" -Encoding UTF8 -ErrorAction SilentlyContinue
}

# Run thcli and return stdout lines. Throws on non-zero exit code.
function Invoke-Thcli([string[]]$CliArgs) {
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & thcli @CliArgs 2>$null
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldEap
    }
    if ($code -ne 0) { throw "thcli $($CliArgs -join ' ') exited with code $code" }
    return , @($out)
}

# Run a `thcli ... --json` command and parse the JSON object.
function Get-ThcliJson([string[]]$CliArgs) {
    $lines = Invoke-Thcli $CliArgs
    $raw = ($lines -join "`n").Trim()
    if (-not $raw) { throw "thcli $($CliArgs -join ' ') returned empty output" }
    return ($raw | ConvertFrom-Json)
}

# Exit code 0 means the credential is valid (per thcli contract).
function Test-ThcliAuth {
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & thcli auth status 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } finally {
        $ErrorActionPreference = $oldEap
    }
}

# Expired credential: run `thcli auth login` in a hidden background window,
# capture its output, extract the auth URL from the log and open it in the
# browser ourselves (belt and braces: the CLI's own auto-open may fail in a
# hidden window), then poll auth status until confirmed.
function Start-ThcliRelogin([int]$TimeoutSec = 240) {
    $loginLog = Join-Path $outDir 'auth_login.log'
    $errLog   = Join-Path $outDir 'auth_login.err.log'
    foreach ($f in @($loginLog, $errLog)) {
        if (Test-Path $f) { Remove-Item -Path $f -Force -ErrorAction SilentlyContinue }
    }

    Write-Log 'Credential invalid, starting background thcli auth login'
    Write-Host 'Login required: opening the auth page in your browser, please confirm...'
    Write-Host "(waiting up to ${TimeoutSec} seconds)"

    # Resolve the real .cmd shim explicitly: PATH holds thcli.ps1, thcli.cmd
    # and an extensionless sh script named `thcli` - plain 'thcli' is ambiguous.
    $thcliCmd = 'thcli.cmd'
    $cmd = Get-Command 'thcli.cmd' -ErrorAction SilentlyContinue
    if ($cmd) { $thcliCmd = $cmd.Source }

    try {
        $loginProc = Start-Process -FilePath 'cmd.exe' `
            -ArgumentList @('/c', $thcliCmd, 'auth', 'login') `
            -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $loginLog -RedirectStandardError $errLog
    } catch {
        Write-Log "Failed to start thcli auth login: $_"
        return $false
    }

    $openedUrl = $false
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3

        # First auth check (the CLI exits after a successful callback, so
        # check this before inspecting the process state).
        if (Test-ThcliAuth) {
            Write-Log 'Re-auth succeeded'
            return $true
        }

        # Fallback: pull the auth URL out of the captured output and open it.
        if (-not $openedUrl -and (Test-Path $loginLog)) {
            $txt = Get-Content -Path $loginLog -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($txt -and $txt -match 'https?://[^\s"''<>]+') {
                $url = $Matches[0] -replace '[.):,]+$', ''
                try {
                    Start-Process $url
                    $openedUrl = $true
                    Write-Log "Opened auth URL from login log"
                } catch {
                    Write-Log "Failed to open auth URL: $_"
                }
            }
        }

        # If the login process died without a successful auth, fail fast
        # instead of waiting out the full timeout, and show its output.
        if ($loginProc.HasExited) {
            Start-Sleep -Seconds 2
            if (Test-ThcliAuth) {
                Write-Log 'Re-auth succeeded'
                return $true
            }
            $tail = @()
            foreach ($f in @($errLog, $loginLog)) {
                if (Test-Path $f) {
                    $tail += Get-Content -Path $f -Tail 20 -Encoding UTF8 -ErrorAction SilentlyContinue
                }
            }
            Write-Log ("thcli auth login exited early (code " + $loginProc.ExitCode + "): " + ($tail -join ' | '))
            Write-Host 'Login process exited unexpectedly. Output was:'
            foreach ($line in $tail) { Write-Host "    $line" }
            Write-Host 'If an auth URL is shown above, open it manually in your browser.'
            return $false
        }
    }
    Write-Log "Re-auth timed out after ${TimeoutSec}s"
    return $false
}

# Page through a thcli list command until all items are collected.
function Get-ThcliAll([string[]]$CliArgs, [string]$SetProperty) {
    $all = @()
    $offset = 0
    while ($true) {
        $j = Get-ThcliJson ($CliArgs + @('--limit', '100', '--offset', "$offset"))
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

Write-Log 'Run started'

try {
    # Step 0: locate thcli and fix console encoding for JSON parsing.
    if (-not (Get-Command thcli -ErrorAction SilentlyContinue)) {
        Write-Host 'Error: thcli not found in PATH. Install it first: npm i -g tencent-tokenhub-cli'
        Write-Log 'Error: thcli not found in PATH'
        exit 3
    }
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

    # Step 1: credential check.
    if (-not (Test-ThcliAuth)) {
        Write-Log 'Credential invalid, starting re-auth'
        if (-not (Start-ThcliRelogin)) {
            Write-Host 'Error: login failed (not confirmed in browser or timed out)'
            Write-Log 'Error: re-auth failed'
            exit 1
        }
    }

    # Step 2: pull all endpoints and all models.
    $endpoints = Get-ThcliAll @('endpoint', 'list', '--json') 'ModelEndpointSet'
    $models    = Get-ThcliAll @('models', 'list', '--json')    'ModelSet'
    Write-Log "Fetched $($endpoints.Count) endpoints, $($models.Count) models"

    # Step 3: model-id -> unit / free-trial info lookup.
    $unitById = @{}
    $trialById = @{}
    foreach ($m in $models) {
        if ($m.FreeTrialInfo) {
            if (-not $unitById.ContainsKey($m.ModelId))     { $unitById[$m.ModelId] = $m.FreeTrialInfo.Unit }
            if (-not $trialById.ContainsKey($m.ModelId))    { $trialById[$m.ModelId] = $m.FreeTrialInfo }
        }
        foreach ($x in @($m.ExtraModelIds)) {
            if (-not $x) { continue }
            if (-not $unitById.ContainsKey($x) -and $m.FreeTrialInfo)  { $unitById[$x] = $m.FreeTrialInfo.Unit }
            if (-not $trialById.ContainsKey($x) -and $m.FreeTrialInfo) { $trialById[$x] = $m.FreeTrialInfo }
        }
    }

    # Step 4: classify endpoints.
    $rows = @()
    $claimableCount = 0; $activeCount = 0; $offlineCount = 0
    foreach ($e in $endpoints) {
        $unit = ''
        if ($unitById.ContainsKey($e.ModelId)) { $unit = $unitById[$e.ModelId] }

        $quota = $null
        if ($e.ChargeDetail) {
            try { $quota = ($e.ChargeDetail | ConvertFrom-Json).FreeQuota } catch {}
        }

        if ($e.FreeTrialAvailable -and -not $e.FreeTrialClaimed) {
            # Free trial exists but was never claimed.
            $cap = ''; $days = ''
            if ($trialById.ContainsKey($e.ModelId)) {
                $cap  = $trialById[$e.ModelId].CapacitySize
                $days = $trialById[$e.ModelId].ValidityDays
            }
            $rows += [pscustomobject]@{
                Category      = 'claimable'
                ModelID       = $e.ModelId
                ModelName     = $e.ModelName
                ModelStatus   = $e.ModelStatus
                EndpointStatus= $e.Status
                Used          = ''
                Total         = $cap
                Remaining     = ''
                Unit          = $unit
                ValidityDays  = $days
                ExpireDate    = ''
            }
            $claimableCount++
        } elseif ($quota) {
            $category = 'active'
            if ($e.Status -ne 'ACTIVE') { $category = 'claimed-offline' }
            $rows += [pscustomobject]@{
                Category      = $category
                ModelID       = $e.ModelId
                ModelName     = $e.ModelName
                ModelStatus   = $e.ModelStatus
                EndpointStatus= $e.Status
                Used          = [long]$quota.UsedQuota
                Total         = [long]$quota.TotalQuota
                Remaining     = [long]$quota.TotalQuota - [long]$quota.UsedQuota
                Unit          = $unit
                ValidityDays  = ''
                ExpireDate    = ([string]$quota.ExpireTime).Substring(0, 10)
            }
            if ($category -eq 'active') { $activeCount++ } else { $offlineCount++ }
        }
    }

    if ($rows.Count -eq 0) {
        Write-Host 'No free quota data found'
        Write-Log 'No free quota data found'
        exit 2
    }

    # Order: claimable by id, the rest by usage descending.
    $ordered = @()
    $ordered += @($rows | Where-Object { $_.Category -eq 'claimable' } | Sort-Object ModelID)
    $ordered += @($rows | Where-Object { $_.Category -eq 'active' }     | Sort-Object Used -Descending)
    $ordered += @($rows | Where-Object { $_.Category -eq 'claimed-offline' } | Sort-Object Used -Descending)

    # Step 5: write CSV (UTF-8 with BOM, Excel friendly).
    $csvPath = $csvFile
    try {
        $ordered | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
    } catch [System.IO.IOException] {
        $csvPath = $csvFile -replace '\.csv$', ('_{0}.csv' -f (Get-Date -Format 'HHmmss'))
        $ordered | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
    } catch [System.UnauthorizedAccessException] {
        $csvPath = $csvFile -replace '\.csv$', ('_{0}.csv' -f (Get-Date -Format 'HHmmss'))
        $ordered | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
    }

    # Step 6: console summary.
    $sumUsed = ($rows | Where-Object { $_.Category -ne 'claimable' } | Measure-Object Used -Sum).Sum
    $sumTotal = ($rows | Where-Object { $_.Category -ne 'claimable' } | Measure-Object Total -Sum).Sum
    if ($null -eq $sumUsed) { $sumUsed = 0 }
    if ($null -eq $sumTotal) { $sumTotal = 0 }

    Write-Host ''
    Write-Host ('=== TokenHub free quota report {0} ===' -f (Get-Date -Format 'yyyy-MM-dd'))
    Write-Host ''
    Write-Host ('[1] Claimable, not claimed yet : {0}' -f $claimableCount)
    foreach ($r in ($ordered | Where-Object { $_.Category -eq 'claimable' })) {
        $capInfo = ''
        if ($r.Total -ne '') { $capInfo = ('capacity {0} {1}, valid {2} days' -f $r.Total, $r.Unit, $r.ValidityDays) }
        Write-Host ('    {0,-42} {1}' -f $r.ModelID, $capInfo)
    }
    Write-Host ''
    Write-Host ('[2] Claimed and usable (ACTIVE): {0}' -f $activeCount)
    $top = @($ordered | Where-Object { $_.Category -eq 'active' } | Select-Object -First 15)
    foreach ($r in $top) {
        Write-Host ('    {0,-42} {1,10} / {2,-10} {3}  expires {4}' -f `
            $r.ModelID, $r.Used, $r.Total, $r.Unit, $r.ExpireDate)
    }
    if ($activeCount -gt $top.Count) { Write-Host ('    ... and {0} more, see CSV' -f ($activeCount - $top.Count)) }
    Write-Host ''
    Write-Host ('[3] Claimed but model offline  : {0}' -f $offlineCount)
    $off = @($ordered | Where-Object { $_.Category -eq 'claimed-offline' })
    if ($off.Count -gt 0) { Write-Host ('    ' + (($off | ForEach-Object { $_.ModelID }) -join ', ')) }
    Write-Host ''
    Write-Host ('Total usage: {0} / {1} (all claimed quotas)' -f $sumUsed, $sumTotal)
    Write-Host ('Report: {0}' -f $csvPath)

    Write-Log ("Done: claimable={0} active={1} offline={2} report={3}" -f `
        $claimableCount, $activeCount, $offlineCount, $csvPath)
    exit 0

} catch {
    Write-Host "Error: $_"
    Write-Log "Error: $_"
    exit 3
}
