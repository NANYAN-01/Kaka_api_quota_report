# AGENTS.md

Windows-only PowerShell 5.1 toolkit that reads free-model quota from three cloud channels (bailian/qianwen, tencent/thcli, volcengine/arkcli) and can write CSV reports. No build step. Runtime dependency: the three CLIs on PATH. Tests are dependency-free.

## Verification

```powershell
# Test suite (fixtures + PATH stubs + end-to-end CLI; ~20 s, no network)
powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1

# All channels healthy? exit 0 = green; exit 1 = failure with structured errors[] + remedy
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 channels --json
# Fast offline check (reads report/quota_snapshot.json, no network)
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 list --offline --json
# Full live pull, all three channels (~10–15 s; channels are fetched in parallel)
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 summary --json
```

Exit codes for every command: `0` success · `1` channel failure (partial data + `errors[]`) · `2` no match · `3` usage error.

Legacy reports (~60 s, overwrite their single CSV; bats contain `pause`, so pipe input):

```powershell
cmd /c "echo.| legacy\bailian\run_bailian_report.bat"
cmd /c "echo.| legacy\tencent\run_thcli_report.bat"
```

## Double-click launcher

`run_quota.bat` delegates to `tools\run-interactive.ps1`: no args means
`export --max-age 5` (writes `report\quota_export.csv`, prints the path plus a
`summary --offline` recap; a snapshot younger than 5 minutes is served from
cache, override with `QW_QUOTA_MAX_AGE_MIN`). On success the console window
closes itself immediately; only a failing run pauses with "Press Enter to
close" (standing user request — valid credentials must not wait for Enter).
quota.ps1 runs **in-process** (`& $cli`, its `exit N`
returns control) — only the quiet health checks spawn a child. The command runs
**first**, so a valid credential costs no extra round trip. Only when it exits 1
does the wrapper run `channels --json`; only channels reported with
`stage=auth` are login candidates, and they must fail a **second probe** (3 s
later) before the wrapper opens that channel's `login` command from
`lib/registry.ps1` in a new visible window (`New-QuotaLoginLaunch` in
`lib/common.ps1`), waits for Enter, then re-runs the command once. Non-auth
failures print their remedy instead. `quota.ps1` itself never opens windows.
Set `QW_QUOTA_NO_PAUSE=1` for unattended calls.

## Hard rules

- **Read-only tool.** Never execute claim/buy/write commands (`thcli models free`, `arkcli plan buy`, key create, endpoint start/stop). Print the command for the user to run themselves — this is a standing user requirement. Explicit user-requested exception: the double-click launcher (`run_quota.bat` → `tools\run-interactive.ps1`) may open an interactive `auth login` window for a channel whose health check fails. `quota.ps1` and every agent-facing path still only print remedies; no cloud write command is ever auto-executed.
- **`quota.ps1` stays at repo root.** `skills/Kaka_api_quota_report/SKILL.md` is injected into 9 agent skill dirs plus QwenWork's own copy (`~\.qwenworkcn\skills\kaka-api-quota-report`, hyphenated because QwenWork rejects underscores), all with the absolute path `E:\Task\task09\quota.ps1`; moving the script silently breaks all of them.
- **`legacy/**` is legacy.** Keep changes minimal and housekeeping-only (no schema/feature work). Legacy scripts must also write one fixed CSV and overwrite it — no dated or timestamped copies, and a locked file is a hard error. They resolve output via `$PSScriptRoot\report`, so moving one moves its report into `legacy/<channel>/report/`; `.gitignore`'s `report/` rule matches at any depth.
- **`data/` is local-only and must never be committed.** It holds one-off snapshots and an xlsx whose notes contain a personal account name/id. The whole directory is gitignored; use `quota.ps1 export` for shareable output.
- **CSV reports are single-file.** `export` writes `report/quota_export.csv` and atomically overwrites it on every successful run; do not reintroduce timestamped filenames or "save a copy" fallbacks (an open Excel lock is a hard error, exit 3).
- Stay PowerShell 5.1-compatible: no ternary `? :`, no `&&`/`||` pipeline chaining.
- Channel metadata lives **only** in `lib/registry.ps1`; unit/vendor/date normalization lives **only** in `lib/normalize.ps1`. Do not re-add per-adapter copies.

## PowerShell 5.1 encoding (the recurring trap)

- Our stdout is UTF-8, but a parent PowerShell session decodes piped output with its own `[Console]::OutputEncoding` (GBK on Chinese Windows) → CJK mojibake and JSON parse failures (it can even eat a closing quote). Before piping, set `[Console]::OutputEncoding=[Text.Encoding]::UTF8`, or use `--out file.json` (writes UTF-8 without BOM; stdout then prints only the path) and read the file with an explicit encoding.
- Never `2>&1` a native CLI that prints JSON — PS 5.1 interleaves ErrorRecords and shreds it. `lib/common.ps1`'s `Invoke-Native` captures stdout/stderr through separate async stream reads (`ReadToEndAsync`, UTF-8, stdin closed); extend that instead of adding `2>&1` call sites. `.cmd`/`.bat` children run via `cmd.exe /s /c "<whole command>"` — keep the `/s` wrapper, plain `/c` strips the outer quotes of a quoted shim path and breaks as soon as an argument needs quoting.
- arkcli reports failures as JSON **on stderr** — channel adapters must parse both streams.
- `Export-Csv`/`Set-Content -Encoding UTF8` emit a BOM in PS 5.1. Use `Write-QuotaTextFile` (no BOM) for JSON/snapshots; BOM is intended only for Excel-facing CSVs (`export`).

## Subprocess layer (the other recurring trap)

- **Never use `Start-Process` to run a CLI.** PS 5.1 builds a case-sensitive
  environment dictionary for the child and throws `Item has already been added.
  Key in dictionary: 'HTTPS_PROXY'` whenever the parent defines both
  `HTTP_PROXY` and `http_proxy` (CI runners, Docker, sandbox proxies, Git-Bash
  interop shells). The child never starts, so every live command fails while
  fixture/`--offline` tests stay green — that exact bug shipped once. Use
  `Invoke-Native` (`ProcessStartInfo`, `UseShellExecute = $false`, streams read
  async, stdin closed) and never touch `EnvironmentVariables`, so the child
  simply inherits the parent block.
- Every child runs under `QW_QUOTA_TIMEOUT_SEC` (default 180 s) and reports
  `stage = timeout`. On timeout the tree is walked through `Win32_Process` and
  killed — `taskkill.exe` is blocked in some locked-down environments.
- `Start-QuotaLoginWindow` is the single `UseShellExecute = $true` call site:
  it needs its own console window, and ShellExecute does not build the
  offending dictionary.

## Snapshot semantics (schema 2)

`report/quota_snapshot.json` merges **per channel**: a live run refreshes only channels that succeeded (`refreshed[]`, per-channel `channel_meta[].fetched_at`); channels whose fetch failed keep their last-known-good rows. `--offline` reads that merged view, honours `--channel`, and reports `covered[]`, `missing[]`, `stale[]` (>24 h, or `QW_QUOTA_STALE_HOURS`). Schema-1 snapshots are migrated on read (`ConvertTo-CurrentQuotaRow`). Writes are atomic (`Write-QuotaTextFile`) and `-Compress`ed; do not turn this back into a whole-file overwrite, that bug already shipped and was fixed. The merge invariant now has a direct test (`tests\run-tests.ps1`: seed one channel, refresh another, assert the first one's rows and `fetched_at` survive).

## Skill sync

Editing `skills/Kaka_api_quota_report/SKILL.md` does **not** propagate to the 10 injected copies (9 agents + QwenWork). Run:

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1            # copy
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1 -VerifyOnly # check
```

The skill was renamed `quota` → `Kaka_api_quota_report`; no `skills/quota/` directory should ever exist again.

## Other gotchas

- The suite's `PATH` stubs (`qianwen.ps1`, `thcli.cmd`, `arkcli.cmd` written to a
  temp dir) are the **only** coverage of the real subprocess path. Keep them in
  sync when you change `Invoke-Native`, shim handling or an adapter's argument
  shape; without them a broken process layer is invisible again. `qianwen.ps1`
  deliberately has **no** `.cmd` twin so the `.ps1` branch stays covered; the
  twin-preference itself (npm installs `.ps1`+`.cmd` side by side, and a nested
  `powershell.exe` costs ~1 s per call) has its own `qwtwin` stub test.
- Multi-channel live runs fetch concurrently: one in-process runspace per
  channel (`Start-QuotaRunspace`/`Get-QuotaRunspaceResults` in `lib/common.ps1`),
  wall time ~max(channels). `QW_QUOTA_PARALLEL=0` (or a single `--channel`)
  uses the sequential loop; both paths are asserted equal in the suite. The
  outer wait is bounded by `3 × QW_QUOTA_TIMEOUT_SEC + 60` so parallel mode is
  never stricter than a channel's legitimate worst case (~3 sequential CLI
  calls, each with the full per-call timeout). The
  runspace re-dot-sources the libs, returns one flat wrapper object per channel
  and duck-types `QuotaChannelException` via its `Stage`/`Remedy` properties —
  keep it that way (class types do not cross scope boundaries reliably).
  Watch the two array traps that already bit once: functions returning
  `,@(...)` must be enumerated with `foreach`, not collected with `@()`, and
  adapter results must be **assigned** before wrapping (`$r = & $fn; @($r)`),
  because `@( & $fn )` nests the comma-wrapped array into one element.
- `--max-age <minutes>` (default via `QW_QUOTA_MAX_AGE_MIN`) serves the
  snapshot when it covers every requested channel and all `fetched_at` are
  within the window; envelope reports it as `offline=true` plus
  `filter.max_age_min`. list/summary/export only; rejected with exit 3 next to
  `--offline` or on other commands.
- `channels` must probe every channel: a failing auth probe used to abort the
  whole command with no output and an empty `errors[]` (while exiting 1). Each
  probe is now contained and failures are mirrored into `errors[]`.
- `thcli auth status` / `qianwen auth status` can fail transiently and self-heal minutes later; re-run `quota.ps1 channels` before concluding credentials expired. That is why bailian/tencent fetch first and only probe auth when the fetch fails, why qianwen's `authenticated=true, server_verified=false` is classified as a **non-definitive** `stage=fetch` blip (never "log in again"), and why the double-click launcher re-probes `stage=auth` suspects once before popping a login window. Auth infos carry a `stage` field; `channels` mirrors it into `channels[]` and `errors[]`.
- `git push` writes progress to stderr, so PowerShell wraps it in `NativeCommandError` noise — the push still succeeds. Verify with `git ls-remote origin main`.
- Docs: root `README.md` is **Chinese** (GitHub renders it on the repo front page — keep it that way) and `README_en.md` is its English mirror — edit both when project-level behavior changes; `docs/*_zh.md` are the deep Chinese references. CLI contract details live in `docs/README_quota_zh.md` and the SKILL; keep this file to facts those two don't already state.
