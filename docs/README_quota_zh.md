# 统一额度查询 CLI（quota.ps1）

一个入口，查三个平台的免费模型额度：**阿里百炼/千问（bailian）**、**腾讯 TokenHub（tencent）**、**火山方舟（volcengine）**。
字段统一、单位统一、状态统一，既能给人看（表格），也能给 Agent 用（JSON + 退出码）。

> 纯只读：不领取额度、不购买套餐、不改任何配置。需要写操作时只打印命令，由你自己执行。
> 当前版本：CLI `2.2.0`，快照 `schema_version: 2`（`quota.ps1 version` 可查）。

## 快速开始

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 summary
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 list
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 channels
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 export --state active
```

双击 `run_quota.bat` 直接出报表：默认执行 `export`，生成 `report\quota_export.csv`
并打印路径 + 一屏摘要；快照 5 分钟内刚抓过时直接复用缓存（`QW_QUOTA_MAX_AGE_MIN`
可调，设 `0` 始终实时），连续双击秒级出结果。
成功时窗口自动关闭，无需按回车；只有失败（退出码非 0）才停留等待确认。
**只有**某渠道体检连续两次都报 `stage=auth`（真凭证失效）时才弹该渠道的交互式登录窗口
（`qianwen auth login` / `thcli auth login` / `arkcli auth login volc-sso`）；
网络抖动等临时失败只打印修复命令，不弹窗打扰。
登录完回原窗口按回车自动重跑并覆盖 CSV。凭证有效时不会多跑一次体检。
命令行加参数则原样透传：`run_quota.bat summary --json`（带参数时不启用隐式缓存）。
`quota.ps1` 本身仍只打印修复命令、不弹窗，Agent 调用不受影响。

## 命令

| 命令 | 输出 |
|---|---|
| `summary` | 每渠道：行数、状态分布、按**归一化单位**的额度合计、可领取模型、最紧张的 3 个模型（按**剩余占比**升序，不是绝对值） |
| `list` | 统一 Schema 的逐模型明细（claimable → active → exhausted → expired → unavailable，剩余升序） |
| `channels` | 三渠道体检：CLI 路径、是否登录、失败时的修复命令 |
| `export` | 把筛选后的行写成 CSV（UTF-8 带 BOM，Excel 直接打开） |
| `version` | CLI 版本 + 快照 schema 版本 |
| `help` | 参数与渠道别名 |

## 选项

| 选项 | 说明 |
|---|---|
| `--channel <c>` | `bailian` / `tencent` / `volcengine` / `all`（默认 `all`）。别名：`qianwen`/`qw`→bailian、`thcli`/`tc`→tencent、`ark`/`volc`→volcengine |
| `--state <s>` | `claimable` `active` `exhausted` `expired` `unavailable`，逗号分隔可多选 |
| `--limit <n>` | 排序后取前 n 行；**仅 `list` / `export` 支持**，`summary` 会直接报错退出 3（避免聚合结果被静默截断） |
| `--json` | 输出 JSON 信封（Agent 用）；`export` 不支持 |
| `--offline` | 读上次快照 `report/quota_snapshot.json`，不联网 |
| `--max-age <n>` | 快照新鲜度缓存：所有请求渠道的 `fetched_at` 都距今 < n 分钟 → 直接读快照（信封 `offline=true`），否则实时抓取。仅 `list`/`summary`/`export`；与 `--offline` 互斥 |
| `--out <path>` | 数据命令：把结果写入 UTF-8 无 BOM 文件，stdout 只回显路径；`export`：CSV 目标路径 |

环境变量（调优，不影响契约）：

| 变量 | 说明 |
|---|---|
| `QW_QUOTA_TIMEOUT_SEC` | 单次 CLI 调用的硬超时，默认 `180` 秒；超时按 `stage=timeout` 报错并清理子进程树 |
| `QW_QUOTA_STALE_HOURS` | 快照过期阈值，默认 `24` 小时 |
| `QW_QUOTA_MAX_AGE_MIN` | `--max-age` 的默认值（分钟）；未设或 `0` = 始终实时。双击入口在无参数时自带 `5` |
| `QW_QUOTA_PARALLEL` | 设 `0` 改为串行抓取渠道；默认并行（每渠道一个 runspace，墙钟时间 ≈ 最慢渠道而非三者之和） |
| `QW_QUOTA_REPORT_DIR` | 重定向 `report\` 输出目录（测试 / 便携副本） |

> **编码**：stdout 是 UTF-8。PowerShell 管道捕获前先设
> `[Console]::OutputEncoding = [Text.Encoding]::UTF8`，否则中文 Windows 的 GBK 解码会弄乱中文、甚至破坏 JSON。
> 图省事直接用 `--out`，或从 cmd / Node / Python 调用（读原始字节）。

## 统一 Schema（`items[]`，schema_version 2）

| 字段 | 说明 |
|---|---|
| `channel` | `bailian` / `tencent` / `volcengine` |
| `model_id` | 平台的模型/接入点 ID |
| `display_name` | 显示名（缺失时回退为 ID） |
| `vendor` | 归一化厂商名（`ByteDance`、`Tencent Hunyuan`、`Zhipu AI`、`Moonshot AI`…）；平台不报且无法从模型 ID 推断时为 `Unknown` |
| `state` | 5 个标准状态之一 |
| `unit` | 归一化单位：`tokens` / `images` / `characters` / `seconds` / `credits` / `requests`；未知单位原样保留 |
| `raw_unit` | 平台返回的原始单位（如 `token`、`积分`），只读展示，不参与合计 |
| `total` / `used` / `remaining` | 额度数值（可领取行的 `used`/`remaining` 为 null，`total` 为可领容量） |
| `expire_at` | **真实到期日** `YYYY-MM-DD`；平台不提供则为空 |
| `reset_at` | **额度重置日**。千问只给 `resetDate`（重置周期，不是到期），因此落在该字段 |
| `callable_id` | 实际可调用 ID：火山带版本后缀，腾讯= `model_id`，千问= `model_id` |
| `synced_at` | 平台侧同步时间；平台不提供时退化为抓取时间 |

### 单位与厂商归一化

- 单位：`token`/`tokens` → `tokens`；`image`/`images` → `images`；`character(s)` → `characters`；
  `second(s)`/`sec` → `seconds`；`积分`/`credit(s)`/`point(s)` → `credits`；`request(s)` → `requests`。
  未知单位保留原值，`raw_unit` 始终保留平台原文。
- 厂商：中英文别名统一为英文规范名（`字节跳动`→`ByteDance`、`混元`→`Tencent Hunyuan`、
  `智谱AI`/`智谱 AI`→`Zhipu AI`、`月之暗面`/`Kimi`→`Moonshot AI`、`阶跃星辰`→`StepFun`、
  `优图`→`Tencent Youtu`、`Xiaomi MIMO`→`Xiaomi`）。平台不报厂商时按模型 ID 前缀推断
  （`qwen*`→Alibaba、`deepseek*`→DeepSeek、`glm*`→Zhipu AI…），推断不出就是 `Unknown`，不猜。

### state 口径与优先级

| 标准状态 | 千问 | 腾讯 | 火山 |
|---|---|---|---|
| `claimable` — 可领未领 | — | `FreeTrialAvailable && !FreeTrialClaimed` | — |
| `active` — 生效有余量 | `status=valid` | 接入点 `ACTIVE` 且有 `FreeQuota` | `state=Available` 且 `remaining>0` |
| `exhausted` — 用尽 | `status=exhaust` | `StopReason=FREE_QUOTA_EXHAUSTED` | `remaining<=0` |
| `expired` — 已过期 | `status=expire` | — | — |
| `unavailable` — 不可调用 | — | 接入点非 `ACTIVE` | `state!=Available` |

优先级固定为 **claimable > exhausted > unavailable > active**：额度耗尽优先于“不可调用”，
因为正是额度耗尽解释了接入点为何被停；千问没有可用性信号，不会产生 `unavailable`。
千问若出现未识别的 `status` 词，按 `unavailable` 保留该行（**不丢行**）——平台改名不该让额度从报表里消失。
腾讯/火山未上报单位时，`unit` 保持为空，`summary` 里归入 `(unknown)` 桶而不是一个无名条目。

## 快照与 `--offline`

每次实时 `list` / `summary` / `export` 都会**按渠道合并**写入 `report/quota_snapshot.json`：

- 某个渠道抓取失败时，保留该渠道上一次的好数据，不会整体清空；
- 写入是原子的（临时文件 + 移动），中途中断不会损坏快照；
- 快照结构：`schema_version`、`generated_at`、`channels`、`refreshed`、`channel_meta`（每渠道 `fetched_at` / `rows`）。

`--offline` 读取快照时：

- **遵守 `--channel`**（旧版会返回所有缓存渠道，这是已修复的 bug）；
- 信封里给出 `covered[]`（快照实际覆盖的请求渠道）、`missing[]`（请求了但快照从未抓过）、
  `stale[]`（`fetched_at` 超过 `QW_QUOTA_STALE_HOURS`，默认 24 小时）；
- 自动迁移 schema 1 旧快照（补 `raw_unit`、把千问的 `resetDate` 从 `expire_at` 移到 `reset_at`、
  补腾讯 `callable_id`），所以离线输出与实时运行同构。

> 测试或便携场景可用环境变量 `QW_QUOTA_REPORT_DIR` 重定向输出目录（默认 `report\`）。

## 导出 CSV（替代旧脚本）

```powershell
quota.ps1 export                                   # report\quota_export.csv（每次覆盖，只保留最新一份）
quota.ps1 export --state active --channel tencent --out D:\tmp\tencent_active.csv
```

列：`channel, model_id, display_name, vendor, state, unit, raw_unit, total, used, remaining,
remaining_pct, expire_at, reset_at, callable_id, synced_at`。
写文件用 UTF-8 **带 BOM**（Excel 友好）；`--out` 落 JSON 时是**无 BOM**。
默认路径固定为 `report\quota_export.csv`，每次成功导出都会原子覆盖上一份，不再生成带时间戳的历史副本。
文件正被 Excel 占用时直接报错退出 3，不会另存第二份。

## 退出码契约

| code | 含义 |
|---|---|
| `0` | 成功 |
| `1` | 有渠道失败（返回部分数据，原因在 `errors[]` 和 stderr） |
| `2` | 筛选后无数据 |
| `3` | 用法错误 / 运行时错误 |

JSON 只写 stdout，诊断只写 stderr；`errors[].channel` 一定是真实渠道名（不会再出现 `unknown`），
`errors[].stage` 为 `auth` / `fetch` / `parse` / `timeout` 之一。
`channels` 命令也遵守这条契约：某个渠道探测失败不再中断整条命令，其余渠道照常探测，
失败项同时写进 `channels[]` 与 `errors[]`。

## 测试与 CI

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1
```

零依赖：每个渠道一份固定 JSON fixture，直接测纯映射函数；再用临时快照跑端到端
（离线渠道过滤、退出码、BOM 规则、schema 1 迁移、按渠道合并快照）。
套件还会在临时目录生成 `qianwen` / `thcli` / `arkcli` 假 CLI 并前置到 `PATH`，
真正走一遍子进程链路：凭证失效（`stage=auth`）、CLI 卡死（`stage=timeout`）、
单渠道坏掉但其他渠道照常（`channels` 不中断）都能在无网络环境下复现。
`.github/workflows/ci.yml` 在 `windows-latest` 上用 PSScriptAnalyzer 做静态检查，再跑测试。

> 为什么要有假 CLI：子进程层曾用 `Start-Process`，在同时存在 `HTTP_PROXY` 与 `http_proxy`
> 的环境里会直接抛“字典中的关键字重复”，导致所有实时命令失效——而当时 101 项测试全绿，
> 因为它们只读 fixture 和 `--offline`，从不真正启动进程。

## 文件结构

```
quota.ps1                    统一入口：参数解析 + 命令分发（固定在仓库根：SKILL.md 硬编码此路径）
lib\common.ps1               编码、子进程双流捕获 + 超时、原子写、统一 Schema、排序、日志
lib\normalize.ps1            单位/厂商/日期归一化 + 旧快照行升级
lib\registry.ps1             唯一渠道注册表：别名、CLI 名、rows/auth 函数（help 也由它生成）
lib\snapshot.ps1             快照读写、按渠道合并、covered/missing/stale 视图
lib\report.ps1               JSON 信封、summary 聚合、表格、CSV 投影、帮助文本
lib\channel_*.ps1            三个渠道：抓取 + 纯映射函数（ConvertTo-*Rows，可离线测）
tools\run-interactive.ps1    双击入口：默认 export，仅失败时弹登录窗并重跑
tools\sync-skill.ps1         把 SKILL.md 同步/校验到所有 Agent skills 目录
tests\run-tests.ps1          零依赖测试套件 + fixtures + PATH 假 CLI
skills\Kaka_api_quota_report\SKILL.md  Agent 说明书
docs\                        文档与 CLI 参考
legacy\                      单渠道旧脚本（同样固定单文件覆盖，不再维护）
report\                      生成产物（gitignored）
```

## 与旧脚本的关系

`legacy/bailian`、`legacy/tencent` 是原始单渠道报表脚本，**仍可使用，且同样只保留一份固定 CSV
（每次覆盖、文件被占用直接报错），但不再维护**。
新需求（CSV 落盘、统一字段）请用 `quota.ps1 export`；旧脚本的说明见
[`README_bailian_zh.md`](README_bailian_zh.md)、[`README_thcli_zh.md`](README_thcli_zh.md)。

## 同步 Agent 技能

`skills/Kaka_api_quota_report/SKILL.md` 修改后不会自动传播：

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill.ps1 -VerifyOnly
```

脚本自动扫描 `%USERPROFILE%\*\skills\Kaka_api_quota_report`（9 个 agent），并额外维护 QwenWork 自己的副本
`%USERPROFILE%\.qwenworkcn\skills\kaka-api-quota-report`（QwenWork 只接受小写连字符名，脚本只改 frontmatter 的 `name`）。
输出 `OK / UPDATED / DIFF / MISSING` 与逐文件内容校验结果。

## 排障

| 现象 | 处理 |
|---|---|
| 双击后没出 CSV，弹出了登录窗口 | 该渠道凭证**连续两次体检**都失效才会弹窗；按窗口提示登录，回车后自动重跑并覆盖 CSV |
| 明明登录了却被要求重新登录 | 2.2.0 起已修复主要来源：千问"本地 token 有效但在线复核失败"归为 `stage=fetch` 不再弹登录；弹窗前会隔 3 秒二次体检过滤网络抖动。若仍复现，跑 `quota.ps1 channels --json` 看 `detail` 里的 CLI 原始输出 |
| 每次查询都很慢 | 实时抓取默认三渠道并行（12s 左右）；重复查询加 `--max-age 10` 或设 `QW_QUOTA_MAX_AGE_MIN=10` 走快照（约 1s）；双击入口默认自带 5 分钟缓存 |
| `channels` 显示某渠道 `auth` 失败 | 双击 `run_quota.bat` 会自动弹出对应登录窗口；Agent / CLI 场景按 `remedy` 自行执行：`thcli auth login` / `arkcli auth login volc-sso` / `qianwen auth login`（交互式，需人工） |
| `errors[].stage=timeout` | CLI 卡住（多为等待交互输入）；调大 `QW_QUOTA_TIMEOUT_SEC` 或手动跑一次该 CLI 看卡在哪 |
| 退出码 1 且 `errors[]` 是 `fetch` | 单独跑 `thcli doctor` / `arkcli doctor` |
| 中文乱码 / JSON 解析失败 | 用 `--out`，或先设 `[Console]::OutputEncoding=UTF8` |
| 离线数据看起来旧 | 看信封 `stale[]` / `channel_meta[].age_hours`，再跑一次实时命令 |
| 详细日志 | `report/quota_cli.log`（超过 512 KB 自动轮转为 `.log.1`，只保留一份） |
