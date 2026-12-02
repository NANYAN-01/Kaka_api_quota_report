# Free Quota Tools (QianWen / Tencent / Volcengine)

## Unified CLI (start here)

`quota.ps1` queries free model quota across all three platforms with one
command, one schema and one exit-code contract (human table by default,
`--json` for agents):

```powershell
powershell -ExecutionPolicy Bypass -File quota.ps1 summary        # one-screen overview
powershell -ExecutionPolicy Bypass -File quota.ps1 list --json    # per-model rows (agent-friendly)
powershell -ExecutionPolicy Bypass -File quota.ps1 channels       # CLI/login health check (read-only)
```

Docs: [`README_quota_zh.md`](README_quota_zh.md) (Chinese) ·
Agent skill: [`skills/quota/SKILL.md`](skills/quota/SKILL.md)

Read-only: it never claims quota, buys plans or changes credentials.

---

# QianWen Free Quota Daily Report (legacy single-channel script)

A small PowerShell tool that pulls the QianWen model list via the `qianwen` CLI,
keeps only models with a **valid** free quota (same count as the official
website), and writes a daily CSV report.

## Files

| File | Purpose |
|------|---------|
| `run_bailian_report.bat` | Double-click launcher (pure ASCII, no encoding issues) |
| `quota_report.ps1` | Main script: auth check, data fetch, CSV generation |
| `report/quota_report_YYYY-MM-DD.csv` | Daily CSV report (UTF-8 with BOM, opens cleanly in Excel) |
| `report/run.log` | Run log with timestamps |

## Requirements

- Windows with PowerShell 5.1+
- Python 3 (`python` on PATH) — used for JSON parsing and CSV writing
- `qianwen` CLI installed at `D:\npm-global\qianwen.ps1`
- A valid QianWen account (device-flow login)

## Usage

Double-click `run_report.bat`. That's it.

On success the window closes automatically. On failure it stays open so
you can read the error (the same details are always written to
`report/run.log`).

- If the token is still valid, the report is generated immediately.
- If the token expired, the script opens the authorization page in your
  browser automatically; confirm or scan there and the script continues
  (up to 2 attempts, 240 s each).
- The window stays open after completion so you can read the result.

You can also run it from a terminal:

```powershell
powershell -ExecutionPolicy Bypass -File .\quota_report.ps1
```

## What the report contains

Only models whose `free_tier.quota.status` is `valid` (available quota,
matches the official website). Columns:

- `ModelID` — model identifier
- `Remaining` — remaining free quota (with unit)
- `Total` — total free quota (with unit)
- `UsedPct` — percentage used
- `ResetDate` — quota reset date (yyyy-MM-dd)

Models with `expire` (quota period ended) or `exhaust` (fully used) status
are filtered out.

## Notes

- If the CSV is locked by Excel when a re-run happens, the script writes a
  timestamped copy instead (e.g. `quota_report_2026-09-30_120254.csv`).
- Only English (ASCII) filenames are used everywhere to avoid code-page /
  encoding problems with `cmd.exe` and PowerShell.
- Exit codes: `0` success, `1` auth failure, `2` no valid models,
  `3` unexpected error.
