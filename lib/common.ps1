# common.ps1 - shared helpers for the unified quota CLI.
# Sourced by quota.ps1; expects $script:QuotaRoot to point at the project root.

# Channel-level failure carrying enough context for the error contract:
# stage = auth | fetch | parse, plus a human remedy the agent can relay.
class QuotaChannelException : System.Exception {
    [string]$Channel
    [string]$Stage
    [string]$Remedy

    QuotaChannelException([string]$channel, [string]$stage, [string]$remedy, [string]$message)
        : base($message) {
        $this.Channel = $channel
        $this.Stage   = $stage
        $this.Remedy  = $remedy
    }
}

if (-not $script:QuotaRoot) { $script:QuotaRoot = Split-Path -Parent $PSScriptRoot }

# Canonical state vocabulary (ordered by urgency). Every adapter maps its
# platform-specific status words onto exactly these five values.
$script:QuotaStates = @('claimable', 'active', 'exhausted', 'expired', 'unavailable')
$script:StateRank = @{}
for ($i = 0; $i -lt $script:QuotaStates.Count; $i++) { $script:StateRank[$script:QuotaStates[$i]] = $i }

function Get-QuotaStates { return @($script:QuotaStates) }

function Set-QuotaEncoding {
    # PowerShell 5.1 decodes native stdout with the console codepage;
    # without this, UTF-8 JSON containing CJK text breaks ConvertFrom-Json.
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
}

function Get-QuotaReportDir {
    # QW_QUOTA_REPORT_DIR exists so tests (and portable copies) can redirect
    # output without touching the repo.
    $dir = $env:QW_QUOTA_REPORT_DIR
    if (-not $dir) { $dir = Join-Path $script:QuotaRoot 'report' }
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Write-QuotaLog([string]$msg) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content -Path (Join-Path (Get-QuotaReportDir) 'quota_cli.log') `
        -Value "[$ts] $msg" -Encoding UTF8 -ErrorAction SilentlyContinue
}

function Write-QuotaError([string]$msg) {
    [Console]::Error.WriteLine("ERROR: $msg")
}

# Atomic UTF-8 write: a crash mid-write leaves the previous file intact.
# -Bom is for Excel-facing output only; snapshots and --out stay BOM-less.
function Write-QuotaTextFile {
    param([string]$Path, [string]$Text, [switch]$Bom)
    $dir = Split-Path -Parent $Path
    if (-not $dir) { $dir = '.' }
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = Join-Path $dir ('.' + [System.IO.Path]::GetFileName($Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($Bom.IsPresent)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

# Quote a single argument for Start-Process -ArgumentList (which joins the
# array with spaces and would otherwise split values containing spaces).
function ConvertTo-NativeArgument([string]$Value) {
    if ($null -eq $Value) { return '""' }
    if ($Value -eq '') { return '""' }
    if ($Value -match '[\s"]') { return '"' + ($Value -replace '"', '\"') + '"' }
    return $Value
}

# Run a native command with stdout/stderr captured to separate temp files.
# PS 5.1 mangles `2>&1` on native commands (ErrorRecord formatting interleaves
# into the stream and breaks JSON), so redirection goes through files instead.
# -Channel keeps failures attributed to the right channel in errors[].
function Invoke-Native {
    param([string]$File, [string[]]$CliArgs, [string]$Channel = 'unknown')

    # Normalize shims: only real executables can be Start-Processed.
    $cmd = Get-Command $File -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw [QuotaChannelException]::new($Channel, 'fetch', "install '$File' and add it to PATH",
            "'$File' not found in PATH")
    }
    $src  = [string]$cmd.Source
    $ext  = [System.IO.Path]::GetExtension($src).ToLower()
    $host_ = $src
    $prefix = @()
    $qsrc = $src
    if ($qsrc -match ' ') { $qsrc = '"' + $qsrc + '"' }
    if ($ext -eq '.ps1') {
        $host_ = 'powershell'
        $prefix = @('-ExecutionPolicy', 'Bypass', '-File', $qsrc)
    } elseif ($ext -eq '.cmd' -or $ext -eq '.bat') {
        $host_ = 'cmd.exe'
        $prefix = @('/c', $qsrc)
    }
    $argList = @($prefix)
    foreach ($a in @($CliArgs)) { $argList += (ConvertTo-NativeArgument ([string]$a)) }

    $tmpO = [System.IO.Path]::GetTempFileName()
    $tmpE = [System.IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $host_ -ArgumentList $argList -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput $tmpO -RedirectStandardError $tmpE
        $stdout = [System.IO.File]::ReadAllText($tmpO, [System.Text.Encoding]::UTF8)
        $stderr = [System.IO.File]::ReadAllText($tmpE, [System.Text.Encoding]::UTF8)
    } catch {
        throw [QuotaChannelException]::new($Channel, 'fetch', "check that '$File' runs outside this CLI",
            "failed to start ${File}: $_")
    } finally {
        Remove-Item -Path $tmpO, $tmpE -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{ Output = $stdout; Error = $stderr; ExitCode = $p.ExitCode }
}

# Extract the JSON object from mixed CLI output (some CLIs print preamble
# lines around their payload). Tries each opening brace in order and accepts
# the first complete object, so nested objects are never returned by mistake
# and a stray brace in a log line cannot swallow the real payload.
function ConvertFrom-MixedJson([string]$Text) {
    if (-not $Text) { return $null }
    $starts = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $Text.Length; $i++) {
        if ($Text[$i] -eq '{') { [void]$starts.Add($i); if ($starts.Count -ge 30) { break } }
    }
    foreach ($s in $starts) {
        $candidate = $Text.Substring($s)
        try { return ($candidate | ConvertFrom-Json) } catch {}
        $lastEnd = $candidate.LastIndexOf('}')
        if ($lastEnd -gt 0 -and $lastEnd -lt ($candidate.Length - 1)) {
            try { return ($candidate.Substring(0, $lastEnd + 1) | ConvertFrom-Json) } catch {}
        }
    }
    return $null
}

# One unified row - the cross-channel schema (schema_version 2).
function New-QuotaRow {
    param(
        [string]$Channel, [string]$ModelId, [string]$DisplayName, [string]$Vendor,
        [string]$State, [string]$Unit, [string]$RawUnit = '',
        $Total, $Used, $Remaining,
        [string]$ExpireAt = '', [string]$ResetAt = '',
        [string]$CallableId = '', [string]$SyncedAt = ''
    )
    [pscustomobject][ordered]@{
        channel      = $Channel
        model_id     = $ModelId
        display_name = $DisplayName
        vendor       = $Vendor
        state        = $State
        unit         = $Unit
        raw_unit     = $RawUnit
        total        = $Total
        used         = $Used
        remaining    = $Remaining
        expire_at    = $ExpireAt
        reset_at     = $ResetAt
        callable_id  = $CallableId
        synced_at    = $SyncedAt
    }
}

# Sort order shared by list/summary/export:
# claimable -> active -> exhausted -> expired -> unavailable, most urgent first.
function Sort-QuotaRows([object[]]$Rows) {
    $rank = $script:StateRank
    return @($Rows | Sort-Object `
        @{ Expression = { if ($rank.ContainsKey($_.state)) { $rank[$_.state] } else { 9 } } },
        @{ Expression = { if ($null -eq $_.remaining) { [double]::MaxValue } else { [double]$_.remaining } } },
        @{ Expression = { $_.channel } })
}

function Format-QuotaRows([object[]]$Rows) {
    $view = $Rows | Select-Object `
        @{ n = 'CHANNEL';  e = { $_.channel } },
        @{ n = 'MODEL';    e = { $_.model_id } },
        @{ n = 'NAME';     e = { $_.display_name } },
        @{ n = 'STATE';    e = { $_.state } },
        @{ n = 'USED';     e = { $_.used } },
        @{ n = 'TOTAL';    e = { $_.total } },
        @{ n = 'REMAIN';   e = { $_.remaining } },
        @{ n = 'UNIT';     e = { $_.unit } },
        @{ n = 'EXPIRE';   e = { $_.expire_at } },
        @{ n = 'RESET';    e = { $_.reset_at } }
    return ($view | Format-Table -AutoSize | Out-String -Width 240).TrimEnd()
}

function ConvertTo-QuotaJson($obj) {
    return ($obj | ConvertTo-Json -Depth 8)
}
