# sync-skill.ps1 - copy or verify the agent skill in every installed skills dir.
#
# The repo copy skills\Kaka_api_quota_report\SKILL.md does NOT propagate on its
# own. Run this after editing it:
#
#   powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1
#   powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1 -VerifyOnly
#
# QwenWork requires lowercase-hyphen skill names, so its own copy is written as
# kaka-api-quota-report with only the frontmatter `name` rewritten. All other
# agents keep the original Kaka_api_quota_report name.
#
# Exit codes: 0 synced / verified, 1 differences found in -VerifyOnly mode.

param(
    [switch]$VerifyOnly,
    [string[]]$Targets
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$src = Join-Path $root 'skills\Kaka_api_quota_report\SKILL.md'
if (-not (Test-Path $src)) { throw "source skill not found: $src" }

function Get-NormalizedText([string]$Text) {
    return ($Text -replace "`r`n", "`n")
}

$srcText = Get-NormalizedText ([System.IO.File]::ReadAllText($src, [System.Text.Encoding]::UTF8))
$qwenworkText = $srcText -replace '(?m)^name: Kaka_api_quota_report\s*$', 'name: kaka-api-quota-report'

# target = @{ Path = <skill dir>; Mode = 'copy' | 'qwenwork' }
$entries = @()
if (-not $Targets -or $Targets.Count -eq 0) {
    $pattern = Join-Path $env:USERPROFILE '*\skills\Kaka_api_quota_report'
    $Targets = @(Get-ChildItem -Path $pattern -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { $_.FullName })
}
foreach ($t in $Targets) { $entries += @{ Path = $t; Mode = 'copy' } }

# QwenWork's personal skills dir always uses the transformed name.
$qwRoot = Join-Path $env:USERPROFILE '.qwenworkcn\skills'
if (Test-Path $qwRoot) {
    $entries += @{ Path = (Join-Path $qwRoot 'kaka-api-quota-report'); Mode = 'qwenwork' }
}

if ($entries.Count -eq 0) { throw 'no target skill directories found' }

$same = 0; $updated = 0; $diff = 0; $missing = 0

foreach ($e in $entries) {
    $dst = Join-Path $e.Path 'SKILL.md'
    $label = if ($e.Mode -eq 'qwenwork') { "$($e.Path)  [name: kaka-api-quota-report]" } else { $e.Path }
    $expected = if ($e.Mode -eq 'qwenwork') { $qwenworkText } else { $srcText }

    if (-not (Test-Path $dst)) {
        if ($VerifyOnly) { Write-Output "MISSING  $label"; $missing++; continue }
        New-Item -ItemType Directory -Path $e.Path -Force | Out-Null
        if ($e.Mode -eq 'qwenwork') {
            [System.IO.File]::WriteAllText($dst, $expected, (New-Object System.Text.UTF8Encoding($false)))
        } else {
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }
        Write-Output "CREATED  $label"
        $updated++
        continue
    }

    $actual = Get-NormalizedText ([System.IO.File]::ReadAllText($dst, [System.Text.Encoding]::UTF8))
    if ($actual -ceq $expected) { Write-Output "OK       $label"; $same++; continue }
    if ($VerifyOnly) { Write-Output "DIFF     $label"; $diff++; continue }

    if ($e.Mode -eq 'qwenwork') {
        [System.IO.File]::WriteAllText($dst, $expected, (New-Object System.Text.UTF8Encoding($false)))
    } else {
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
    Write-Output "UPDATED  $label"
    $updated++
}

Write-Output ''
Write-Output ("targets={0} ok={1} updated={2} diff={3} missing={4}" -f $entries.Count, $same, $updated, $diff, $missing)
if ($VerifyOnly -and ($diff + $missing) -gt 0) { exit 1 }
exit 0
