# Free Quota Tools (QianWen / Tencent / Volcengine)

Read-only quota reporting for three free-model channels: **Alibaba Bailian
(QianWen)**, **Tencent Cloud TokenHub** and **Volcengine ARK**. One command,
one schema, one exit-code contract. It never claims quota, buys plans or
changes credentials; when a write is needed it prints the command for you.

## Quick start

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 summary        # one-screen overview
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 list --json    # per-model rows (agent-friendly)
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 channels       # CLI/login health check
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 export         # CSV snapshot
```

`run_quota.bat summary` works too (thin wrapper, forwards all arguments).

Chinese guide: [`docs/README_quota_zh.md`](docs/README_quota_zh.md) ·
Agent skill: [`skills/Kaka_api_quota_report/SKILL.md`](skills/Kaka_api_quota_report/SKILL.md)

## Commands

| Command | Output |
|---|---|
| `list` | unified rows (default sort: urgency, then remaining ascending) |
| `summary` | per-channel counts, totals per unit, claimable models, three tightest |
| `channels` | CLI path, login state, remedy per channel |
| `export` | filtered rows as CSV (UTF-8 with BOM, Excel-friendly); default `report/quota_export.csv`, overwritten each run |
| `help` / `version` | self-describing help / CLI + schema version |

Options: `--channel` (`bailian|tencent|volcengine|all` plus aliases `qianwen/qw`,
`thcli/tc`, `ark/volc`), `--state`, `--limit` (list/export only), `--json`,
`--offline`, `--out`, `--format` (`csv`).

Exit codes: `0` success · `1` channel failure (partial data + `errors[]`) ·
`2` no matching rows · `3` usage/runtime error.

## Schema (`schema_version: 2`)

Every row uses the same fields:

| Field | Meaning |
|---|---|
| `channel` | `bailian` / `tencent` / `volcengine` |
| `model_id` | platform model / endpoint id |
| `display_name`, `vendor` | display name; canonical vendor (`Unknown` when not reported) |
| `state` | `claimable` `active` `exhausted` `expired` `unavailable` |
| `unit` | canonical unit: `tokens` / `images` / `characters` / `seconds` / `credits` / `requests` |
| `raw_unit` | the platform's original unit string, never rewritten |
| `total` / `used` / `remaining` | quota numbers (claimable rows have `null` used/remaining) |
| `expire_at` | true expiry date `YYYY-MM-DD`, empty if the platform reports none |
| `reset_at` | quota reset date (Bailian reports a reset cycle, not an expiry) |
| `callable_id` | id to actually call (Volcengine adds a version suffix; Tencent = `model_id`) |
| `synced_at` | platform sync time when available, otherwise fetch time |

State mapping and precedence are explicit:

| State | Bailian | Tencent | Volcengine |
|---|---|---|---|
| `claimable` | — | free trial available, not claimed | — |
| `active` | `valid` | endpoint `ACTIVE` with quota | `Available` and remaining > 0 |
| `exhausted` | `exhaust` | `StopReason=FREE_QUOTA_EXHAUSTED` | remaining <= 0 |
| `expired` | `expire` | — | — |
| `unavailable` | — | endpoint not `ACTIVE` | state != `Available` |

`exhausted` wins over `unavailable` when both are true: spent quota explains
why the endpoint stopped. Bailian reports no availability signal.

## Offline snapshots

Every live `list` / `summary` / `export` merges its result into
`report/quota_snapshot.json` **per channel**. `--offline` reads it and:

- honours `--channel` (it used to return every cached channel);
- reports `covered[]`, `missing[]` (requested but never fetched) and
  `stale[]` (older than 24 h) in the JSON envelope;
- migrates schema-1 snapshots on read (raw unit, reset date, Tencent
  `callable_id`) so offline output matches a live run.

Snapshot writes are atomic (temp file + move), so an interrupted run cannot
corrupt the cache.

## Tests and CI

No dependencies, no install step:

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1
```

The suite maps fixture JSON through each channel adapter and drives the CLI
end-to-end (offline filtering, exit codes, BOM rules, schema-1 migration).
`.github/workflows/ci.yml` parses every `.ps1` and runs the suite on
`windows-latest` with Windows PowerShell 5.1.

## Project structure

```
quota.ps1                     entry point (must stay at repo root: SKILL.md hardcodes it)
lib\common.ps1                encoding, subprocess capture, atomic writes, schema, sorting
lib\normalize.ps1             unit / vendor / date normalization + schema migration
lib\registry.ps1              single channel registry: aliases, CLI names, dispatch, help
lib\channel_{bailian,tencent,volcengine}.ps1   fetch + pure row mapping
skills\Kaka_api_quota_report\SKILL.md          agent contract
tools\sync-skill.ps1          copy/verify the skill in every agent skills dir
tests\run-tests.ps1           dependency-free suite + fixtures
docs\                         guides (Chinese) and CLI reference links
legacy\                       single-channel scripts (single-file CSV; see below)
report\                       generated output (gitignored)
```

## Legacy scripts

`legacy/bailian` and `legacy/tencent` are the original single-channel report
scripts. They still work, keep a single fixed CSV per tool (overwritten each
run) and are no longer developed. Use `quota.ps1 export` for new work. Guides:
[`docs/README_bailian_zh.md`](docs/README_bailian_zh.md),
[`docs/README_thcli_zh.md`](docs/README_thcli_zh.md).

## Encoding

CLI stdout is UTF-8. A parent PowerShell session decodes piped output with
its own `[Console]::OutputEncoding` (GBK on Chinese Windows) and can mangle CJK
or break JSON, so use `--out <path>` when capturing from PowerShell, or set
`[Console]::OutputEncoding = [Text.Encoding]::UTF8` first. `--out` writes
UTF-8 **without** BOM; `export` writes UTF-8 **with** BOM for Excel.
