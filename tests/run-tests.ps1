# run-tests.ps1 - dependency-free test suite (PowerShell 5.1).
# Run: powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1
# Exit code: 0 all checks passed, 1 any failure.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script:QuotaRoot = $root
. (Join-Path $root 'lib\common.ps1')
. (Join-Path $root 'lib\normalize.ps1')
. (Join-Path $root 'lib\registry.ps1')
. (Join-Path $root 'lib\snapshot.ps1')
. (Join-Path $root 'lib\report.ps1')
. (Join-Path $root 'lib\channel_bailian.ps1')
. (Join-Path $root 'lib\channel_tencent.ps1')
. (Join-Path $root 'lib\channel_volcengine.ps1')

$script:checks = 0
$script:failures = 0

function Assert-Equal($Expected, $Actual, [string]$Label) {
    $script:checks++
    if ("$Expected" -eq "$Actual") { return }
    $script:failures++
    Write-Output ("FAIL  {0}`n      expected: [{1}]`n      actual:   [{2}]" -f $Label, $Expected, $Actual)
}

function Assert-True($Condition, [string]$Label) {
    $script:checks++
    if ($Condition) { return }
    $script:failures++
    Write-Output ("FAIL  " + $Label)
}

function Read-Fixture([string]$Name) {
    return (Get-Content (Join-Path $PSScriptRoot "fixtures\$Name") -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Write-Utf8Json([string]$Path, $Object) {
    [System.IO.File]::WriteAllText($Path, ($Object | ConvertTo-Json -Depth 8),
        (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-Cli {
    param([string[]]$CliArgs, [string]$ReportDir)
    $old = $env:QW_QUOTA_REPORT_DIR
    $oldEap = $ErrorActionPreference
    $env:QW_QUOTA_REPORT_DIR = $ReportDir
    $ErrorActionPreference = 'Continue'
    try {
        & powershell -ExecutionPolicy Bypass -NoProfile -File (Join-Path $root 'quota.ps1') @CliArgs 2>$null | Out-Null
        return $LASTEXITCODE
    } finally {
        $env:QW_QUOTA_REPORT_DIR = $old
        $ErrorActionPreference = $oldEap
    }
}

function Invoke-CliOutput {
    # Same as Invoke-Cli but keeps stdout, so tests can assert that a command
    # actually printed its payload (a swallowed payload used to exit 0 silently).
    param([string[]]$CliArgs, [string]$ReportDir)
    $old = $env:QW_QUOTA_REPORT_DIR
    $oldEap = $ErrorActionPreference
    $env:QW_QUOTA_REPORT_DIR = $ReportDir
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& powershell -ExecutionPolicy Bypass -NoProfile -File (Join-Path $root 'quota.ps1') @CliArgs 2>$null)
        return [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines }
    } finally {
        $env:QW_QUOTA_REPORT_DIR = $old
        $ErrorActionPreference = $oldEap
    }
}

function Read-JsonFile([string]$Path) {
    return ([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
}

# --------------------------------------------------------------- registry/login
foreach ($entry in (Get-QuotaChannelRegistry)) {
    Assert-True ($entry.PSObject.Properties['login']) "registry: $($entry.name) declares a login command"
}
Assert-Equal 'qianwen auth login' (Get-QuotaLoginCommandText (Resolve-QuotaChannelAlias 'qw')) 'registry: bailian login text'
Assert-Equal 'thcli auth login' (Get-QuotaLoginCommandText (Resolve-QuotaChannelAlias 'tc')) 'registry: tencent login text'
Assert-Equal 'arkcli auth login volc-sso' (Get-QuotaLoginCommandText (Resolve-QuotaChannelAlias 'ark')) 'registry: volcengine login text'

$psLaunch = New-QuotaLoginLaunch 'D:\npm-global\qianwen.ps1' @('auth', 'login')
Assert-Equal 'powershell' $psLaunch.FilePath 'login launch: ps1 shim uses powershell'
Assert-Equal '-NoExit -ExecutionPolicy Bypass -File D:\npm-global\qianwen.ps1 auth login' ($psLaunch.Arguments -join ' ') 'login launch: ps1 args'
$exeLaunch = New-QuotaLoginLaunch 'C:\bin\thcli.exe' @('auth', 'login')
Assert-Equal 'cmd.exe' $exeLaunch.FilePath 'login launch: exe uses cmd /k'
Assert-Equal '/k C:\bin\thcli.exe auth login' ($exeLaunch.Arguments -join ' ') 'login launch: exe args'
$spacedLaunch = New-QuotaLoginLaunch 'C:\Program Files\tool.cmd' @('auth', 'login')
Assert-Equal '/k "C:\Program Files\tool.cmd" auth login' ($spacedLaunch.Arguments -join ' ') 'login launch: quoted path'

# Invoke-Native must prefer the npm .cmd twin over the .ps1 shim: cmd.exe
# starts in milliseconds, a nested powershell.exe costs ~1s per CLI call.
$twinDir = Join-Path ([System.IO.Path]::GetTempPath()) ('quota_twin_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $twinDir -Force | Out-Null
$utf8NoBomTwin = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $twinDir 'qwtwin.cmd'), "@echo off`r`necho CMD-TWIN", $utf8NoBomTwin)
[System.IO.File]::WriteAllText((Join-Path $twinDir 'qwtwin.ps1'), "Write-Output 'PS1-TWIN'", $utf8NoBomTwin)
$twinOldPath = $env:PATH
$env:PATH = $twinDir + ';' + $twinOldPath
try {
    $twin = Invoke-Native 'qwtwin' @() -Channel 'test'
    Assert-Equal 0 $twin.ExitCode 'native: cmd twin exit 0'
    Assert-True ($twin.Output.Contains('CMD-TWIN')) 'native: prefers the .cmd twin over the slower .ps1 shim'
} finally {
    $env:PATH = $twinOldPath
}

# cmd.exe /s /c must survive a quoted shim path in a spaced directory PLUS a
# quoted argument: plain /c strips the outer quotes and tries to exec the
# first space-delimited fragment (C:\Users\John Smith\... npm prefixes exist).
$spacedDir = Join-Path ([System.IO.Path]::GetTempPath()) ('quota twin dir ' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $spacedDir -Force | Out-Null
[System.IO.File]::WriteAllText((Join-Path $spacedDir 'qwsp.cmd'), "@echo off`r`necho ARGS=%*", $utf8NoBomTwin)
$spacedOldPath = $env:PATH
$env:PATH = $spacedDir + ';' + $spacedOldPath
try {
    $sp = Invoke-Native 'qwsp' @('a b', 'plain') -Channel 'test'
    Assert-Equal 0 $sp.ExitCode 'native: spaced cmd path exit 0'
    Assert-True ($sp.Output.Contains('ARGS="a b" plain')) 'native: /s /c keeps quoted path + quoted args intact'
} finally {
    $env:PATH = $spacedOldPath
}

$batText = Get-Content (Join-Path $root 'run_quota.bat') -Raw
$launcherText = Get-Content (Join-Path $root 'tools\run-interactive.ps1') -Raw -Encoding UTF8
Assert-True ($batText.Contains('tools\run-interactive.ps1')) 'launcher: bat delegates to interactive script'
Assert-True ($launcherText.Contains('Start-QuotaLoginWindow')) 'launcher: opens a login window on auth failure'
Assert-True ($launcherText.Contains('IsInputRedirected')) 'launcher: keeps console open on double-click'

# ---------------------------------------------------------------- normalize
Assert-Equal 'tokens'     (ConvertTo-QuotaUnit 'token')      'unit: token -> tokens'
Assert-Equal 'tokens'     (ConvertTo-QuotaUnit 'TOKENS')     'unit: case-insensitive'
Assert-Equal 'credits'    (ConvertTo-QuotaUnit ([string]([char]0x79EF + [char]0x5206))) 'unit: credits (CJK)'
Assert-Equal 'images'     (ConvertTo-QuotaUnit 'image')      'unit: image -> images'
Assert-Equal ''           (ConvertTo-QuotaUnit '')           'unit: empty stays empty'
Assert-Equal 'widgets'    (ConvertTo-QuotaUnit 'widgets')    'unit: unknown kept as-is'

Assert-Equal 'ByteDance'  (Get-QuotaVendor ([string]([char]0x5B57 + [char]0x8282 + [char]0x8DF3 + [char]0x52A8)) '') 'vendor: ByteDance (CJK)'
Assert-Equal 'Moonshot AI' (Get-QuotaVendor 'Kimi' '')        'vendor: Kimi alias'
Assert-Equal 'Zhipu AI'   (Get-QuotaVendor ([string]([char]0x667A + [char]0x8C31 + ' AI')) '') 'vendor: Zhipu alias'
Assert-Equal 'Alibaba'    (Get-QuotaVendor '' 'qwen-max')     'vendor: inferred from qwen id'
Assert-Equal 'DeepSeek'   (Get-QuotaVendor '' 'deepseek-v3')  'vendor: inferred from deepseek id'
Assert-Equal 'Unknown'    (Get-QuotaVendor '' 'mystery-1')    'vendor: unknown model'
Assert-Equal 'MiniMax'    (Get-QuotaVendor 'MiniMax' 'x')     'vendor: canonical idempotent'
Assert-Equal 'Alibaba'    (Get-QuotaVendor '' 'fun-asr-flash') 'vendor: fun-asr inferred'
Assert-Equal 'Tencent Youtu' (Get-QuotaVendor '' 'yt-video-2.0') 'vendor: yt- inferred'
Assert-Equal 'Tencent Youtu' (Get-QuotaVendor '' 'youtu-vita')   'vendor: youtu- inferred'
Assert-Equal 'Xiaomi'     (Get-QuotaVendor '' 'mimo-v2.5-pro') 'vendor: mimo inferred'

Assert-Equal '2026-12-31' (ConvertTo-QuotaDate '2026-12-31T00:00:00+08:00') 'date: iso'
Assert-Equal '2026-01-05' (ConvertTo-QuotaDate '2026/1/5')                 'date: slash'
Assert-Equal ''           (ConvertTo-QuotaDate '2026-13')                  'date: short value safe'
Assert-Equal ''           (ConvertTo-QuotaDate '')                         'date: empty safe'

$mixed = ConvertFrom-MixedJson 'log {not json} {"a":{"b":1}} trailing'
Assert-Equal 1 $mixed.a.b 'json: nested object not mistaken for payload'

# ------------------------------------------------------------------- bailian
$bj = Read-Fixture 'bailian_models.json'
$brows = ConvertTo-BailianRows $bj -SyncedAt '2026-12-02T00:00:00+08:00'
Assert-Equal 4 $brows.Count 'bailian: unknown status kept as a row'
$qwen = @($brows | Where-Object { $_.model_id -eq 'qwen-max' })[0]
Assert-Equal 'active'     $qwen.state      'bailian: valid -> active'
Assert-Equal 'tokens'     $qwen.unit       'bailian: normalized unit'
Assert-Equal 'token'      $qwen.raw_unit   'bailian: raw unit kept'
Assert-Equal 'Alibaba'    $qwen.vendor     'bailian: vendor inferred'
Assert-Equal '2026-12-31' $qwen.reset_at   'bailian: resetDate -> reset_at'
Assert-Equal ''           $qwen.expire_at  'bailian: no expiry'
Assert-Equal 750          $qwen.used       'bailian: used derived'
$ds = @($brows | Where-Object { $_.model_id -eq 'deepseek-v3' })[0]
Assert-Equal 'exhausted'  $ds.state        'bailian: exhaust -> exhausted'
Assert-Equal 'DeepSeek'   $ds.vendor       'bailian: explicit provider kept'
$vl = @($brows | Where-Object { $_.model_id -eq 'qwen-vl' })[0]
Assert-Equal 'expired'    $vl.state        'bailian: expire -> expired'
$glm = @($brows | Where-Object { $_.model_id -eq 'glm-4' })[0]
Assert-Equal 'unavailable' $glm.state 'bailian: unknown status -> unavailable (row not dropped)'
Assert-Equal 1             $glm.total 'bailian: unknown status keeps its numbers'

# ------------------------------------------------------------------- tencent
$tep = Read-Fixture 'tencent_endpoints.json'
$tmd = Read-Fixture 'tencent_models.json'
$trows = ConvertTo-TencentRows $tep.ModelEndpointSet $tmd.ModelSet -SyncedAt '2026-12-02T00:00:00+08:00'
Assert-Equal 4 $trows.Count 'tencent: all endpoints mapped'
$hy = @($trows | Where-Object { $_.model_id -eq 'hunyuan-lite' })[0]
Assert-Equal 'claimable'        $hy.state       'tencent: unclaimed trial -> claimable'
Assert-Equal 'credits'          $hy.unit        'tencent: CJK unit -> credits'
Assert-Equal ([string]([char]0x79EF + [char]0x5206)) $hy.raw_unit 'tencent: raw unit kept'
Assert-Equal 'Tencent Hunyuan'  $hy.vendor      'tencent: brand alias'
Assert-Equal 'hunyuan-lite'     $hy.callable_id 'tencent: callable_id = model id'
Assert-Equal 100                $hy.total       'tencent: trial capacity'
$dsv3 = @($trows | Where-Object { $_.model_id -eq 'deepseek-v3' })[0]
Assert-Equal 'active'     $dsv3.state     'tencent: active endpoint'
Assert-Equal 300          $dsv3.remaining 'tencent: remaining computed'
Assert-Equal '2026-12-31' $dsv3.expire_at 'tencent: expiry kept'
$old = @($trows | Where-Object { $_.model_id -eq 'old-exhausted' })[0]
Assert-Equal 'exhausted' $old.state 'tencent: exhausted wins over OFFLINE'
$pre = @($trows | Where-Object { $_.model_id -eq 'pre-offline' })[0]
Assert-Equal 'unavailable' $pre.state     'tencent: pre-offline -> unavailable'
Assert-Equal ''            $pre.expire_at 'tencent: malformed date does not throw'

# ---------------------------------------------------------------- volcengine
$vf = Read-Fixture 'volc_free.json'
$vc = Read-Fixture 'volc_catalog.json'
$vrows = ConvertTo-VolcengineRows $vf $vc -SyncedAt '2026-12-02T00:00:00+08:00'
Assert-Equal 2 $vrows.Count 'volc: models without packs skipped'
$db = @($vrows | Where-Object { $_.model_id -eq 'doubao-seed-2-0-lite' })[0]
Assert-Equal 'ByteDance' $db.vendor      'volc: vendor alias'
Assert-Equal 600         $db.remaining   'volc: remaining summed'
Assert-Equal 'doubao-seed-2-0-lite-260428' $db.callable_id 'volc: catalog join'
Assert-Equal 'active'    $db.state       'volc: Available -> active'
$km = @($vrows | Where-Object { $_.model_id -eq 'kimi-k3' })[0]
Assert-Equal 'exhausted'   $km.state  'volc: zero remaining -> exhausted'
Assert-Equal 'Moonshot AI' $km.vendor 'volc: Kimi alias'

# ------------------------------------------------------- end-to-end snapshot
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('quota_tests_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')

$snap = [pscustomobject][ordered]@{
    schema_version = 2
    generated_at   = $now
    offline        = $false
    channels       = @('bailian', 'tencent', 'volcengine')
    refreshed      = @('bailian', 'tencent', 'volcengine')
    channel_meta   = [pscustomobject][ordered]@{
        bailian    = @{ fetched_at = $now; rows = 1 }
        tencent    = @{ fetched_at = $now; rows = 1 }
        volcengine = @{ fetched_at = $now; rows = 1 }
    }
    errors         = @()
    item_count     = 3
    items          = @(
        [pscustomobject][ordered]@{ channel = 'bailian'; model_id = 'qwen-max'; display_name = 'Qwen Max'; vendor = 'Alibaba'
            state = 'active'; unit = 'tokens'; raw_unit = 'token'; total = 1000; used = 750; remaining = 250
            expire_at = ''; reset_at = '2026-12-31'; callable_id = 'qwen-max'; synced_at = $now },
        [pscustomobject][ordered]@{ channel = 'tencent'; model_id = 'hy-3d'; display_name = 'Hy3D'; vendor = 'Tencent Hunyuan'
            state = 'active'; unit = 'credits'; raw_unit = ([string]([char]0x79EF + [char]0x5206)); total = 100; used = 0
            remaining = 100; expire_at = '2027-01-01'; reset_at = ''; callable_id = 'hy-3d'; synced_at = $now },
        [pscustomobject][ordered]@{ channel = 'volcengine'; model_id = 'doubao-seed-2-0-lite'; display_name = 'Doubao'
            vendor = 'ByteDance'; state = 'active'; unit = 'tokens'; raw_unit = 'tokens'; total = 1000; used = 400
            remaining = 600; expire_at = ''; reset_at = ''; callable_id = 'doubao-seed-2-0-lite-260428'; synced_at = $now }
    )
}
Write-Utf8Json (Join-Path $tmp 'quota_snapshot.json') $snap

$outAll = Join-Path $tmp 'all.json'
Assert-Equal 0 (Invoke-Cli @('list', '--offline', '--json', '--out', $outAll) $tmp) 'e2e: unfiltered offline exit 0'
$jAll = Read-JsonFile $outAll
Assert-Equal 3 $jAll.item_count 'e2e: unfiltered returns all channels'

$outT = Join-Path $tmp 'tencent.json'
Assert-Equal 0 (Invoke-Cli @('list', '--channel', 'tencent', '--offline', '--json', '--out', $outT) $tmp) 'e2e: channel filter exit 0'
$jT = Read-JsonFile $outT
Assert-Equal 1 $jT.item_count 'e2e: --offline honours --channel (row count)'
Assert-Equal 'tencent' (@($jT.items | ForEach-Object { $_.channel } | Select-Object -Unique) -join ',') 'e2e: --offline honours --channel (rows)'
Assert-Equal 'tencent' $jT.covered[0] 'e2e: covered reported'
Assert-Equal '' ($jT.missing -join ',') 'e2e: missing empty when only requested channel is present'
Assert-Equal 0 @($jT.stale).Count 'e2e: fresh snapshot not stale'
$jsonBytes = [System.IO.File]::ReadAllBytes($outT)
Assert-True (-not ($jsonBytes.Length -ge 3 -and $jsonBytes[0] -eq 0xEF -and $jsonBytes[1] -eq 0xBB -and $jsonBytes[2] -eq 0xBF)) 'e2e: --out JSON has no BOM'

# Every command must actually emit its payload on stdout: a swallowed payload
# still exits 0, so exit-code-only tests cannot catch it.
$helpOut = Invoke-CliOutput @('help') $tmp
Assert-Equal 0 $helpOut.Code 'stdout: help exits 0'
Assert-True (@($helpOut.Lines).Count -gt 10) 'stdout: help prints its text'
$listOut = Invoke-CliOutput @('list', '--offline', '--channel', 'tencent') $tmp
Assert-Equal 0 $listOut.Code 'stdout: list table exits 0'
Assert-True (($listOut.Lines -join "`n").Contains('CHANNEL')) 'stdout: list prints a table header'
$sumOut = Invoke-CliOutput @('summary', '--offline') $tmp
Assert-Equal 0 $sumOut.Code 'stdout: summary exits 0'
Assert-True (($sumOut.Lines -join "`n").Contains('=== tencent ===')) 'stdout: summary prints per-channel blocks'
$outPathLine = Join-Path $tmp 'path_echo.json'
$po = Invoke-CliOutput @('list', '--offline', '--json', '--out', $outPathLine) $tmp
Assert-True ((@($po.Lines) -join ' ').Contains('path_echo.json')) 'stdout: --out echoes the written path'

$csv = Join-Path $tmp 'export.csv'
Assert-Equal 0 (Invoke-Cli @('export', '--channel', 'tencent', '--offline', '--out', $csv) $tmp) 'e2e: export exit 0'
$csvBytes = [System.IO.File]::ReadAllBytes($csv)
Assert-True ($csvBytes.Length -ge 3 -and $csvBytes[0] -eq 0xEF -and $csvBytes[1] -eq 0xBB -and $csvBytes[2] -eq 0xBF) 'e2e: export CSV has UTF-8 BOM'
$csvLines = @(Get-Content $csv -Encoding UTF8)
Assert-Equal 2 $csvLines.Count 'e2e: export row count'
Assert-True ($csvLines[0] -match 'raw_unit' -and $csvLines[0] -match 'reset_at') 'e2e: export header has v2 columns'

# Default export path is a single fixed file that is overwritten, not dated.
$csvDefault = Join-Path $tmp 'quota_export.csv'
Assert-Equal 0 (Invoke-Cli @('export', '--channel', 'tencent', '--offline') $tmp) 'e2e: default export exit 0'
Assert-True (Test-Path $csvDefault) 'e2e: default export writes quota_export.csv'
$firstCount = @(Get-ChildItem $tmp -Filter 'quota_export*.csv').Count
Assert-Equal 1 $firstCount 'e2e: first default export leaves one file'
Assert-Equal 0 (Invoke-Cli @('export', '--channel', 'tencent', '--offline') $tmp) 'e2e: second default export exit 0'
$secondCount = @(Get-ChildItem $tmp -Filter 'quota_export*.csv').Count
Assert-Equal 1 $secondCount 'e2e: repeated export keeps exactly one file'
$datedCount = @(Get-ChildItem $tmp -Filter 'quota_export_*.csv').Count
Assert-Equal 0 $datedCount 'e2e: no timestamped export files'

Assert-Equal 3 (Invoke-Cli @('summary', '--offline', '--limit', '3') $tmp) 'e2e: summary rejects --limit'
Assert-Equal 3 (Invoke-Cli @('list', '--channel', 'nope', '--offline') $tmp) 'e2e: unknown channel exit 3'
Assert-Equal 0 (Invoke-Cli @('version') $tmp) 'e2e: version exit 0'
Assert-Equal 0 (Invoke-Cli @('help') $tmp) 'e2e: help exit 0'

# Old schema-1 snapshot: no channel_meta, raw unit, callable_id or reset_at.
$tmpV1 = Join-Path ([System.IO.Path]::GetTempPath()) ('quota_tests_v1_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmpV1 -Force | Out-Null
$v1 = [pscustomobject][ordered]@{
    generated_at = '2026-11-20T10:00:00+08:00'
    offline      = $false
    channels     = @('bailian', 'tencent')
    refreshed    = @('bailian', 'tencent')
    errors       = @()
    item_count   = 2
    items        = @(
        [pscustomobject][ordered]@{ channel = 'bailian'; model_id = 'qwen-plus'; display_name = 'Qwen Plus'; vendor = ''
            state = 'active'; unit = 'tokens'; total = 100; used = 0; remaining = 100
            expire_at = '2026-12-31'; callable_id = 'qwen-plus'; synced_at = '2026-11-20T10:00:00+08:00' },
        [pscustomobject][ordered]@{ channel = 'tencent'; model_id = 'hy-3d'; display_name = 'Hy3D'; vendor = ([string]([char]0x6DF7 + [char]0x5143))
            state = 'active'; unit = ([string]([char]0x79EF + [char]0x5206)); total = 100; used = 0; remaining = 100
            expire_at = '2027-01-01'; callable_id = ''; synced_at = '2026-11-20T10:00:00+08:00' }
    )
}
Write-Utf8Json (Join-Path $tmpV1 'quota_snapshot.json') $v1

$outV1 = Join-Path $tmpV1 'tencent.json'
Assert-Equal 0 (Invoke-Cli @('list', '--channel', 'tencent', '--offline', '--json', '--out', $outV1) $tmpV1) 'v1: offline exit 0'
$jV1 = Read-JsonFile $outV1
$rowV1 = @($jV1.items)[0]
Assert-Equal 'credits'         $rowV1.unit        'v1: unit normalized on read'
Assert-Equal ([string]([char]0x79EF + [char]0x5206)) $rowV1.raw_unit 'v1: raw_unit backfilled'
Assert-Equal 'hy-3d'           $rowV1.callable_id 'v1: tencent callable_id backfilled'
Assert-Equal 'Tencent Hunyuan' $rowV1.vendor      'v1: vendor normalized on read'
Assert-Equal 'tencent'         ($jV1.stale -join ',') 'v1: old snapshot reported stale'

$outV1b = Join-Path $tmpV1 'bailian.json'
Assert-Equal 0 (Invoke-Cli @('list', '--channel', 'bailian', '--offline', '--json', '--out', $outV1b) $tmpV1) 'v1: bailian exit 0'
$jV1b = Read-JsonFile $outV1b
$rowV1b = @($jV1b.items)[0]
Assert-Equal '2026-12-31' $rowV1b.reset_at  'v1: bailian reset date migrated'
Assert-Equal ''           $rowV1b.expire_at 'v1: bailian expire_at cleared'

$outMissing = Join-Path $tmpV1 'missing.json'
Assert-Equal 2 (Invoke-Cli @('list', '--channel', 'volcengine', '--offline', '--json', '--out', $outMissing) $tmpV1) 'v1: missing channel exit 2'
$jMissing = Read-JsonFile $outMissing
Assert-Equal 'volcengine' ($jMissing.missing -join ',') 'v1: missing channel reported'

# ---------------------------------------------- summary: tightest semantics
$mixFull = New-QuotaRow -Channel 'x' -ModelId 'full-credits' -DisplayName 'full' -Vendor 'V' -State 'active' -Unit 'credits' -RawUnit 'credits' -Total 100 -Used 0 -Remaining 100
$mixHalf = New-QuotaRow -Channel 'x' -ModelId 'half-tokens' -DisplayName 'half' -Vendor 'V' -State 'active' -Unit 'tokens' -RawUnit 'tokens' -Total 1000 -Used 500 -Remaining 500
$mixDone = New-QuotaRow -Channel 'x' -ModelId 'nearly-done' -DisplayName 'nd' -Vendor 'V' -State 'active' -Unit 'images' -RawUnit 'images' -Total 10 -Used 1 -Remaining 9
$mixRows = @($mixFull, $mixHalf, $mixDone)
$mixSummary = @(Get-QuotaSummaryData -Items $mixRows -Channels @('x') -States (Get-QuotaStates))
Assert-Equal 'half-tokens' $mixSummary[0].tightest[0].model_id 'summary: tightest ranks by remaining share (not absolute)'
Assert-Equal 'nearly-done' $mixSummary[0].tightest[1].model_id 'summary: second tightest by remaining share'
Assert-Equal 50            $mixSummary[0].tightest[0].remaining_pct 'summary: tightest exposes the share'
Assert-Equal 'full-credits' $mixSummary[0].tightest[2].model_id 'summary: an untouched 100% pack ranks last'

$uRow = New-QuotaRow -Channel 'x' -ModelId 'no-unit' -DisplayName 'n' -Vendor 'V' -State 'active' -Unit '' -RawUnit '' -Total 10 -Used 0 -Remaining 10
$uSummary = @(Get-QuotaSummaryData -Items @($uRow) -Channels @('x') -States (Get-QuotaStates))
Assert-Equal '(unknown)' $uSummary[0].quota_by_unit[0].unit 'summary: rows without a unit get a labelled bucket'

# --------------------------------------------------- snapshot merge invariant
# Refreshing one channel must never rewrite another channel's rows or
# timestamp: that bug already shipped once, so it gets a direct test.
$mergeDir = Join-Path ([System.IO.Path]::GetTempPath()) ('quota_merge_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $mergeDir -Force | Out-Null
$mergePath = Join-Path $mergeDir 'quota_snapshot.json'
$seedRow = New-QuotaRow -Channel 'bailian' -ModelId 'qwen-max' -DisplayName 'Qwen Max' -Vendor 'Alibaba' -State 'active' -Unit 'tokens' -RawUnit 'token' -Total 1000 -Used 750 -Remaining 250 -CallableId 'qwen-max' -SyncedAt '2026-11-01T00:00:00+08:00'
Save-QuotaSnapshot -Path $mergePath -NewRows @($seedRow) -OkChannels @('bailian')
$seeded = Read-JsonFile $mergePath
$seeded.channel_meta.bailian.fetched_at = '2026-11-01T00:00:00+08:00'
Write-Utf8Json $mergePath $seeded

$newRow = New-QuotaRow -Channel 'tencent' -ModelId 'hy-3d' -DisplayName 'Hy3D' -Vendor 'Tencent Hunyuan' -State 'active' -Unit 'credits' -RawUnit 'credits' -Total 100 -Used 0 -Remaining 100 -CallableId 'hy-3d' -SyncedAt '2026-12-02T00:00:00+08:00'
Save-QuotaSnapshot -Path $mergePath -NewRows @($newRow) -OkChannels @('tencent')
$merged = Read-JsonFile $mergePath
Assert-Equal 2 $merged.item_count 'snapshot: merge keeps the untouched channel rows'
Assert-Equal '2026-11-01T00:00:00+08:00' $merged.channel_meta.bailian.fetched_at 'snapshot: merge preserves untouched fetched_at'
Assert-Equal 'tencent' (@($merged.refreshed) -join ',') 'snapshot: refreshed lists only the fetched channel'
$mergeText = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($mergePath))
Assert-True (-not $mergeText.Contains("`n  ")) 'snapshot: written compressed (no pretty-print indent)'

# ------------------------------------------------------- channel view rules
$cv = New-QuotaChannelView -Items @() -Requested @('bailian', 'volcengine') `
    -Meta @{ bailian = @{ fetched_at = (Get-Date).ToString('o'); rows = 0 } }
Assert-Equal 'bailian' ($cv.covered -join ',') 'view: fetched-but-empty channel is covered'
Assert-Equal 'volcengine' ($cv.missing -join ',') 'view: never-fetched channel is missing'
Assert-Equal 0 @($cv.stale).Count 'view: fresh meta is not stale'

# ------------------------------------------------ live path with stub CLIs
# Fixtures and --offline never spawn a process, which is exactly how a broken
# subprocess layer stayed green. These stubs put real qianwen/thcli/arkcli
# shims on PATH so every adapter runs through Invoke-Native for real.
$stubDir = Join-Path ([System.IO.Path]::GetTempPath()) ('quota_stub_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
foreach ($f in @('bailian_models.json', 'tencent_endpoints.json', 'tencent_models.json',
        'volc_free.json', 'volc_catalog.json')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "fixtures\$f") -Destination $stubDir
}

$thcliStub = @'
@echo off
if /i "%~1"=="auth" goto auth
if /i "%QUOTA_STUB_MODE%"=="tc_fail" goto fail
if /i "%QUOTA_STUB_MODE%"=="tc_hang" goto hang
if /i "%~1"=="endpoint" goto endpoint
if /i "%~1"=="models" goto models
goto fail
:auth
if /i "%QUOTA_STUB_MODE%"=="tc_fail" goto fail
echo {"authenticated":true}
exit /b 0
:endpoint
type "%~dp0tencent_endpoints.json"
exit /b 0
:models
type "%~dp0tencent_models.json"
exit /b 0
:hang
ping -n 30 127.0.0.1 >nul
exit /b 0
:fail
echo thcli: unauthorized 1>&2
exit /b 1
'@
$arkcliStub = @'
@echo off
if /i "%QUOTA_STUB_MODE%"=="vc_fail" goto fail
if /i "%~1"=="usage" goto free
if /i "%~1"=="models" goto catalog
goto fail
:free
type "%~dp0volc_free.json"
exit /b 0
:catalog
type "%~dp0volc_catalog.json"
exit /b 0
:fail
echo {"ok":false,"error":{"message":"AuthFailure"}} 1>&2
exit /b 1
'@
$qianwenStub = @'
$rest = @($args)
if ($rest -contains 'status') {
    if ($env:QUOTA_STUB_MODE -eq 'bq_unverified') {
        Write-Output '{"authenticated":true,"server_verified":false}'
        exit 0
    }
    Write-Output '{"authenticated":true,"server_verified":true}'
    exit 0
}
if ($rest -contains 'list') {
    if ($env:QUOTA_STUB_MODE -eq 'bq_unverified') { exit 1 }
    [Console]::Out.Write((Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot 'bailian_models.json')))
    exit 0
}
exit 1
'@
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $stubDir 'thcli.cmd'), $thcliStub, $utf8NoBom)
[System.IO.File]::WriteAllText((Join-Path $stubDir 'arkcli.cmd'), $arkcliStub, $utf8NoBom)
[System.IO.File]::WriteAllText((Join-Path $stubDir 'qianwen.ps1'), $qianwenStub, $utf8NoBom)

$oldPath = $env:PATH
$oldMode = $env:QUOTA_STUB_MODE
$oldTimeout = $env:QW_QUOTA_TIMEOUT_SEC
$oldParallel = $env:QW_QUOTA_PARALLEL
$env:PATH = $stubDir + ';' + $oldPath
$env:QUOTA_STUB_MODE = 'ok'
try {
    # This all-channel run goes through the parallel runspace path (2+ channels
    # and QW_QUOTA_PARALLEL unset); the sequential fallback is asserted below.
    $liveDir = Join-Path $stubDir 'report_ok'
    New-Item -ItemType Directory -Path $liveDir -Force | Out-Null
    $outLive = Join-Path $stubDir 'live.json'
    Assert-Equal 0 (Invoke-Cli @('list', '--json', '--out', $outLive) $liveDir) 'live: all three stubs exit 0'
    $jLive = Read-JsonFile $outLive
    Assert-Equal 'False' ([string]$jLive.offline) 'live: envelope is not offline'
    Assert-Equal 'bailian,tencent,volcengine' (@($jLive.covered) -join ',') 'live: all channels covered through real processes'
    Assert-Equal 10 ([int]$jLive.item_count) 'live: stub rows arrived from every adapter'
    Assert-True (Test-Path (Join-Path $liveDir 'quota_snapshot.json')) 'live: snapshot written from a live run'

    # Refresh ONE channel and prove the others survive untouched.
    $liveSnap = Join-Path $liveDir 'quota_snapshot.json'
    $ls = Read-JsonFile $liveSnap
    $ls.channel_meta.bailian.fetched_at = '2026-11-01T00:00:00+08:00'
    Write-Utf8Json $liveSnap $ls
    $outTc = Join-Path $stubDir 'live_tc.json'
    Assert-Equal 0 (Invoke-Cli @('list', '--channel', 'tencent', '--json', '--out', $outTc) $liveDir) 'live: single-channel refresh exit 0'
    $ls2 = Read-JsonFile $liveSnap
    Assert-Equal '2026-11-01T00:00:00+08:00' $ls2.channel_meta.bailian.fetched_at 'live: refreshing tencent keeps bailian fetched_at'
    Assert-True (@($ls2.items | Where-Object { $_.channel -eq 'bailian' }).Count -gt 0) 'live: refreshing tencent keeps bailian rows'

    # QW_QUOTA_PARALLEL=0: the sequential loop must produce the same result
    # as the parallel runspace path above.
    $env:QW_QUOTA_PARALLEL = '0'
    $seqDir = Join-Path $stubDir 'report_seq'
    New-Item -ItemType Directory -Path $seqDir -Force | Out-Null
    $outSeq = Join-Path $stubDir 'seq.json'
    Assert-Equal 0 (Invoke-Cli @('list', '--json', '--out', $outSeq) $seqDir) 'sequential: parallel-off live run exit 0'
    $jSeq = Read-JsonFile $outSeq
    Assert-Equal 'False' ([string]$jSeq.offline) 'sequential: envelope is not offline'
    Assert-Equal 'bailian,tencent,volcengine' (@($jSeq.covered) -join ',') 'sequential: all channels covered'
    Assert-Equal 10 ([int]$jSeq.item_count) 'sequential: same rows as the parallel path'
    Assert-True (Test-Path (Join-Path $seqDir 'quota_snapshot.json')) 'sequential: snapshot written too'
    $env:QW_QUOTA_PARALLEL = $oldParallel

    # --max-age: a snapshot covering every requested channel and fresh enough
    # is served from cache (offline=True, no child process); a stale one must
    # fall through to a live fetch.
    $cacheDir = Join-Path $stubDir 'report_cache'
    New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
    $outSeed = Join-Path $stubDir 'cache_seed.json'
    Assert-Equal 0 (Invoke-Cli @('list', '--json', '--out', $outSeed) $cacheDir) 'cache: seed live run exit 0'
    $outHit = Join-Path $stubDir 'cache_hit.json'
    Assert-Equal 0 (Invoke-Cli @('list', '--json', '--max-age', '10', '--out', $outHit) $cacheDir) 'cache: --max-age hit exit 0'
    $jHit = Read-JsonFile $outHit
    Assert-Equal 'True' ([string]$jHit.offline) 'cache: fresh snapshot served without a live fetch'
    Assert-Equal 10 ([int]$jHit.item_count) 'cache: hit returns every cached row'
    $cacheSnap = Join-Path $cacheDir 'quota_snapshot.json'
    $cs = Read-JsonFile $cacheSnap
    $agedStamp = (Get-Date).AddDays(-2).ToString('yyyy-MM-ddTHH:mm:sszzz')
    foreach ($p in $cs.channel_meta.PSObject.Properties) { $p.Value.fetched_at = $agedStamp }
    Write-Utf8Json $cacheSnap $cs
    $outMiss = Join-Path $stubDir 'cache_miss.json'
    Assert-Equal 0 (Invoke-Cli @('list', '--json', '--max-age', '10', '--out', $outMiss) $cacheDir) 'cache: stale snapshot goes live, exit 0'
    $jMiss = Read-JsonFile $outMiss
    Assert-Equal 'False' ([string]$jMiss.offline) 'cache: stale snapshot is not served'
    Assert-Equal 3 (Invoke-Cli @('list', '--offline', '--max-age', '10') $cacheDir) 'cache: --max-age rejects --offline'
    Assert-Equal 3 (Invoke-Cli @('channels', '--max-age', '10') $cacheDir) 'cache: --max-age rejects channels'
    Assert-Equal 3 (Invoke-Cli @('list', '--max-age', 'soon') $cacheDir) 'cache: --max-age rejects non-integers'

    # Expired credential: partial data + structured auth error, still exit 1.
    $env:QUOTA_STUB_MODE = 'tc_fail'
    $failDir = Join-Path $stubDir 'report_fail'
    New-Item -ItemType Directory -Path $failDir -Force | Out-Null
    $outFail = Join-Path $stubDir 'fail.json'
    Assert-Equal 1 (Invoke-Cli @('list', '--channel', 'tencent', '--json', '--out', $outFail) $failDir) 'live: auth failure exit 1'
    $jFail = Read-JsonFile $outFail
    Assert-Equal 'auth' (@($jFail.errors)[0].stage) 'live: auth failure staged as auth'
    Assert-True (@($jFail.errors)[0].remedy -like '*thcli auth login*') 'live: auth failure carries the login remedy'
    Assert-Equal 0 ([int]$jFail.item_count) 'live: auth failure still emits a valid envelope'

    # Hung CLI: must be killed at the timeout, not hang the caller.
    $env:QUOTA_STUB_MODE = 'tc_hang'
    $env:QW_QUOTA_TIMEOUT_SEC = '2'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $outTo = Join-Path $stubDir 'timeout.json'
    Assert-Equal 1 (Invoke-Cli @('list', '--channel', 'tencent', '--json', '--out', $outTo) $failDir) 'live: hung CLI exits 1'
    $sw.Stop()
    $jTo = Read-JsonFile $outTo
    Assert-Equal 'timeout' (@($jTo.errors)[0].stage) 'live: timeout staged as timeout'
    Assert-True ($sw.Elapsed.TotalSeconds -lt 30) 'live: timeout returns instead of hanging'
    $env:QW_QUOTA_TIMEOUT_SEC = $oldTimeout

    # Bailian: local token present but the online re-verification failing is a
    # transient fetch problem, NOT an expired credential. It must stay
    # stage=fetch and must not push a re-login (the false "please log in
    # again" prompt users see when the network blips).
    $env:QUOTA_STUB_MODE = 'bq_unverified'
    $outBq = Join-Path $stubDir 'bq_unverified.json'
    Assert-Equal 1 (Invoke-Cli @('list', '--channel', 'bailian', '--json', '--out', $outBq) $failDir) 'bailian: unverified run exits 1'
    $jBq = Read-JsonFile $outBq
    Assert-Equal 'fetch' (@($jBq.errors)[0].stage) 'bailian: server-verify blip stays stage=fetch'
    Assert-True (@($jBq.errors)[0].remedy -notlike '*auth login*') 'bailian: transient verify failure does not push re-login'

    # channels: one broken channel must not abort the probe of the others.
    $env:QUOTA_STUB_MODE = 'tc_fail'
    $outCh = Join-Path $stubDir 'channels.json'
    Assert-Equal 1 (Invoke-Cli @('channels', '--json', '--out', $outCh) $failDir) 'channels: a bad channel exits 1'
    $jCh = Read-JsonFile $outCh
    Assert-Equal 3 (@($jCh.channels).Count) 'channels: every channel still probed'
    Assert-Equal 'tencent' (@($jCh.errors)[0].channel) 'channels: failure mirrored into errors[]'
    Assert-Equal 'auth' (@($jCh.errors)[0].stage) 'channels: failure keeps its stage in errors[]'
    Assert-Equal 'auth' (@($jCh.channels | Where-Object { $_.channel -eq 'tencent' })[0].stage) 'channels: probe result exposes stage=auth (launcher popup filter)'
    Assert-True (@($jCh.channels | Where-Object { $_.channel -eq 'volcengine' -and $_.ok }).Count -eq 1) 'channels: healthy channel still ok'
} finally {
    $env:PATH = $oldPath
    $env:QUOTA_STUB_MODE = $oldMode
    $env:QW_QUOTA_TIMEOUT_SEC = $oldTimeout
    $env:QW_QUOTA_PARALLEL = $oldParallel
}

# Legacy scripts follow the same single-file report rule.
$legacyB = Get-Content (Join-Path $root 'legacy\bailian\quota_report.ps1') -Raw -Encoding UTF8
$legacyT = Get-Content (Join-Path $root 'legacy\tencent\thcli_quota_report.ps1') -Raw -Encoding UTF8
Assert-True ($legacyB.Contains("'quota_report.csv'")) 'legacy bailian: fixed csv name'
Assert-True (-not $legacyB.Contains("strftime('%H%M%S')")) 'legacy bailian: no timestamped fallback'
Assert-True ($legacyT.Contains("'thcli_quota_report.csv'")) 'legacy tencent: fixed csv name'
Assert-True (-not $legacyT.Contains('HHmmss')) 'legacy tencent: no timestamped fallback'

# -------------------------------------------------------------------- report
Write-Output ''
if ($script:failures -gt 0) {
    Write-Output ("FAILED: {0} of {1} checks" -f $script:failures, $script:checks)
    exit 1
}
Write-Output ("PASSED: {0} checks" -f $script:checks)
exit 0
