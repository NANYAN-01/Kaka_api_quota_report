# run-interactive.ps1 - double-click friendly launcher used by run_quota.bat.
#
# Behaviour:
#   * no args  -> export: writes report\quota_export.csv and prints a recap.
#     A snapshot fetched within the last 5 minutes is served from cache, so
#     repeated double-clicks answer in ~1s (override QW_QUOTA_MAX_AGE_MIN,
#     set it to 0 to always fetch live).
#   * any args -> forwarded to quota.ps1 unchanged (no implicit cache)
#   * only when the run fails AND a channel still shows a genuine stage=auth
#     failure after a second probe does this wrapper open that channel's
#     interactive `auth login` window, then re-run. Transient network blips
#     print their remedy instead of popping a window for a valid credential.
#
# quota.ps1 itself stays read-only and agent-friendly: it only reports a
# remedy. This wrapper is the ONLY place that opens an interactive login
# window, so a double-click on an expired credential does not silently do
# nothing - but a valid credential never costs an extra round trip.
#
# The window auto-closes on success; failures pause with "Press Enter to
# close" (set QW_QUOTA_NO_PAUSE=1 to skip even that).

$ErrorActionPreference = 'Continue'
if (-not $script:QuotaRoot) { $script:QuotaRoot = Split-Path -Parent $PSScriptRoot }
. (Join-Path $script:QuotaRoot 'lib\common.ps1')
. (Join-Path $script:QuotaRoot 'lib\registry.ps1')
Set-QuotaEncoding

$cli = Join-Path $script:QuotaRoot 'quota.ps1'
# Full-path fallback: PATH-less sandboxes exist, and bare 'powershell' is
# exactly what fails to resolve there (seen in the wild, quota_cli.log).
$hostExe = (Get-Process -Id $PID).Path
if (-not $hostExe) { $hostExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }

$cmdArgs = @($args)
$isDefault = ($cmdArgs.Count -eq 0)
if ($isDefault) {
    $cmdArgs = @('export')
    # Default double-click: reuse a snapshot younger than 5 minutes. A failed
    # channel keeps its old fetched_at, so a login flow always re-fetches live.
    if (-not $env:QW_QUOTA_MAX_AGE_MIN) { $cmdArgs += @('--max-age', '5') }
}

# `--channel` is forwarded to the health check too (both --channel x and
# --channel=x are accepted), so a single-channel run only checks that channel.
$channelArgs = @()
for ($i = 0; $i -lt $cmdArgs.Count; $i++) {
    $a = [string]$cmdArgs[$i]
    if ($a -eq '--channel' -or $a -eq '-c') {
        if ($i + 1 -lt $cmdArgs.Count) { $channelArgs = @('--channel', [string]$cmdArgs[$i + 1]); $i++ }
    } elseif ($a -match '^--channel=(.+)$') {
        $channelArgs = @('--channel', $Matches[1])
    }
}

function Invoke-QuotaCli([string[]]$CliArgs, [string]$OutFile = '') {
    # Child-process run, used ONLY for the quiet health checks below (2>$null
    # swallows their stderr). Everything user-visible runs in-process.
    $a = @($CliArgs)
    if ($OutFile) { $a += @('--out', $OutFile) }
    & $hostExe -ExecutionPolicy Bypass -NoProfile -File $cli @a 2>$null | Out-Null
    return $LASTEXITCODE
}

function Invoke-QuotaInProc([string[]]$CliArgs) {
    # quota.ps1's `exit N` hands control back to the caller when invoked with
    # &, so the CLI runs in this process: one powershell.exe cold start less
    # per call (the double-click path used to stack up to four of them).
    $lines = @()
    $code = 1
    try {
        $lines = @(& $cli @CliArgs)
        $code = $LASTEXITCODE
    } catch {
        $lines = @("ERROR: $_")
    }
    return [pscustomobject]@{ Code = $code; Lines = $lines }
}

function Write-QuotaRunResult($Result) {
    foreach ($l in @($Result.Lines)) { Write-Output $l }
}

# ------------------------------------------------- 1. run the requested command
# The old launcher always ran `channels` first, which doubled the round trips
# even when every credential was fine. Now the command runs first.
$sw = [System.Diagnostics.Stopwatch]::StartNew()
if ($isDefault) { Write-Output 'Querying free quota ...' }
$run = Invoke-QuotaInProc $cmdArgs
Write-QuotaRunResult $run
$code = $run.Code
$sw.Stop()

if ($isDefault) {
    $csvPath = (@($run.Lines) | Where-Object { $_ }) -join ' '
    if ($csvPath) { Write-Output "CSV report: $csvPath" }
    Write-Output ("Finished in {0}s" -f [math]::Round($sw.Elapsed.TotalSeconds, 1))
}

# ------------------------------------- 2. only on failure, find the bad logins
$opened = @()
if ($code -eq 1) {
    $healthFile = Join-Path ([System.IO.Path]::GetTempPath()) ('quota_login_check_' + [guid]::NewGuid().ToString('N') + '.json')
    $health = $null
    try {
        [void](Invoke-QuotaCli (@('channels', '--json') + $channelArgs) $healthFile)
        if (Test-Path $healthFile) {
            $health = (Get-Content -LiteralPath $healthFile -Raw -Encoding UTF8) | ConvertFrom-Json
        }
    } catch {
        Write-QuotaLog "interactive: login health check failed: $_"
    }
    if (Test-Path $healthFile) { Remove-Item -LiteralPath $healthFile -Force -ErrorAction SilentlyContinue }

    if ($health) {
        $bad = @($health.channels | Where-Object { -not $_.ok })
        # Non-auth failures (CLI missing, network blip, timeout) are not fixed
        # by logging in: show the remedy instead of popping a window. Entries
        # without a stage field are treated as auth (pre-2.2 contract).
        $nonAuth = @($bad | Where-Object { $_.PSObject.Properties['stage'] -and [string]$_.stage -ne 'auth' })
        foreach ($c in $nonAuth) {
            Write-Output "  $($c.channel): $($c.detail) | remedy: $($c.remedy)"
        }
        $authBad = @($bad | Where-Object { -not $_.PSObject.Properties['stage'] -or [string]$_.stage -eq 'auth' })

        # `thcli/qianwen auth status` can fail transiently and self-heal
        # minutes later (AGENTS.md). Before telling the user their credential
        # expired, re-probe the suspects once - a valid token must never cost
        # a login window.
        if ($authBad.Count -gt 0) {
            Start-Sleep -Seconds 3
            $names = (@($authBad | ForEach-Object { [string]$_.channel }) -join ',')
            $reFile = Join-Path ([System.IO.Path]::GetTempPath()) ('quota_login_recheck_' + [guid]::NewGuid().ToString('N') + '.json')
            try {
                [void](Invoke-QuotaCli @('channels', '--json', '--channel', $names) $reFile)
                if (Test-Path $reFile) {
                    $re = (Get-Content -LiteralPath $reFile -Raw -Encoding UTF8) | ConvertFrom-Json
                    # Re-apply the stage filter: the second probe can come back
                    # as a NON-auth failure (e.g. qianwen now parses but its
                    # server verification blipped), and that must not pop a
                    # login window either.
                    $authBad = @($re.channels | Where-Object {
                        -not $_.ok -and (-not $_.PSObject.Properties['stage'] -or [string]$_.stage -eq 'auth')
                    })
                }
            } catch {
                Write-QuotaLog "interactive: login re-check failed: $_"
            }
            if (Test-Path $reFile) { Remove-Item -LiteralPath $reFile -Force -ErrorAction SilentlyContinue }
        }

        foreach ($c in $authBad) {
            $entry = Resolve-QuotaChannelAlias ([string]$c.channel)
            if (-not $entry) { continue }
            $loginArgs = @()
            if ($entry.PSObject.Properties['login']) { $loginArgs = @($entry.login) }
            if ($loginArgs.Count -eq 0) {
                Write-Output "  $($c.channel): $($c.remedy)"
                continue
            }
            try { $started = Start-QuotaLoginWindow $entry.cli $loginArgs } catch { $started = $false }
            if ($started) {
                $opened += $c.channel
                Write-Output "Opened login window for $($c.channel): $(Get-QuotaLoginCommandText $entry)"
            } else {
                Write-Output "Could not open a login window for $($c.channel): $($c.remedy)"
            }
        }
    }
}

# ------------------------------- 3. let the user sign in, then re-run once
if ($opened.Count -gt 0) {
    Write-Output ''
    Write-Output 'Finish signing in in the pop-up window(s), then come back here.'
    if (-not $env:QW_QUOTA_NO_PAUSE -and -not [Console]::IsInputRedirected) {
        [void](Read-Host 'Press Enter to re-check login')
    }
    $recheck = Invoke-QuotaInProc (@('channels') + $channelArgs)
    Write-QuotaRunResult $recheck
    Write-Output ''

    $run2 = Invoke-QuotaInProc $cmdArgs
    Write-QuotaRunResult $run2
    $code = $run2.Code
    if ($isDefault) {
        $csvPath = (@($run2.Lines) | Where-Object { $_ }) -join ' '
        if ($csvPath) { Write-Output "CSV report: $csvPath" }
    }
}

# ----------------------------- 4. one-screen recap from the fresh snapshot
if ($isDefault -and $code -ne 3) {
    $snap = Join-Path (Get-QuotaReportDir) 'quota_snapshot.json'
    if (Test-Path $snap) {
        Write-Output ''
        $recap = Invoke-QuotaInProc (@('summary', '--offline') + $channelArgs)
        Write-QuotaRunResult $recap
    }
}

# A double-click launches a console with an unredirected stdin. On success the
# window closes itself immediately (user request: valid credentials must not
# wait for Enter); the pause stays only for failures, so anything the user has
# to read or act on does not vanish.
if ($code -ne 0) {
    Write-Output "Exit code: $code"
    if (-not $env:QW_QUOTA_NO_PAUSE -and -not [Console]::IsInputRedirected) {
        [void](Read-Host 'Press Enter to close')
    }
}
exit $code
