# Token监测 (Token Usage Monitor)

[![CI](https://github.com/w93139/token-usage-monitor/actions/workflows/ci.yml/badge.svg)](https://github.com/w93139/token-usage-monitor/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/w93139/token-usage-monitor)](https://github.com/w93139/token-usage-monitor/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-black.svg)](LICENSE)

本地优先的 Codex 插件与 macOS 菜单栏应用，用于查看任务 Token、API 用量、额度窗口和重置时间。提示词、回复正文、API Key 和账号邮箱不会被持久化。

账号断线时会显示是否有历史额度。任务卡分别显示最近实测上报、重置或估计事件的时间以及本地读取时间。API 明细和用量详情默认收起。趋势覆盖今天及之前 13 个本地自然日，空缺表示未上报。已有桌面安装升级时保留 API 接收。

多个使用同一数据目录的 MCP 会话共用一条额度采集连接，负责采集的会话退出后由其他会话接管。打开面板会立即读取所选任务，随后每 5 秒检查任务库和日志变化。展开用量详情时刷新趋势，收起后暂停桌面端历史请求。

## 安装与运行

从 [最新 Release](https://github.com/w93139/token-usage-monitor/releases/latest) 下载 macOS arm64 ZIP，解压后将 `Token监测.app` 移入“应用程序”并启动。要求 Apple Silicon、macOS 13+，以及已登录的本地 Codex／ChatGPT 环境。

公开构建采用 ad-hoc 签名，尚未完成 Developer ID 签名与 Apple 公证；首次打开如被 Gatekeeper 拦截，在“系统设置 → 隐私与安全性”中确认打开。

从源码构建需要 Swift 5.8+：

```sh
macos/TokenUsageMonitor/scripts/build_app.sh
open 'macos/TokenUsageMonitor/dist/Token监测.app'
```

插件能力定义见 [SKILL.md](skills/token-usage-monitor/SKILL.md)。

## 主要功能

- 菜单栏余量圆环，可选择 Codex、OpenAI API、DeepSeek API 或自定义渠道。
- 面板打开时立即读取任务与上下文，之后每 5 秒刷新；所有详情面板收起后暂停详情读取，仍更新菜单栏所选额度。
- 从当前上下文旁的“切换任务”查看最近 5 个其他未归档任务，或按名称、编号搜索最近 100 条记录（含归档）。选中后返回上下文，可随时恢复跟随最近活动。
- 最近可用的任务上下文快照，独立显示读取时间、过期与不可用状态。
- API 输入、输出、缓存和推理 Token 记录，以及本地设置的 Token 预算。
- 14 天用量图、额度重置倒计时、本地提醒、可置顶余量浮标和登录启动。
- GitHub Release 更新检查，可在设置中关闭；左键菜单栏百分比打开面板，右键或 Control 点按百分比即可在图标下方选择“退出”。面板底部也可直接退出。
- 底部显示预计月订阅续费日期与剩余天数：填一次即可按月推算，短月取月末后恢复原日期；可修改或清除，无需网页登录。
- 系统毛玻璃背景与轻薄卡片，悬停亮边和按下反馈，适配降低透明度与减少动态效果。

1.7.3 新增本地月度续费推算与毛玻璃交互；不引入浏览器、网页后台进程或网站登录。

1.7.2 修复桌面 Codex 升级后路径变化与认证过期导致的停更，支持失败后重连。历史额度保留原更新时间，不会伪装成实时余量。

## 重置卡到期保护（本地）

可用卡片会排除已过期和服务端已移除的记录；详情查询临时缺失时保留仍在有效期内的缓存，不把历史卡片复活。

独立后台脚本 `scripts/reset_credit_worker.py` 默认关闭。只有用户明确授权后，才为指定账号开启；配置示例：

```sh
python3 scripts/reset_credit_worker.py --configure --account-id '<accountId>' --lead-minutes 30
python3 scripts/reset_credit_worker.py --dry-run
python3 scripts/reset_credit_worker.py --status
python3 scripts/reset_credit_worker.py --disable
```

无参数运行后台轮询服务；macOS 可由用户 LaunchAgent 在登录后常驻。所有当前及未来新获得的卡都在到期前 30 分钟内才具备自动使用条件，每次以服务端当前卡片 ID、账号及有效期为准。额度用尽、用量升高、普通刷新均不会触发提前兑换，也不会购买或使用付费额度。全额度已为零时无需清零，后台继续等候；成功以服务端兑换结果为准，单纯卡片消失不记作成功。

每次兑换保留幂等键，网络结果不明时使用同一键重试，并记录结果供查询。状态及通知只保存用量与操作元数据。机器关机、休眠、退出登录、断网或账号认证失效时无法保证到期前执行；唤醒后只处理尚未过期的卡。`--disable` 立即取消未来自动兑换，重启不会重新开启。

## API 接入

新安装的 macOS 应用在设置中打开“启用本机 API 接收端”后，可向仅绑定本机的 `POST http://127.0.0.1:47821/v1/usage` 上报响应中的 usage 元数据，也可调用插件的 `record_api_usage`。支持 OpenAI 与兼容接口的计数字段；最终 usage 缺失时不记录，重复请求不累加。

监测器不代理模型请求，不截取 HTTPS 流量，也不需要服务商密钥。调用方只发送用量计数与必要的标识，不能发送提示词、回复正文或凭据。载荷、流式示例与渠道设置见 [API 接入指南](docs/API_INTEGRATION.md)。

## 隐私与计数边界

- 任务累计量来自本地 Codex 数据库，可能重复计入历史输入；父任务是否含全部子代理用量尚未核实。
- 上下文是日志最近一次可用的 usage 元数据，不能保证反映随后发生的全部变化。应用只在内存中有界读取日志尾部（最多 4 MiB），不保存对话正文。
- 本地检查时间与用量上报时间分别显示；压缩后的不一致合成估计暂不作为准确用量，等待后续有效统计。
- 任务名只取明确标题；无标题显示“未命名任务＋短编号”。不会用首条提示词充当标题。
- 实时任务计数依赖所连接 App Server 暴露相应事件；缺失数据表示不可用，不能当作零。
- 账号统计依赖 Codex 账号认证；仅 API Key 或 Bedrock 认证不能取得相同账号摘要。
- 额外重置只能在服务实际提供后检测；普通采集器不预测、购买或消耗重置次数；独立后台服务只有在用户显式开启的临期策略下才会兑换有效重置卡，也不把订阅额度换算成虚构的固定 Token 总额。
- API 预算由用户本地填写，并非服务商实际余额。
- 续费日期是本地预计值，不核验订阅或扣款状态；取消、暂停、换账号或改套餐后请修改或清除。

## 数据与通知

插件启用时运行后台采集器；默认每 60 秒轮询。可用 `TOKEN_USAGE_MONITOR_POLL_SECONDS` 设置不低于 15 秒的间隔。

本地 SQLite 位置：

- macOS：`~/Library/Application Support/Token Usage Monitor/usage.sqlite3`
- Linux：`${XDG_DATA_HOME:-~/.local/share}/token-usage-monitor/usage.sqlite3`

默认在用量达到 80%、95%、100% 时提醒，重置前 30 分钟提醒；检测到新额外重置时通知一次。用 `configure_usage_alerts` 修改设置，或设 `TOKEN_USAGE_MONITOR_DISABLE_NOTIFICATIONS=1` 禁用进程通知。

## 开发与许可

依赖外部 Python 包之前的基础测试入口（Python 3.9+）：

```sh
python3 -m unittest discover -s scripts/tests -v
```

贡献与所需检查见 [CONTRIBUTING.md](CONTRIBUTING.md)，私密漏洞报告见 [SECURITY.md](SECURITY.md)，版本记录见 [CHANGELOG.md](CHANGELOG.md)。采用 [MIT License](LICENSE)。
