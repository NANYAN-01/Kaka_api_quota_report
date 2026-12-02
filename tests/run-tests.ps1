# run-tests.ps1 - dependency-free test suite (PowerShell 5.1).
# Run: powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1
# Exit code: 0 all checks passed, 1 any failure.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script:QuotaRoot = $root
. (Join-Path $root 'lib\common.ps1')
. (Join-Path $root 'lib\normalize.ps1')
. (Join-Path $root 'lib\registry.ps1')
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

function Read-JsonFile([string]$Path) {
    return ([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
}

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

Assert-Equal '2026-12-31' (ConvertTo-QuotaDate '2026-12-31T00:00:00+08:00') 'date: iso'
Assert-Equal '2026-01-05' (ConvertTo-QuotaDate '2026/1/5')                 'date: slash'
Assert-Equal ''           (ConvertTo-QuotaDate '2026-13')                  'date: short value safe'
Assert-Equal ''           (ConvertTo-QuotaDate '')                         'date: empty safe'

$mixed = ConvertFrom-MixedJson 'log {not json} {"a":{"b":1}} trailing'
Assert-Equal 1 $mixed.a.b 'json: nested object not mistaken for payload'

# ------------------------------------------------------------------- bailian
$bj = Read-Fixture 'bailian_models.json'
$brows = ConvertTo-BailianRows $bj -SyncedAt '2026-12-02T00:00:00+08:00'
Assert-Equal 3 $brows.Count 'bailian: only mapped statuses kept'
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
