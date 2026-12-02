# AGENTS.md

Windows-only PowerShell 5.1 toolkit that reads free-model quota from three cloud channels (bailian/qianwen, tencent/thcli, volcengine/arkcli) and can write CSV reports. No build step. Runtime dependency: the three CLIs on PATH. Tests are dependency-free.

## Verification

```powershell
# Test suite (fixtures + end-to-end CLI; ~10 s, no network)
powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1

# All channels healthy? exit 0 = green; exit 1 = failure with structured errors[] + remedy
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 channels --json
# Fast offline check (reads report/quota_snapshot.json, no network)
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 list --offline --json
# Full live pull, all three channels (~10–30 s)
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 summary --json
```

Exit codes for every command: `0` success · `1` channel failure (partial data + `errors[]`) · `2` no match · `3` usage error.

Legacy reports (~60 s, overwrite their single CSV; bats contain `pause`, so pipe input):

```powershell
cmd /c "echo.| legacy\bailian\run_bailian_report.bat"
cmd /c "echo.| legacy\tencent\run_thcli_report.bat"
```

## Hard rules

- **Read-only tool.** Never execute claim/buy/write commands (`thcli models free`, `arkcli plan buy`, key create, endpoint start/stop). Print the command for the user to run themselves — this is a standing user requirement.
- **`quota.ps1` stays at repo root.** `skills/Kaka_api_quota_report/SKILL.md` is injected into 9 agent skill dirs plus QwenWork's own copy (`~\.qwenworkcn\skills\kaka-api-quota-report`, hyphenated because QwenWork rejects underscores), all with the absolute path `E:\Task\task09\quota.ps1`; moving the script silently breaks all of them.
- **`legacy/**` is legacy.** Keep changes minimal and housekeeping-only (no schema/feature work). Legacy scripts must also write one fixed CSV and overwrite it — no dated or timestamped copies, and a locked file is a hard error. They resolve output via `$PSScriptRoot\report`, so moving one moves its report into `legacy/<channel>/report/`; `.gitignore`'s `report/` rule matches at any depth.
- **`data/` is local-only and must never be committed.** It holds one-off snapshots and an xlsx whose notes contain a personal account name/id. The whole directory is gitignored; use `quota.ps1 export` for shareable output.
- **CSV reports are single-file.** `export` writes `report/quota_export.csv` and atomically overwrites it on every successful run; do not reintroduce timestamped filenames or "save a copy" fallbacks (an open Excel lock is a hard error, exit 3).
- Stay PowerShell 5.1-compatible: no ternary `? :`, no `&&`/`||` pipeline chaining.
- Channel metadata lives **only** in `lib/registry.ps1`; unit/vendor/date normalization lives **only** in `lib/normalize.ps1`. Do not re-add per-adapter copies.

## PowerShell 5.1 encoding (the recurring trap)

- Our stdout is UTF-8, but a parent PowerShell session decodes piped output with its own `[Console]::OutputEncoding` (GBK on Chinese Windows) → CJK mojibake and JSON parse failures (it can even eat a closing quote). Before piping, set `[Console]::OutputEncoding=[Text.Encoding]::UTF8`, or use `--out file.json` (writes UTF-8 without BOM; stdout then prints only the path) and read the file with an explicit encoding.
- Never `2>&1` a native CLI that prints JSON — PS 5.1 interleaves ErrorRecords and shreds it. `lib/common.ps1`'s `Invoke-Native` captures stdout/stderr to separate temp files; extend that instead of adding `2>&1` call sites.
- arkcli reports failures as JSON **on stderr** — channel adapters must parse both streams.
- `Export-Csv`/`Set-Content -Encoding UTF8` emit a BOM in PS 5.1. Use `Write-QuotaTextFile` (no BOM) for JSON/snapshots; BOM is intended only for Excel-facing CSVs (`export`).

## Snapshot semantics (schema 2)

`report/quota_snapshot.json` merges **per channel**: a live run refreshes only channels that succeeded (`refreshed[]`, per-channel `channel_meta[].fetched_at`); channels whose fetch failed keep their last-known-good rows. `--offline` reads that merged view, honours `--channel`, and reports `covered[]`, `missing[]`, `stale[]` (>24 h). Schema-1 snapshots are migrated on read (`ConvertTo-CurrentQuotaRow`). Writes are atomic (`Write-QuotaTextFile`); do not turn this back into a whole-file overwrite, that bug already shipped and was fixed.

## Skill sync

Editing `skills/Kaka_api_quota_report/SKILL.md` does **not** propagate to the 10 injected copies (9 agents + QwenWork). Run:

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1            # copy
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1 -VerifyOnly # check
```

The skill was renamed `quota` → `Kaka_api_quota_report`; no `skills/quota/` directory should ever exist again.

## Other gotchas

- `thcli auth status` / `qianwen auth status` can fail transiently and self-heal minutes later; re-run `quota.ps1 channels` before concluding credentials expired.
- `git push` writes progress to stderr, so PowerShell wraps it in `NativeCommandError` noise — the push still succeeds. Verify with `git ls-remote origin main`.
- Docs: root `README.md` is English, `docs/*_zh.md` are Chinese — match the file you edit. CLI contract details live in `docs/README_quota_zh.md` and the SKILL; keep this file to facts those two don't already state.
