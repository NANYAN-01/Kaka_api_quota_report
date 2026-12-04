# 免费额度工具（千问 / 腾讯 / 火山）

**English**: [README_en.md](README_en.md)

三个免费模型渠道的只读额度报表：**阿里百炼（千问）**、**腾讯云 TokenHub**、
**火山方舟 ARK**。一条命令、一套 Schema、一份退出码契约。
它从不领取额度、不购买套餐、不修改凭证；需要写操作时只把命令打印给你。

## 快速开始

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 summary        # 一屏总览
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 list --json    # 逐模型明细（Agent 友好）
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 channels       # CLI / 登录体检
powershell -ExecutionPolicy Bypass -NoProfile -File quota.ps1 export         # CSV 快照
```

双击 `run_quota.bat` 一步拿到 `report/quota_export.csv`：默认执行 `export`，
打印 CSV 路径和一屏摘要；快照 5 分钟内刚抓过时直接走缓存（连续双击约 1~2 秒出结果）。
**只有**某渠道凭证真的失效（体检连续两次 `stage=auth`）才会弹出该渠道的交互式
`auth login` 窗口，登录完按回车自动重跑；成功时窗口自动关闭，失败才停留。
带参数则原样透传（`run_quota.bat summary --json`，此时不启用隐式缓存）。
`quota.ps1` 本身从不弹窗、从不执行任何写命令。

详细 CLI 契约（中文）：[`docs/README_quota_zh.md`](docs/README_quota_zh.md) ·
Agent 技能说明书：[`skills/Kaka_api_quota_report/SKILL.md`](skills/Kaka_api_quota_report/SKILL.md)

## 命令

| 命令 | 输出 |
|---|---|
| `list` | 统一 Schema 的逐模型明细（默认排序：紧迫度优先，剩余量升序） |
| `summary` | 每渠道行数、按单位合计、可领取模型、最紧张的 3 个模型 |
| `channels` | 每渠道的 CLI 路径、登录状态、修复命令 |
| `export` | 筛选结果写 CSV（UTF-8 带 BOM，Excel 直接打开）；默认 `report/quota_export.csv`，每次覆盖 |
| `help` / `version` | 自解释帮助 / CLI 版本 + Schema 版本 |

选项：`--channel`（`bailian|tencent|volcengine|all`，别名 `qianwen/qw`、
`thcli/tc`、`ark/volc`）、`--state`、`--limit`（仅 list/export）、`--json`、
`--offline`、`--max-age <分钟>`（所有请求渠道的快照都在窗口内则直接读快照，
否则实时抓取；仅 list/summary/export）、`--out`。

环境变量调优：`QW_QUOTA_TIMEOUT_SEC`（单次 CLI 硬超时，默认 180 秒）、
`QW_QUOTA_STALE_HOURS`（快照过期阈值，默认 24 小时）、`QW_QUOTA_MAX_AGE_MIN`
（`--max-age` 的默认值；未设或 0 = 始终实时）、`QW_QUOTA_PARALLEL`
（设 `0` 串行抓取渠道；默认并行）、`QW_QUOTA_REPORT_DIR`（重定向输出目录）。

退出码：`0` 成功 · `1` 有渠道失败（返回部分数据 + `errors[]`）·
`2` 无匹配数据 · `3` 用法/运行时错误。每条错误都带 `channel`、
`stage`（`auth` / `fetch` / `parse` / `timeout`）、`remedy`、`message`。

## Schema（`schema_version: 2`）

每一行都是同一套字段：

| 字段 | 含义 |
|---|---|
| `channel` | `bailian` / `tencent` / `volcengine` |
| `model_id` | 平台的模型 / 接入点 ID |
| `display_name`、`vendor` | 显示名；归一化厂商名（平台不报且推断不出时为 `Unknown`） |
| `state` | `claimable` `active` `exhausted` `expired` `unavailable` |
| `unit` | 归一化单位：`tokens` / `images` / `characters` / `seconds` / `credits` / `requests` |
| `raw_unit` | 平台原始单位字符串，永不改写 |
| `total` / `used` / `remaining` | 额度数值（可领取行的 used/remaining 为 `null`） |
| `expire_at` | 真实到期日 `YYYY-MM-DD`；平台不提供则为空 |
| `reset_at` | 额度重置日（百炼报的是重置周期，不是到期日） |
| `callable_id` | 实际可调用 ID（火山带版本后缀；腾讯 = `model_id`） |
| `synced_at` | 平台侧同步时间；平台不提供时退化为抓取时间 |

状态映射与优先级是显式的：

| 状态 | 百炼 | 腾讯 | 火山 |
|---|---|---|---|
| `claimable` | — | 有免费试用且未领取 | — |
| `active` | `valid` | 接入点 `ACTIVE` 且有额度 | `Available` 且 remaining > 0 |
| `exhausted` | `exhaust` | `StopReason=FREE_QUOTA_EXHAUSTED` | remaining <= 0 |
| `expired` | `expire` | — | — |
| `unavailable` | — | 接入点非 `ACTIVE` | state != `Available` |

两者同时成立时 `exhausted` 优先于 `unavailable`：正是额度耗尽解释了接入点为何被停。
百炼没有可用性信号，未识别的状态词归为 `unavailable` 而不是丢弃该行。

`summary` 的 `tightest` 按剩余**占比**排序而不是绝对值：单位不可比
（50 积分 vs 50 万 tokens），按绝对值排会把没动过的 100% 额度包误报成"快用完"。
平台没报单位的行归入 `(unknown)` 桶聚合。

## 离线快照

每次实时 `list` / `summary` / `export` 都会**按渠道合并**写入
`report/quota_snapshot.json`。`--offline` 读取它，并且：

- 遵守 `--channel`（旧版会返回所有缓存渠道，已修复）；
- 在 JSON 信封里报告 `covered[]`、`missing[]`（请求了但从未抓过）、
  `stale[]`（超过 24 小时）；
- 读取时自动迁移 schema-1 旧快照（补 raw_unit、重置日期、腾讯 `callable_id`），
  离线输出与实时运行同构。

快照写入是原子的（临时文件 + 移动），中途中断不会损坏缓存。

## 性能

实时抓取默认**并行**：每渠道一个进程内 runspace（子 CLI 进程模型不变），
墙钟时间 ≈ 最慢渠道而非三者之和。CLI 调用优先走 npm 的 `.cmd` shim 孪生
而不是 `.ps1` shim——嵌套一层 `powershell.exe` 冷启动每次要多花约 1 秒。
`--max-age <分钟>`（或 `QW_QUOTA_MAX_AGE_MIN`）在快照足够新鲜时直接读缓存；
`run_quota.bat` 默认 5 分钟窗口，连续双击约 1~2 秒出结果。
体检 JSON 的 `channels[].stage` 只有真凭证失效才是 `auth`；双击启动器弹登录窗
前会隔 3 秒二次体检，网络抖动不会再被误报成"请重新登录"。

## 测试与 CI

零依赖、免安装：

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tests\run-tests.ps1
```

测试套件把 fixture JSON 灌进每个渠道适配器做纯映射验证，并端到端驱动 CLI
（离线过滤、退出码、BOM 规则、schema-1 迁移、快照按渠道合并）。它还会在临时
目录生成假的 `qianwen` / `thcli` / `arkcli` shim 并前置到 `PATH`，真实走一遍
子进程链路：凭证失效、CLI 卡死（`timeout`）、部分渠道坏掉，全部无需联网即可覆盖。
`.github/workflows/ci.yml` 在 `windows-latest`（Windows PowerShell 5.1）上
用 PSScriptAnalyzer（Error 级）静态检查每个 `.ps1`，再跑整个套件。

## 项目结构

```
quota.ps1                     入口：参数解析 + 命令分发（必须留在仓库根：SKILL.md 硬编码了此路径）
lib\common.ps1                编码、子进程双流捕获 + 超时、并行 runspace、原子写、Schema、排序、日志
lib\normalize.ps1             单位 / 厂商 / 日期归一化 + 旧快照迁移
lib\registry.ps1              唯一渠道注册表：别名、CLI 名、分发、登录命令、帮助生成
lib\snapshot.ps1              快照读取 / 按渠道合并 / covered-missing-stale 视图
lib\report.ps1                JSON 信封、summary 聚合、表格、CSV 投影、帮助文本
lib\channel_{bailian,tencent,volcengine}.ps1   抓取 + 纯行映射
skills\Kaka_api_quota_report\SKILL.md          Agent 契约说明书
tools\run-interactive.ps1     双击启动器（默认 export；仅凭证真失效才弹登录窗）
tools\sync-skill.ps1          把 SKILL.md 同步/校验到所有 Agent 技能目录
tests\run-tests.ps1           零依赖测试套件 + fixtures + PATH 假 CLI
docs\                         中文指南与 CLI 参考
legacy\                       单渠道旧脚本（单文件 CSV；见下）
report\                       生成产物（gitignored）
```

## 旧脚本

`legacy/bailian` 和 `legacy/tencent` 是原始的单渠道报表脚本。仍可用，
各自保持单一固定 CSV（每次覆盖），不再迭代开发。新需求请用
`quota.ps1 export`。说明：[`docs/README_bailian_zh.md`](docs/README_bailian_zh.md)、
[`docs/README_thcli_zh.md`](docs/README_thcli_zh.md)。

## 编码

CLI 的 stdout 是 UTF-8。父 PowerShell 会话按自己的
`[Console]::OutputEncoding`（中文 Windows 默认 GBK）解码管道输出，
可能弄乱中文甚至破坏 JSON——从 PowerShell 捕获时请用 `--out <路径>`
（写 UTF-8 **无 BOM** 文件，stdout 只回显路径），或先设
`[Console]::OutputEncoding = [Text.Encoding]::UTF8`。
`export` 的 CSV 写 UTF-8 **带 BOM**（Excel 友好）。
