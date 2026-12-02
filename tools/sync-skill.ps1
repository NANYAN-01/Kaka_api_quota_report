# sync-skill.ps1 - copy or verify the agent skill in every installed skills dir.
#
# The repo copy skills\Kaka_api_quota_report\SKILL.md does NOT propagate on its
# own. Run this after editing it:
#
#   powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1
#   powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1 -VerifyOnly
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

if (-not $Targets -or $Targets.Count -eq 0) {
    $pattern = Join-Path $env:USERPROFILE '*\skills\Kaka_api_quota_report'
    $Targets = @(Get-ChildItem -Path $pattern -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { $_.FullName })
}
if ($Targets.Count -eq 0) { throw 'no target skill directories found' }

$srcHash = (Get-FileHash $src -Algorithm SHA256).Hash
$same = 0; $updated = 0; $diff = 0; $missing = 0

foreach ($t in $Targets) {
    $dst = Join-Path $t 'SKILL.md'
    if (-not (Test-Path $dst)) {
        if ($VerifyOnly) { Write-Output "MISSING  $t"; $missing++; continue }
        Copy-Item -LiteralPath $src -Destination $dst -Force
        Write-Output "CREATED  $t"
        $updated++
        continue
    }
    $h = (Get-FileHash $dst -Algorithm SHA256).Hash
    if ($h -eq $srcHash) { Write-Output "OK       $t"; $same++; continue }
    if ($VerifyOnly) { Write-Output "DIFF     $t"; $diff++; continue }
    Copy-Item -LiteralPath $src -Destination $dst -Force
    Write-Output "UPDATED  $t"
    $updated++
}

Write-Output ''
Write-Output ("targets={0} ok={1} updated={2} diff={3} missing={4}" -f $Targets.Count, $same, $updated, $diff, $missing)
if ($VerifyOnly -and ($diff + $missing) -gt 0) { exit 1 }
exit 0
