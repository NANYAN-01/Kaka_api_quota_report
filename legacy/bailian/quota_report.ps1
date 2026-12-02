# quota_report.ps1
# Daily free-quota report for QianWen models.
# Pulls all models via qianwen CLI, keeps only models whose free-tier
# status is "valid" (same count as the official website), and writes a
# CSV report. If the token expired, opens the device-flow auth page
# automatically and waits for browser confirmation.
$ErrorActionPreference = 'Stop'

$outDir = Join-Path $PSScriptRoot 'report'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

$csvFile = Join-Path $outDir ("quota_report_{0}.csv" -f (Get-Date -Format 'yyyy-MM-dd'))
$logFile = Join-Path $outDir 'run.log'

function Write-Log([string]$msg) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content -Path $logFile -Value "[$ts] $msg" -Encoding UTF8 -ErrorAction SilentlyContinue
}

# Run the qianwen CLI and return its combined output as a string.
# Temporarily downgrades EAP so that stderr text written by the CLI
# (e.g. "Open the URL to authorize...") does not become a terminating
# error under $ErrorActionPreference = 'Stop'.
function Invoke-Qianwen([string[]]$qArgs) {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & powershell -ExecutionPolicy Bypass -File 'D:\npm-global\qianwen.ps1' @qArgs 2>&1 | Out-String
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

# End the script. On success, exit immediately (window closes at once).
# On failure, keep the console readable when double-clicked directly in
# Explorer; when launched by run_report.bat, the launcher handles pause.
function Complete-Run([int]$code) {
    if ($code -ne 0 -and $env:QUOTA_REPORT_LAUNCHER -ne 'bat') {
        Write-Host ''
        Write-Host "Exit code: $code"
        [void](Read-Host 'Press Enter to exit')
    }
    exit $code
}

# Check auth status: authenticated locally and verified by server.
function Test-AuthOk {
    try {
        $s = Invoke-Qianwen @('auth', 'status', '--format', 'json')
        $m = [regex]::Match($s, '\{[\s\S]*"authenticated"[\s\S]*\}')
        if (-not $m.Success) { return $false }
        $j = $m.Value | ConvertFrom-Json
        return ($j.authenticated -eq $true -and $j.server_verified -eq $true)
    } catch {
        Write-Log "Test-AuthOk exception: $($_.Exception.Message)"
        return $false
    }
}

# Auto re-login: device code -> open browser -> poll, up to 2 rounds.
function Start-Relogin {
    for ($round = 1; $round -le 2; $round++) {
        try {
            $s = Invoke-Qianwen @('auth', 'login', '--init-only', '--format', 'json')
        } catch {
            Write-Log "Round ${round}: init-only exception: $($_.Exception.Message)"
            continue
        }
        $m = [regex]::Match($s, '\{[\s\S]*"verification_url"[\s\S]*\}')
        if (-not $m.Success) {
            Write-Log "Round ${round}: no verification_url in CLI output: $($s.Substring(0, [Math]::Min(200, $s.Length)))"
            continue
        }
        try {
            $j = $m.Value | ConvertFrom-Json
            $url = $j.events[0].verification_url
        } catch {
            Write-Log "Round ${round}: JSON parse exception: $($_.Exception.Message)"
            continue
        }
        if (-not $url) {
            Write-Log "Round ${round}: verification_url is empty"
            continue
        }

        Write-Log "Round ${round}: auth page opened, please confirm in browser"
        try { Start-Process $url } catch { Write-Log "Warning: failed to open browser, visit manually: $url" }

        try { Invoke-Qianwen @('auth', 'login', '--complete', '--timeout', '240') | Out-Null } catch {}

        if (Test-AuthOk) {
            Write-Log 'Re-auth succeeded'
            return $true
        }
        Write-Log "Round ${round}: auth not completed"
    }
    return $false
}

try {
    # Step 0: auth check.
    if (-not (Test-AuthOk)) {
        Write-Log 'Token expired, starting auto re-auth'
        Write-Host 'Token expired, opening auth page...'
        if (-not (Start-Relogin)) {
            Write-Log 'Error: auto re-auth failed'
            Write-Host 'Error: re-auth failed (not confirmed or timeout)'
            Complete-Run 1
        }
    }

    $pyScript = @'
import subprocess, json, csv, sys

try:
    r = subprocess.run(['powershell', '-ExecutionPolicy', 'Bypass', '-File', r'D:\npm-global\qianwen.ps1', 'models', 'list', '--all', '--format', 'json'], capture_output=True, text=True, encoding='utf-8', errors='replace')
    if r.returncode != 0:
        err = (r.stderr or r.stdout or '')[:300]
        print(f"Error: qianwen failed with code {r.returncode}: {err}")
        sys.exit(1)

    raw = r.stdout.strip()
    if not raw:
        print("Error: empty response")
        sys.exit(1)

    try:
        data = json.loads(raw, strict=False)
    except json.JSONDecodeError:
        import re
        cleaned = re.sub(r'[\x00-\x1f\x7f-\x9f]', '', raw)
        data = json.loads(cleaned, strict=False)

    rows = []
    for m in data.get('models', []):
        q = m.get('free_tier', {}).get('quota')
        if not q or q.get('remaining') is None:
            continue
        # Keep only status == "valid" (matches the official website count).
        if q.get('status') != 'valid':
            continue
        remaining = float(q['remaining'])
        if remaining <= 0:
            continue
        reset_date = q.get('resetDate', '')[:10] if q.get('resetDate') else '-'
        unit = q.get('unit', '')
        rows.append([
            m['id'],
            f"{remaining:,.0f} {unit}",
            f"{float(q['total']):,.0f} {unit}",
            f"{q.get('used_pct', 0)}%",
            reset_date
        ])

    if not rows:
        print("No available free tier models found")
        sys.exit(2)

    rows.sort(key=lambda x: x[0])

    csv_path = r'CSVFILE'
    try:
        with open(csv_path, 'w', encoding='utf-8-sig', newline='') as f:
            w = csv.writer(f)
            w.writerow(['ModelID', 'Remaining', 'Total', 'UsedPct', 'ResetDate'])
            w.writerows(rows)
    except PermissionError:
        import datetime
        ts = datetime.datetime.now().strftime('%H%M%S')
        csv_path = csv_path.replace('.csv', f'_{ts}.csv')
        with open(csv_path, 'w', encoding='utf-8-sig', newline='') as f:
            w = csv.writer(f)
            w.writerow(['ModelID', 'Remaining', 'Total', 'UsedPct', 'ResetDate'])
            w.writerows(rows)

    print(f"Done: {len(rows)} models, report: {csv_path}")

except Exception as e:
    print(f"Error: {e}")
    sys.exit(3)
'@

    $pyScript = $pyScript.Replace('CSVFILE', $csvFile.Replace('\', '\\'))
    $pyScript | python -
    Complete-Run $LASTEXITCODE
} catch {
    Write-Log "Fatal: $($_.Exception.Message)"
    Write-Host "Error: $($_.Exception.Message)"
    Complete-Run 3
}
