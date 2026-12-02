# 统一额度查询 CLI（quota.ps1）

一个入口，查三个平台的免费模型额度：**阿里百炼/千问（bailian）**、**腾讯 TokenHub（tencent）**、**火山方舟（volcengine）**。
字段统一、单位统一、状态统一，既能给人看（表格），也能给 Agent 用（JSON + 退出码）。

> 纯只读：不领取额度、不购买套餐、不改任何配置。需要写操作时只打印命令，由你自己执行。
> 当前版本：CLI `2.0.1`，快照 `schema_version: 2`（`quota.ps1 version` 可查）。

## 快速开始

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 summary
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 list
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 channels
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 export --state active
```

也可以双击 / 命令行跑 `run_quota.bat summary`（原样透传参数）。

## 命令

| 命令 | 输出 |
|---|---|
| `summary` | 每渠道：行数、状态分布、按**归一化单位**的额度合计、可领取模型、最紧张的 3 个模型 |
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
| `--out <path>` | 数据命令：把结果写入 UTF-8 无 BOM 文件，stdout 只回显路径；`export`：CSV 目标路径 |
| `--format <f>` | `export` 专用，目前只支持 `csv` |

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

## 快照与 `--offline`

每次实时 `list` / `summary` / `export` 都会**按渠道合并**写入 `report/quota_snapshot.json`：

- 某个渠道抓取失败时，保留该渠道上一次的好数据，不会整体清空；
- 写入是原子的（临时文件 + 移动），中途中断不会损坏快照；
- 快照结构：`schema_version`、`generated_at`、`channels`、`refreshed`、`channel_meta`（每渠道 `fetched_at` / `rows`）。

`--offline` 读取快照时：

- **遵守 `--channel`**（旧版会返回所有缓存渠道，这是已修复的 bug）；
- 信封里给出 `covered[]`（快照实际覆盖的请求渠道）、`missing[]`（请求了但快照从未抓过）、
  `stale[]`（`fetched_at` 超过 24 小时）；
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

JSON 只写 stdout，诊断只写 stderr；`errors[].channel` 一定是真实渠道名（不会再出现 `unknown`）。

## 测试与 CI

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1
```

零依赖：每个渠道一份固定 JSON fixture，直接测纯映射函数；再用临时快照跑端到端
（离线渠道过滤、退出码、BOM 规则、schema 1 迁移）。`.github/workflows/ci.yml`
在 `windows-latest` 上先做全量语法解析，再跑测试。

## 文件结构

```
quota.ps1                    统一入口（固定在仓库根：SKILL.md 硬编码此路径）
lib\common.ps1               编码、子进程双流捕获、原子写、统一 Schema、排序、日志
lib\normalize.ps1            单位/厂商/日期归一化 + 旧快照行升级
lib\registry.ps1             唯一渠道注册表：别名、CLI 名、rows/auth 函数（help 也由它生成）
lib\channel_*.ps1            三个渠道：抓取 + 纯映射函数（ConvertTo-*Rows，可离线测）
tools\sync-skill.ps1         把 SKILL.md 同步/校验到所有 Agent skills 目录
tests\run-tests.ps1          零依赖测试套件 + fixtures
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
| `channels` 显示某渠道 `auth` 失败 | 按 `remedy` 执行：`thcli auth login` / `arkcli auth login volc-sso` / `qianwen auth login`（交互式，需人工） |
| 退出码 1 且 `errors[]` 是 `fetch` | 单独跑 `thcli doctor` / `arkcli doctor` |
| 中文乱码 / JSON 解析失败 | 用 `--out`，或先设 `[Console]::OutputEncoding=UTF8` |
| 离线数据看起来旧 | 看信封 `stale[]` / `channel_meta[].age_hours`，再跑一次实时命令 |
| 详细日志 | `report/quota_cli.log` |
