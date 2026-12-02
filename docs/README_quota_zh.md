# 统一额度查询 CLI（quota.ps1）

一个入口，查三个平台的免费模型额度：**阿里百炼/千问（bailian）**、**腾讯 TokenHub（tencent）**、**火山方舟（volcengine）**。
字段统一、状态统一、可横向对比——既给人看（表格），也给 Agent 用（JSON + 退出码）。

> 纯只读。不领取额度、不购买套餐、不改任何配置。
> 需要写操作时只把命令打印给你，由你自己执行。

## 快速开始

```powershell
# 一屏看三家还剩多少额度
powershell -ExecutionPolicy Bypass -File quota.ps1 summary

# 逐模型明细
powershell -ExecutionPolicy Bypass -File quota.ps1 list

# 体检：CLI 装没装、登录没登录
powershell -ExecutionPolicy Bypass -File quota.ps1 channels

# 帮助
powershell -ExecutionPolicy Bypass -File quota.ps1 help
```

Windows 上也可以直接双击 / 命令行跑 `run_quota.bat summary`。

## 命令

| 命令 | 输出 |
|---|---|
| `summary` | 每渠道：行数、状态分布、按单位的额度合计（used/total/remaining）、可领取模型、最紧张的 3 个模型 |
| `list` | 统一 Schema 的逐模型明细（默认按紧迫度排序：claimable → active → exhausted → expired → unavailable，剩余额度升序） |
| `channels` | 三渠道体检：CLI 路径、是否登录、失败时的修复命令 |
| `help` | 帮助 |

## 选项

| 选项 | 说明 |
|---|---|
| `--channel <c>` | `tencent` / `volcengine` / `bailian` / `all`（默认 `all`）。别名：`ark`→volcengine、`qianwen`/`qw`→bailian、`thcli`/`tc`→tencent |
| `--state <s>` | `claimable` `active` `exhausted` `expired` `unavailable`，逗号分隔可多选 |
| `--limit <n>` | 排序后取前 n 行 |
| `--json` | 输出 JSON 信封到 stdout（Agent 用） |
| `--offline` | 读上次实时运行的快照 `report/quota_snapshot.json`，不联网 |
| `--out <path>` | 结果写入 **UTF-8 无 BOM** 文件，stdout 只回显路径 |

> **编码提示**：stdout 是 UTF-8。在 PowerShell 里用管道捕获前先设
> `[Console]::OutputEncoding = [Text.Encoding]::UTF8`，否则中文 Windows 默认 GBK 解码会把中文变乱码、
> 甚至破坏 JSON。图省事直接用 `--out`（绕开控制台解码），或从 cmd/Node/Python 调用（读原始字节，无此问题）。

## 统一 Schema（`items[]`）

| 字段 | 说明 |
|---|---|
| `channel` | `bailian` / `tencent` / `volcengine` |
| `model_id` | 平台的模型/接入点 ID |
| `display_name` | 显示名 |
| `vendor` | 厂商（火山/千问能取到，腾讯部分为空） |
| `state` | `claimable` `active` `exhausted` `expired` `unavailable` |
| `unit` | 计量单位：`tokens` / `token` / `images` / `seconds` / `characters` / `积分` 等 |
| `total` / `used` / `remaining` | 额度数值（可领取行的 `used`/`remaining` 为 null，尚未产生消耗） |
| `expire_at` | 到期日 `YYYY-MM-DD`（没有则空） |
| `callable_id` | 实际可调用的模型 ID（火山有版本后缀，如 `doubao-seed-2-0-lite-260428`） |
| `synced_at` | 平台侧额度同步时间（火山按资源包返回，取最新） |

### state 口径怎么来的

| 标准状态 | 千问 | 腾讯 | 火山 |
|---|---|---|---|
| `claimable` — 可领未领 | — | `FreeTrialAvailable && !FreeTrialClaimed` | — |
| `active` — 生效有余量 | `free_tier.status=valid` | `ChargeDetail.FreeQuota` 有值且未耗尽 | `state=Available` 且 `remaining>0` |
| `exhausted` — 用尽 | `status=exhaust` | `StopReason=FREE_QUOTA_EXHAUSTED` | `remaining<=0` |
| `expired` — 已过期 | `status=expire` | — | — |
| `unavailable` — 不可调用 | — | 接入点非 `ACTIVE`（模型预下线/已下线） | `state!=Available` |

## 退出码契约

| code | 含义 |
|---|---|
| `0` | 成功 |
| `1` | 有渠道失败（返回部分数据，失败原因在 `errors[]` 和 stderr） |
| `2` | 筛选后无数据 |
| `3` | 用法错误 / 运行时错误 |

JSON 只写 stdout，诊断信息只写 stderr —— 直接 `| ConvertFrom-Json` 不会被污染。

## 典型场景

```powershell
# 我还有哪些额度可以领？
quota.ps1 list --state claimable --json

# 腾讯哪家模型快用完了？
quota.ps1 list --channel tencent --state active --limit 10

# 快速回答，不联网（读上次快照）
quota.ps1 summary --offline --json

# 查不到数据时先体检
quota.ps1 channels --json
```

## 让 Agent 用上它

说明书在 `skills/Kaka_api_quota_report/SKILL.md`（含完整契约、schema、编码约定、安全边界），已注入以下 9 个 Agent skills 目录（与 thcli 同款位置，SHA256 校验一致）：

```
C:\Users\SHAN01\.agents\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.claude\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.cline\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.codebuddy\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.cursor\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.kilo\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.openclaw\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.roo\skills\Kaka_api_quota_report\
C:\Users\SHAN01\.trae-cn\skills\Kaka_api_quota_report\
```

更新 SKILL.md 后同步刷新（源文件改动不会自动传播）：

```powershell
Get-ChildItem C:\Users\SHAN01\*\skills\Kaka_api_quota_report -Directory -ErrorAction SilentlyContinue |
  ForEach-Object { Copy-Item E:\Task\task09\skills\Kaka_api_quota_report\SKILL.md (Join-Path $_.FullName 'SKILL.md') -Force }
```

## 文件结构

```
quota.ps1                    统一入口（参数解析 + 分发，固定在仓库根）
run_quota.bat                双击启动器（透传参数，如 run_quota.bat summary --json）
lib\common.ps1               公共层：编码修复、子进程双流捕获、统一 Schema、排序、日志
lib\channel_bailian.ps1      千问/百炼
lib\channel_tencent.ps1      腾讯 TokenHub
lib\channel_volcengine.ps1   火山方舟
skills\Kaka_api_quota_report\SKILL.md  Agent 说明书（已注入 9 个 Agent skills 目录）
docs\                        本文件与其余全部文档、CLI 参考指南
legacy\bailian\               千问单渠道报表（脚本未改动）
legacy\tencent\               腾讯单渠道报表
data\arkcli_quota\            火山渠道额度快照（json/csv/xlsx）
report\quota_snapshot.json    --offline 读取的快照（实时运行自动按渠道合并）
report\quota_cli.log          运行日志
```

## 与旧脚本的关系

旧脚本**继续可用、内容未改动**（已移入 `legacy\`）：

- `legacy/bailian/quota_report.ps1` + `run_bailian_report.bat`：千问专项，输出 CSV/xlsx
- `legacy/tencent/thcli_quota_report.ps1` + `run_thcli_report.bat`：腾讯专项，三分类 CSV（含登录自修复）

`quota.ps1` 是横向汇总入口；如果你要的是"带 Excel 报表落盘"，仍用旧脚本。

## 排障

| 现象 | 处理 |
|---|---|
| `channels` 显示某渠道 `auth` 失败 | 按 `remedy` 执行，例如 `thcli auth login` / `arkcli auth login volc-sso` / `qianwen auth login`（均为交互式登录，需人工完成） |
| 退出码 1 且 `errors[]` 里是 `fetch` | 单独跑 `thcli doctor` / `arkcli doctor` |
| 中文乱码 / JSON 解析失败 | 脚本已内置 `[Console]::OutputEncoding=UTF8`；若你在别的终端复现，先设同样编码 |
| 想复用上次结果 | `--offline`（读 `report/quota_snapshot.json`） |
| 详细日志 | `report/quota_cli.log` |
