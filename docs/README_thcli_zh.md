# 腾讯 TokenHub 免费额度报表

> **保留可用、不再维护**：输出已改为固定单文件 `report/thcli_quota_report.csv`，每次运行覆盖，不再生成日期副本。新用法（统一 Schema、全渠道 CSV）见 [统一额度 CLI](README_quota_zh.md)。

一个小工具：通过 `thcli` CLI 拉取全部接入点与模型信息，把免费额度分成
**可领取 / 已领取可用 / 已领取但模型下线** 三类，每次运行覆盖同一份 CSV 报表。

纯只读——**不会替你领取任何额度**，也不会产生费用。

## 文件说明

| 文件 | 用途 |
|------|------|
| `legacy/tencent/run_thcli_report.bat` | 双击启动器（纯 ASCII，无编码问题） |
| `legacy/tencent/thcli_quota_report.ps1` | 主脚本：认证检查、拉取数据、分类、生成 CSV |
| `legacy/tencent/report/thcli_quota_report.csv` | 最新报表（UTF-8 带 BOM，每次覆盖；Excel 直接打开不乱码） |
| `legacy/tencent/report/run.log` | 带时间戳的运行日志 |
| `legacy/tencent/report/auth_login.log` / `auth_login.err.log` | 登录过程的输出捕获（仅登录时生成） |

## 环境要求

- Windows + PowerShell 5.1 及以上
- Node.js ≥ 18，已安装 thcli：`npm i -g tencent-tokenhub-cli`（`thcli --version` 能输出版本号）
- 有效的腾讯云登录（`thcli auth status` 正常）
- **不需要 Python**（与千问版脚本不同，本脚本纯 PowerShell）

## 使用方法

**双击 `legacy\tencent\run_thcli_report.bat` 即可。**

- 凭证有效时：立即生成报表。
- 凭证过期时：自动在浏览器打开授权页，确认后脚本继续
  （后台轮询，最多等待 240 秒）。
- 运行结束后窗口会停留，方便查看结果。

也可以在终端手动运行：

```powershell
powershell -ExecutionPolicy Bypass -File .\legacy\tencent\thcli_quota_report.ps1
```

## 报表内容

CSV 列含义：

| 列 | 含义 |
|----|------|
| `Category` | 分类：`claimable` / `active` / `claimed-offline` |
| `ModelID` / `ModelName` | 模型 ID 与名称 |
| `ModelStatus` | 模型状态（online / pre-offline / offline） |
| `EndpointStatus` | 接入点状态（ACTIVE / VIRTUAL / MODEL_PRE_OFFLINE 等） |
| `Used` / `Total` / `Remaining` | 已用 / 总量 / 剩余免费额度 |
| `Unit` | 额度单位（token 等，来自模型 FreeTrialInfo） |
| `ValidityDays` | 免费包有效天数（仅 claimable 行） |
| `ExpireDate` | 额度到期日 yyyy-MM-dd（仅已领取行） |

三类的口径：

1. **claimable（可领取，还没领）** — 接入点 `FreeTrialAvailable=true`
   且 `FreeTrialClaimed=false`（即带 `CreateFreeTrialPackage` 动作）。
   `Total` 是领取后可得的额度（来自 `models list` 的 `FreeTrialInfo.CapacitySize`）。
   > 注意：`thcli models free --dry-run all` 显示的数量（含已领模型）
   > 不等于"可领取"数量，本脚本不使用该口径。
2. **active（已领取、现在可用）** — 存在 `FreeQuota` 且接入点 `ACTIVE`。
3. **claimed-offline（已领取但模型下线）** — 有额度但模型 pre-offline/offline，
   额度还在、调不通，单独列出以免被隐藏。

控制台会打印三段汇总（claimable 全量、active 前 15 名按已用排序、
offline 列表），完整数据以 CSV 为准。

## 注意事项

- 本脚本**只读**：不调用 `models free`、不领取、不修改任何云端资源。
  要领取请自己在终端执行 `thcli models free <模型ID>`（CLI 会二次确认）。
- 若报表 CSV 正被 Excel 占用，脚本会报错退出（不会另存时间戳副本）；
  关闭 Excel 后重跑即可覆盖同一份 `thcli_quota_report.csv`。
- `legacy/tencent/report/` 目录已在 `.gitignore` 中（`report/` 规则匹配任意层级），报表与日志不会入库。
- 退出码：`0` 成功，`1` 登录失败，`2` 无免费额度数据，`3` 其他错误。
- 脚本读取 thcli JSON 前会把控制台编码切为 UTF-8
  （PowerShell 5.1 直接解析会因中文字段乱码而失败，已内置处理）。

## 排障

| 现象 | 原因 / 处理 |
|------|------|
| 卡在 "Login required" 且浏览器没弹 | 脚本会在 3 秒内从 `legacy/tencent/report/auth_login.log` 提取授权链接自动打开；若仍未弹，打开该文件复制链接手动访问。若文件显示登录进程早退，错误原因就在里面 |
| 登录进程早退（控制台打印 "Login process exited unexpectedly"） | 按打印的日志尾部排查；常见是网络问题，重跑即可 |
| 授权页打开后报 `ERR_CONNECTION_REFUSED` | 该次登录进程已失效（多为旧窗口超时被关）。**关掉旧窗口，重新双击 bat**，在新链接上授权（旧链接作废） |
| 误弹过一次授权页但没来得及授权 | 链接已随进程失效，重新双击 bat 获取新链接 |
