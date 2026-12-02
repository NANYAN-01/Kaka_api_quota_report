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

function Set-QuotaEncoding {
    # PowerShell 5.1 decodes native stdout with the console codepage;
    # without this, UTF-8 JSON containing CJK text breaks ConvertFrom-Json.
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
}

function Get-QuotaReportDir {
    $dir = Join-Path $script:QuotaRoot 'report'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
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

# Run a native command with stdout/stderr captured to separate temp files.
# PS 5.1 mangles `2>&1` on native commands (ErrorRecord formatting interleaves
# into the stream and breaks JSON), so redirection goes through files instead.
function Invoke-Native {
    param([string]$File, [string[]]$CliArgs)

    # Normalize shims: only real executables can be Start-Processed.
    $cmd = Get-Command $File -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw [QuotaChannelException]::new('unknown', 'fetch', "install '$File' and add it to PATH",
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
    $argList = @($prefix) + @($CliArgs)

    $tmpO = [System.IO.Path]::GetTempFileName()
    $tmpE = [System.IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $host_ -ArgumentList $argList -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput $tmpO -RedirectStandardError $tmpE
        $stdout = [System.IO.File]::ReadAllText($tmpO, [System.Text.Encoding]::UTF8)
        $stderr = [System.IO.File]::ReadAllText($tmpE, [System.Text.Encoding]::UTF8)
    } catch {
        throw [QuotaChannelException]::new('unknown', 'fetch', "check that '$File' runs outside this CLI",
            "failed to start ${File}: $_")
    } finally {
        Remove-Item -Path $tmpO, $tmpE -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{ Output = $stdout; Error = $stderr; ExitCode = $p.ExitCode }
}

# Extract the first JSON object from mixed CLI output (some CLIs print
# preamble lines around their JSON payload).
function ConvertFrom-MixedJson([string]$Text) {
    $m = [regex]::Match($Text, '\{[\s\S]*\}')
    if (-not $m.Success) { return $null }
    try { return ($m.Value | ConvertFrom-Json) } catch { return $null }
}

# One unified row - the cross-channel schema.
function New-QuotaRow {
    param(
        [string]$Channel, [string]$ModelId, [string]$DisplayName, [string]$Vendor,
        [string]$State, [string]$Unit, $Total, $Used, $Remaining,
        [string]$ExpireAt = '', [string]$CallableId = '', [string]$SyncedAt = ''
    )
    [pscustomobject][ordered]@{
        channel      = $Channel
        model_id     = $ModelId
        display_name = $DisplayName
        vendor       = $Vendor
        state        = $State
        unit         = $Unit
        total        = $Total
        used         = $Used
        remaining    = $Remaining
        expire_at    = $ExpireAt
        callable_id  = $CallableId
        synced_at    = $SyncedAt
    }
}

# Sort order shared by list/summary/report:
# claimable -> active -> exhausted -> expired -> unavailable, most urgent first.
$script:StateRank = @{ claimable = 0; active = 1; exhausted = 2; expired = 3; unavailable = 4 }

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
        @{ n = 'EXPIRE';   e = { $_.expire_at } }
    return ($view | Format-Table -AutoSize | Out-String -Width 240).TrimEnd()
}

function ConvertTo-QuotaJson($obj) {
    return ($obj | ConvertTo-Json -Depth 8)
}
