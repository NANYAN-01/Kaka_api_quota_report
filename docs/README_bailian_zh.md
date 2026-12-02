# 千问免费额度日报

> **保留可用、不再维护**：输出已改为固定单文件 `report/quota_report.csv`，每次运行覆盖，不再生成日期副本。新用法（统一 Schema、全渠道 CSV）见 [统一额度 CLI](README_quota_zh.md)。

一个小工具：通过 `qianwen` CLI 拉取千问模型列表，只保留**当前有效**（`valid`）
免费额度的模型（与官网显示数量一致），每次运行覆盖同一份 CSV 报表。

## 文件说明

| 文件 | 用途 |
|------|------|
| `legacy/bailian/run_bailian_report.bat` | 双击启动器（纯 ASCII，无编码问题） |
| `legacy/bailian/quota_report.ps1` | 主脚本：认证检查、拉取数据、生成 CSV |
| `legacy/bailian/report/quota_report.csv` | 最新报表（UTF-8 带 BOM，每次覆盖；Excel 直接打开不乱码） |
| `legacy/bailian/report/run.log` | 带时间戳的运行日志 |

## 环境要求

- Windows + PowerShell 5.1 及以上
- Python 3（`python` 在 PATH 中）— 用于 JSON 解析和 CSV 写出
- 已安装 `qianwen` CLI，路径为 `D:\npm-global\qianwen.ps1`
- 有效的千问账号（设备码授权登录）

## 使用方法

**双击 `legacy\bailian\run_bailian_report.bat` 即可。**

生成成功后窗口自动关闭；失败时窗口会停留，方便查看错误
（同样的错误信息始终记录在 `legacy/bailian/report/run.log` 中）。

- token 有效时：立即生成报表。
- token 过期时：自动在浏览器打开授权页，请确认或扫码后脚本继续
  （最多尝试 2 轮，每轮等待 240 秒）。
- 运行结束后窗口会停留，方便查看结果。

也可以在终端手动运行：

```powershell
powershell -ExecutionPolicy Bypass -File .\legacy\bailian\quota_report.ps1
```

## 报表内容

只包含 `free_tier.quota.status` 为 `valid`（额度有效）的模型，与官网一致。
各列含义：

- `ModelID` — 模型 ID
- `Remaining` — 剩余免费额度（含单位）
- `Total` — 免费额度总量（含单位）
- `UsedPct` — 已用百分比
- `ResetDate` — 额度重置日期（yyyy-MM-dd）

`expire`（额度周期已过）和 `exhaust`（已用尽）状态的模型会被过滤掉。

## 注意事项

- 若报表 CSV 正被 Excel 占用，脚本会报错退出（不会另存时间戳副本）；
  关闭 Excel 后重跑即可覆盖同一份 `quota_report.csv`。
- 所有文件名均使用纯英文（ASCII），避免 `cmd.exe` 和 PowerShell 的
  代码页/编码问题。
- 退出码：`0` 成功，`1` 认证失败，`2` 无有效模型，`3` 未知错误。
