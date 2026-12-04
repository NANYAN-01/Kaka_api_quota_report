# common.ps1 - shared helpers for the unified quota CLI.
# Sourced by quota.ps1; expects $script:QuotaRoot to point at the project root.

# Channel-level failure carrying enough context for the error contract:
# stage = auth | fetch | parse | timeout, plus a human remedy the agent can relay.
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

# Snapshot/envelope schema version. Defined here (not in quota.ps1) so the
# serializer modules and the tests can see it without loading the entry point.
$script:QuotaSchemaVersion = 2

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

# Snapshot rows older than this are reported in envelope.stale[].
function Get-QuotaStaleHours {
    $v = $env:QW_QUOTA_STALE_HOURS
    if ($v) {
        $n = 0
        if ([int]::TryParse($v, [ref]$n) -and $n -gt 0) { return $n }
    }
    return 24
}

# Hard cap for one CLI invocation. Without it a CLI that blocks on a prompt
# (expired token, interactive login) hangs an agent call forever.
function Get-QuotaProcessTimeoutSec {
    $v = $env:QW_QUOTA_TIMEOUT_SEC
    if ($v) {
        $n = 0
        if ([int]::TryParse($v, [ref]$n) -and $n -gt 0) { return $n }
    }
    return 180
}

# Append-only log, kept BOM-less (PowerShell 5.1's -Encoding UTF8 writes a BOM,
# which would violate the "BOM only for Excel CSVs" rule). One rotated copy is
# kept so the file cannot grow without bound.
function Write-QuotaLog([string]$msg) {
    try {
        $path = Join-Path (Get-QuotaReportDir) 'quota_cli.log'
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        if ((Test-Path $path) -and ((Get-Item -LiteralPath $path).Length -gt 512KB)) {
            $tail = @(Get-Content -LiteralPath $path -Tail 200 -Encoding UTF8)
            [System.IO.File]::WriteAllLines("$path.1", $tail, $utf8)
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
        $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg" + "`r`n"
        # Parallel channel fetches can append at the same moment; AppendAllText
        # opens with FileShare.Read, so the second writer gets an IOException.
        # Retry a few times instead of dropping the line.
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                [System.IO.File]::AppendAllText($path, $line, $utf8)
                break
            } catch [System.IO.IOException] {
                if ($attempt -ge 3) { throw }
                Start-Sleep -Milliseconds 40
            }
        }
    } catch {}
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

# Quote a single argument for a command line built by hand
# (arguments containing spaces would otherwise be split by the child).
function ConvertTo-NativeArgument([string]$Value) {
    if ($null -eq $Value) { return '""' }
    if ($Value -eq '') { return '""' }
    if ($Value -match '[\s"]') { return '"' + ($Value -replace '"', '\"') + '"' }
    return $Value
}

# Build the command line for an interactive login window. Pure (no process
# launch, no PATH lookup) so it can be unit-tested with fixture paths.
# The window must stay open after the CLI exits: -NoExit for .ps1 shims,
# cmd /k for .cmd/.bat shims and native executables.
function New-QuotaLoginLaunch([string]$Source, [string[]]$LoginArgs) {
    $src = [string]$Source
    $ext = [System.IO.Path]::GetExtension($src).ToLowerInvariant()
    $argList = New-Object System.Collections.ArrayList
    if ($ext -eq '.ps1') {
        $exe = 'powershell'
        [void]$argList.Add('-NoExit')
        [void]$argList.Add('-ExecutionPolicy')
        [void]$argList.Add('Bypass')
        [void]$argList.Add('-File')
        [void]$argList.Add((ConvertTo-NativeArgument $src))
    } else {
        $exe = 'cmd.exe'
        [void]$argList.Add('/k')
        [void]$argList.Add((ConvertTo-NativeArgument $src))
    }
    foreach ($a in @($LoginArgs)) { [void]$argList.Add((ConvertTo-NativeArgument ([string]$a))) }
    return [pscustomobject]@{ FilePath = $exe; Arguments = @($argList.ToArray()) }
}

# Resolve the CLI shim on PATH and open its login command in a NEW visible
# window. Returns $false when the CLI is missing (no window can be opened).
# Uses Process.Start (not Start-Process): PS 5.1's Start-Process builds a
# case-sensitive environment dictionary and throws "Item has already been
# added" when both HTTP_PROXY and http_proxy exist.
function Start-QuotaLoginWindow([string]$Cli, [string[]]$LoginArgs) {
    $cmd = Get-Command $Cli -ErrorAction SilentlyContinue
    if (-not $cmd) { return $false }
    $launch = New-QuotaLoginLaunch ([string]$cmd.Source) $LoginArgs

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $launch.FilePath
    $psi.Arguments = ($launch.Arguments -join ' ')
    # ShellExecute is what creates the separate visible console window; it also
    # lets Windows build the environment block, so no case-duplicate dict here.
    $psi.UseShellExecute = $true
    try {
        [void][System.Diagnostics.Process]::Start($psi)
    } catch {
        Write-QuotaLog "login window for ${Cli} failed: $_"
        return $false
    }
    return $true
}

# Kill a child and its grandchildren after a timeout. This is local process
# control of a process this tool started - not a cloud write command.
# Walks Win32_Process instead of shelling out to taskkill.exe, which some
# locked-down environments block as an external program.
function Stop-QuotaProcessTree([int]$TargetId) {
    try {
        $kids = @(Get-CimInstance -ClassName Win32_Process `
            -Filter "ParentProcessId=$TargetId" -ErrorAction SilentlyContinue)
        foreach ($k in $kids) { Stop-QuotaProcessTree ([int]$k.ProcessId) }
    } catch {}
    try {
        $p = [System.Diagnostics.Process]::GetProcessById($TargetId)
        $p.Kill()
    } catch {}
}

# Run a native command with stdout/stderr captured separately, a hard timeout
# and stdin closed.
#
# Why not Start-Process: PS 5.1's Start-Process populates a case-SENSITIVE
# environment dictionary, so any environment that defines both HTTP_PROXY and
# http_proxy (CI runners, Docker, sandbox proxies, Git-Bash interop shells)
# makes it throw "Item has already been added" before the child even starts.
# ProcessStartInfo leaves EnvironmentVariables untouched, so the child simply
# inherits the parent block.
#
# Why not `2>&1`: PS 5.1 interleaves ErrorRecords into the pipeline and breaks
# JSON parsing.
function Invoke-Native {
    param(
        [string]$File,
        [string[]]$CliArgs,
        [string]$Channel = 'unknown',
        [int]$TimeoutSec = 0
    )

    $cmd = Get-Command $File -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw [QuotaChannelException]::new($Channel, 'fetch', "install '$File' and add it to PATH",
            "'$File' not found in PATH")
    }
    $src = [string]$cmd.Source
    $ext = [System.IO.Path]::GetExtension($src).ToLower()
    if ($ext -eq '.ps1') {
        # npm installs .ps1/.cmd shim twins side by side. A nested powershell.exe
        # cold start costs ~1s per call; cmd.exe starts in ~10ms. Prefer the twin.
        $twin = [System.IO.Path]::ChangeExtension($src, '.cmd')
        if ([System.IO.File]::Exists($twin)) { $src = $twin; $ext = '.cmd' }
    }
    $hostExe = $src
    $prefix = @()
    $cmdWrap = $false
    if ($ext -eq '.ps1') {
        $hostExe = 'powershell'
        $prefix = @('-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-NativeArgument $src))
    } elseif ($ext -eq '.cmd' -or $ext -eq '.bat') {
        $hostExe = 'cmd.exe'
        # /s /c "<whole command>": with /s, cmd strips exactly the outer quotes
        # and runs the rest verbatim, so a quoted shim path PLUS quoted args
        # survives. Plain /c strips the first and last quote of the entire
        # string, which breaks `"C:\dir with space\x.cmd" "a b"` (cmd then
        # tries to exec C:\dir).
        $cmdWrap = $true
        $prefix = @(ConvertTo-NativeArgument $src)
    }
    $argList = @($prefix)
    foreach ($a in @($CliArgs)) { $argList += (ConvertTo-NativeArgument ([string]$a)) }

    if ($TimeoutSec -le 0) { $TimeoutSec = Get-QuotaProcessTimeoutSec }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $hostExe
    if ($cmdWrap) { $psi.Arguments = '/s /c "' + ($argList -join ' ') + '"' }
    else { $psi.Arguments = ($argList -join ' ') }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = $null
    try {
        try {
            $proc = [System.Diagnostics.Process]::Start($psi)
        } catch {
            throw [QuotaChannelException]::new($Channel, 'fetch', "check that '$File' runs outside this CLI",
                "failed to start ${File}: $_")
        }
        # Closed stdin turns an interactive prompt into an immediate EOF instead
        # of an invisible hang waiting for the timeout.
        try { $proc.StandardInput.Close() } catch {}
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            Stop-QuotaProcessTree $proc.Id
            [void]$proc.WaitForExit(5000)
            throw [QuotaChannelException]::new($Channel, 'timeout',
                "re-run later, or raise QW_QUOTA_TIMEOUT_SEC (currently ${TimeoutSec}s)",
                "'$File $($CliArgs -join ' ')' did not finish within ${TimeoutSec}s")
        }
        $stdout = ''
        $stderr = ''
        if ($outTask.Wait(3000)) { $stdout = [string]$outTask.Result }
        if ($errTask.Wait(3000)) { $stderr = [string]$errTask.Result }
        $code = $proc.ExitCode
    } finally {
        if ($proc) { $proc.Dispose() }
    }
    return [pscustomobject]@{ Output = $stdout; Error = $stderr; ExitCode = $code }
}

# ------------------------------------------------------- parallel fetching
# Each channel is 1-3 network-bound child CLI calls; fetching them one after
# another makes the wall time sum(channels). One in-process runspace per
# channel turns that into ~max(channels). Runspaces (not Start-Job) mean no
# extra powershell.exe cold start and no XML serialization of the returned
# rows; the CLI children are still separate processes, so the Invoke-Native
# timeout + tree kill keeps working exactly as before.

function Get-QuotaParallelEnabled {
    $v = $env:QW_QUOTA_PARALLEL
    if ($v -and ($v -eq '0' -or $v.ToLowerInvariant() -eq 'false')) { return $false }
    return $true
}

$script:QuotaRunspaceCode = @'
param($Root, $FnName, $ChannelName)
try {
    $script:QuotaRoot = $Root
    . (Join-Path $Root 'lib\common.ps1')
    . (Join-Path $Root 'lib\normalize.ps1')
    . (Join-Path $Root 'lib\registry.ps1')
    . (Join-Path $Root 'lib\channel_bailian.ps1')
    . (Join-Path $Root 'lib\channel_tencent.ps1')
    . (Join-Path $Root 'lib\channel_volcengine.ps1')
    Set-QuotaEncoding
    $rows = & $FnName
    [pscustomobject]@{ channel = $ChannelName; ok = $true; rows = @($rows)
                       stage = ''; remedy = ''; message = '' }
} catch {
    # Duck-typed QuotaChannelException probe: the class is defined per session
    # state, so a type check across scope boundaries is less robust than
    # looking for the properties it carries.
    $e = $_.Exception
    $stage = 'run'; $remedy = ''
    if ($e.PSObject.Properties['Stage'] -and $e.Stage) { $stage = [string]$e.Stage }
    if ($e.PSObject.Properties['Remedy']) { $remedy = [string]$e.Remedy }
    [pscustomobject]@{ channel = $ChannelName; ok = $false; rows = @()
                       stage = $stage; remedy = $remedy; message = [string]$e.Message }
}
'@

function Start-QuotaRunspace {
    param([string]$Root, [string]$FnName, [string]$ChannelName)
    $rs = $null
    $ps = $null
    try {
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($script:QuotaRunspaceCode).AddArgument($Root).AddArgument($FnName).AddArgument($ChannelName)
        $async = $ps.BeginInvoke()
        return [pscustomobject]@{ Channel = $ChannelName; Runspace = $rs; PowerShell = $ps; Async = $async }
    } catch {
        # Never leak an opened runspace/thread when the start-up itself fails;
        # the caller falls back to an inline fetch for this channel.
        if ($ps) { try { $ps.Dispose() } catch {} }
        if ($rs) { try { $rs.Close() } catch {}; try { $rs.Dispose() } catch {} }
        throw
    }
}

function Stop-QuotaRunspace {
    param($Handle, [switch]$Abandon)
    try { $Handle.PowerShell.Stop() } catch {}
    # A pipeline stuck in a blocking native wait can make Close() block too;
    # on the (rare) timeout path, abandon it and let the inner Invoke-Native
    # timeout kill the child tree, then the GC reclaim the runspace.
    if ($Abandon) { return }
    try { $Handle.PowerShell.Dispose() } catch {}
    try { $Handle.Runspace.Close() } catch {}
    try { $Handle.Runspace.Dispose() } catch {}
}

# Wait for every started runspace (shared deadline) and collect one result
# object per channel: @{ channel; ok; rows; stage; remedy; message }.
function Get-QuotaRunspaceResults {
    param([object[]]$Handles, [int]$TimeoutSec)
    $results = @()
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    foreach ($h in @($Handles)) {
        if (-not $h) { continue }
        $timedOut = $false
        try {
            if (-not $h.Async.IsCompleted) {
                $ms = [int][math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
                [void]$h.Async.AsyncWaitHandle.WaitOne($ms)
            }
            if ($h.Async.IsCompleted) {
                # Only accept the wrapper object (identified by its channel
                # property): stray pipeline output from a dot-sourced lib must
                # never be mistaken for the channel result.
                $out = @($h.PowerShell.EndInvoke($h.Async) |
                    Where-Object { $_ -and $_.PSObject.Properties['channel'] })
                if ($out.Count -gt 0) {
                    $results += $out[0]
                } else {
                    $errs = @($h.PowerShell.Streams.Error | Select-Object -First 1)
                    $why = 'no result from channel runspace'
                    if ($errs.Count -gt 0) { $why = [string]$errs[0] }
                    $results += [pscustomobject]@{ channel = [string]$h.Channel; ok = $false; rows = @()
                                                   stage = 'run'; remedy = ''; message = $why }
                }
            } else {
                $timedOut = $true
                $results += [pscustomobject]@{ channel = [string]$h.Channel; ok = $false; rows = @()
                    stage = 'timeout'
                    remedy = "re-run later, or raise QW_QUOTA_TIMEOUT_SEC (currently $(Get-QuotaProcessTimeoutSec)s)"
                    message = "$($h.Channel) fetch did not finish within the ${TimeoutSec}s parallel budget" }
            }
        } catch {
            $results += [pscustomobject]@{ channel = [string]$h.Channel; ok = $false; rows = @()
                                           stage = 'run'; remedy = ''; message = "$_" }
        }
        if ($timedOut) { Stop-QuotaRunspace $h -Abandon } else { Stop-QuotaRunspace $h }
    }
    # Plain return (no comma wrapper): every caller collects with @(), and a
    # comma-wrapped array plus @() would nest all results into ONE element.
    return $results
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

function ConvertTo-QuotaJson($obj) {
    return ($obj | ConvertTo-Json -Depth 8)
}
