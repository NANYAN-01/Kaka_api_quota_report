---
name: Kaka_api_quota_report
description: 统一查询三家云平台的免费模型额度（阿里百炼/千问、腾讯 TokenHub、火山方舟 ARK）。当用户问"我还有哪些免费模型额度"、"哪家额度快用完了"、"可以领哪些免费模型"、"额度汇总/体检"时使用。只读，不领取、不购买、不修改任何配置。支持 JSON 输出与结构化退出码，适合 Agent 调用。
---

# quota — 三渠道免费额度统一查询

一次调用拿到三个平台的免费额度明细：字段统一、单位统一、状态统一，可横向对比。
CLI 版本 2.2.0，JSON 信封 `schema_version: 2`。三渠道默认**并行**抓取；
配合 `--max-age` 可让重复查询走快照缓存（约 1 秒）。

## 命令

入口（绝对路径，任何工作目录下都可直接调用）：

```
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 <command> [options]
```

| 命令 | 用途 | 典型场景 |
|---|---|---|
| `summary` | 每渠道行数/状态分布/按单位合计/最紧张模型（按剩余**占比**升序） | **最常用**，一屏回答"我还有多少额度" |
| `list` | 统一 Schema 的逐模型明细 | 要具体模型列表时 |
| `channels` | CLI 是否安装、是否登录（纯只读） | 报错"查不了"时先跑这个定位 |
| `export` | 筛选结果写 CSV（UTF-8 带 BOM）；默认 `report\quota_export.csv`，每次覆盖只留最新一份 | 用户要表格/报表文件时 |
| `version` | CLI 版本 + 快照 schema 版本 | 排障、确认行为 |
| `help` | 自解释帮助（含渠道别名） | — |

## 选项

- `--channel <c>`：`bailian` / `tencent` / `volcengine` / `all`（默认 `all`）。别名：`qianwen|qw`→bailian、`thcli|tc`→tencent、`ark|volc`→volcengine
- `--state <s>`：`claimable | active | exhausted | expired | unavailable`，逗号分隔
- `--limit <n>`：排序后取前 n 行，仅 `list` / `export` 支持；`summary` 传了会退出 3
- `--json`：输出 JSON 信封（**Agent 请始终带这个**）；`export` 不支持
- `--offline`：读上次快照 `report/quota_snapshot.json`（毫秒级，遵守 `--channel`）
- `--max-age <n>`：所有请求渠道的快照都不超过 n 分钟 → 直接读快照（信封 `offline=true`），否则实时抓取。适合"刚查过又想再查"的场景；仅 `list`/`summary`/`export`，与 `--offline` 互斥
- `--out <path>`：数据命令写 UTF-8 无 BOM 文件、stdout 只回路径；`export` 时为 CSV 目标

调优用环境变量，不影响契约：`QW_QUOTA_TIMEOUT_SEC`（单次 CLI 硬超时，默认 180 秒）、
`QW_QUOTA_STALE_HOURS`（快照过期阈值，默认 24）、`QW_QUOTA_MAX_AGE_MIN`（`--max-age` 默认值）、
`QW_QUOTA_PARALLEL`（设 `0` 串行抓取渠道，默认并行）、`QW_QUOTA_REPORT_DIR`（重定向输出）。

## 编码契约（PowerShell 消费者必读）

CLI 的 stdout 字节流是 **UTF-8**。用 PowerShell 管道捕获时，父会话按自己的
`[Console]::OutputEncoding` 解码（中文 Windows 默认 GBK），CJK 会变乱码、甚至吃掉引号导致 JSON 解析失败。

```powershell
# A. 最省心：--out 落盘，完全绕开控制台解码（推荐）
powershell -File quota.ps1 summary --json --out report\last.json
$j = [IO.File]::ReadAllText('report\last.json', [Text.Encoding]::UTF8) | ConvertFrom-Json

# B. 捕获管道前先设 UTF8
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$j = (powershell -File quota.ps1 summary --json) -join "`n" | ConvertFrom-Json

# C. 非 PowerShell（Node/Python/Agent 运行时）：直接按 UTF-8 解码 stdout，无此问题
```

## 退出码契约

| code | 含义 | Agent 应当 |
|---|---|---|
| 0 | 成功 | 正常解析 |
| 1 | 有渠道失败（部分数据 + `errors[]`） | 读 `errors[].remedy`，把修复命令转告用户，不要自动执行 |
| 2 | 无匹配数据 | 回答"没有符合该筛选的数据" |
| 3 | 用法/运行时错误 | 检查参数或看 stderr |

`errors[].stage` 取值：`auth`（凭证失效，需用户登录）、`fetch`（命令失败，含网络抖动、
千问在线复核失败等临时问题——**不要**据此让用户重新登录）、
`parse`（输出不是预期 JSON）、`timeout`（CLI 卡住，已被超时清理）。
`channels` 命令同样填充 `errors[]`，且单个渠道失败不会中断其余渠道的探测；
其 `channels[]` 每项也带 `stage` 字段，只有 `stage=auth` 才代表真的需要登录。

## JSON 信封（schema 2）

```json
{
  "schema_version": 2,
  "generated_at": "2026-12-02T09:37:25+08:00",
  "offline": false,
  "channels": ["bailian", "tencent", "volcengine"],
  "covered": ["bailian", "tencent", "volcengine"],
  "missing": [],
  "stale": [],
  "channel_meta": {
    "tencent": { "fetched_at": "2026-12-02T09:37:25+08:00", "rows": 75, "age_hours": 0, "stale": false }
  },
  "errors": [],
  "item_count": 206,
  "items": [{
    "channel": "volcengine", "model_id": "doubao-seed-2-0-lite",
    "display_name": "Doubao-Seed-2.0-lite", "vendor": "ByteDance",
    "state": "active", "unit": "tokens", "raw_unit": "tokens",
    "total": 500000, "used": 15638, "remaining": 484362,
    "expire_at": "", "reset_at": "",
    "callable_id": "doubao-seed-2-0-lite-260428",
    "synced_at": "2026-10-28T11:46:51+08:00"
  }]
}
```

- `unit` 已归一（`tokens/images/characters/seconds/credits/requests`），`raw_unit` 是平台原文；
  平台不报单位时 `unit` 为空，`summary` 里归入 `(unknown)` 桶。
- `vendor` 已归一为英文规范名；平台不报且无法推断时为 `Unknown`。
- `expire_at` 是真实到期日；千问只给重置周期，放在 `reset_at`，不要当成到期日回答用户。
- `--offline` 时看 `stale[]`（超过 24h）和 `missing[]`（快照从未抓过），必要时提醒用户重跑实时命令。

`summary` 的信封把 `items` 换成 `summary[]`（每渠道 `states` 计数、`quota_by_unit` 合计、`claimable` 列表、`tightest` 前三紧张模型）。

## state 统一口径与优先级

- `claimable` 有免费额度可领但**尚未领取**
- `active` 已生效、有剩余额度
- `exhausted` 额度用尽
- `expired` 已过有效期
- `unavailable` 模型已下线/不可调用

排序固定按紧迫度：claimable → active → exhausted → expired → unavailable。
同时满足"用尽"和"不可调用"时归类为 `exhausted`（额度耗尽解释了停用原因）。

## 安全边界（重要）

**本 CLI 纯只读**，只调用查询类命令（`thcli endpoint list` / `arkcli usage balance` / `qianwen models list`）。

**绝不**代跑：领取免费额度、购买/续费套餐、创建或删除 API Key、启停接入点等写操作。
需要写操作时，把原生命令文本输出给用户，让用户自己执行。

## 典型调用

```
# 一屏看三家还剩多少
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 summary --json

# 只看腾讯可领取的
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 list --channel tencent --state claimable --json

# PowerShell 下最稳的取数方式（--out 绕开控制台编码）
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 summary --json --out $env:TEMP\quota_last.json

# 快速回答（不联网，读快照）
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 summary --offline --json

# 快速回答但保证新鲜度（快照 10 分钟内直接用，否则实时抓）
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 summary --max-age 10 --json

# 用户要 CSV
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 export --state active --out $env:TEMP\quota_active.csv

# 排查为什么某渠道查不到
powershell -ExecutionPolicy Bypass -NoProfile -File E:\Task\task09\quota.ps1 channels --json
```

## 依赖与失败处理

- 三个底层 CLI 需在 PATH：`qianwen`、`thcli`、`arkcli`
- 渠道级失败不会中断整体：`errors[]` 给出 `stage`（auth/fetch/parse）和 `remedy`（可直接转告用户的修复命令），`channel` 一定是真实渠道名
- 仅 stdout 输出数据/JSON；诊断走 stderr，不污染 JSON 解析
