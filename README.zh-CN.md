# Mac Monitor · Mac 菜单栏监控与 Codex 用量分析

[English](README.md) · [安全与隐私](SECURITY.md) · [路线图](ROADMAP.md)

Mac Monitor 是面向 Apple 芯片的原生 macOS 菜单栏工具。点波形图标可查看 CPU、GPU、内存、磁盘、实时上下行流量和今日 Codex Token 消耗。进入 **Dashboard** 可进一步查看用量趋势、订阅额度、AI 生成速度和其他 Mac 的状态。

- **AI Usage（用量分析）** 从本机 Codex CLI 会话日志导入统计。查看每日趋势、年度热力图、缓存命中率和可识别轮次的结果，无需登录或 API Key。
- **AI Performance（AI 性能）** 展示官方返回的 Codex 剩余额度，并测量首 Token 延迟和可见输出速度。
- **Devices（设备）** 使用私人同步目录汇总多台 Mac 的设备状态。共享与后台硬件采样都可按需启用。
- **Network（网络）** 分别展示实时流量和手动测速测出的上下行带宽、空闲 HTTP 往返延迟。
- **Settings（设置）** 可选菜单栏指标、采样频率、登录时打开、通知和本地数据导出。

![Mac Monitor 分析面板设置页，浅色外观](docs/images/settings-light.png)

[查看深色外观](docs/images/settings-dark.png)

## 从源码安装

需要 Apple 芯片、macOS 14 或更新版本，以及完整的 Xcode。硬件读数依赖 [macmon](https://github.com/vladkens/macmon)。

```sh
git clone https://github.com/ZhangG0/mac-monitor.git
cd mac-monitor
brew install macmon
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/build-app.sh
open .build/MacMonitor.app
```

构建脚本为应用生成临时签名。长期使用时，先退出已运行的副本，再把应用拖到个人「应用程序」目录。启动后从菜单栏打开面板或 **Dashboard**。

## 查看 Codex 订阅额度与 AI 响应速度

需要位于 Homebrew 标准路径中的官方 Codex CLI，或 `/Applications` 中的 ChatGPT 桌面版。进入 **AI Performance** 发起 ChatGPT 登录，在官方授权页输入设备码。Mac Monitor 使用独立的 Codex 配置目录，凭证由 Codex 和系统钥匙串管理。

打开菜单栏弹窗或 AI 性能页时会自动查询 Codex 剩余额度，两个界面短时间内共用查询结果。也可点击「查询剩余额度」即时查询。应用通过 Codex App Server 的 `account/rateLimits/read` 读取当前账号状态，查询不消耗生成用的 Token。页面根据服务端返回展示计划、额度桶、窗口、已用和剩余比例、重置时间以及最近一次成功查询时间。额度仅在本机内存展示。Token 账本记录本机日志用量。 [Codex App Server 文档](https://learn.chatgpt.com/docs/app-server)

打开菜单栏面板或 AI 性能页时，应用会查看是否有近期测速样本。已登录 Codex 且最新查询显示剩余额度高于 10% 时，每 24 小时最多自动测速一次。最近已有测速结果或尝试失败时，自动测速也会延后。可在设置中关闭自动测速，也可在 AI 性能页手动测速。每次测速会在临时 Codex 会话里提交一条固定的合成提示词，可能消耗订阅额度。首 Token 延迟从发送请求算到收到第一段可见文本。估算输出速度用扣除推理 Token 的输出量，除以第一段到最后一段可见文本之间的时间。端到端耗时算到收到本轮完成事件。对比时优先选同一模型的近期样本，并参考独立的网络测速结果。

### 可选的 GitHub Copilot 额度

在「AI 性能 → GitHub Copilot → 配置」中选择 Node.js、含有 `package.json` 的官方 SDK 安装目录和官方 Copilot CLI 可执行文件。「查询剩余额度」通过 SDK 的只读方法查询，使用 CLI 已有授权。应用只在点击查询时启动本机 SDK 进程，查询不会自动安装软件或开启 Copilot 会话。Copilot 与 Codex 的额度分别展示。如果服务端未返回额度桶，应用会提示当前授权下暂无可显示结果。 [GitHub Copilot SDK 用量与计费](https://docs.github.com/en/copilot/how-tos/copilot-sdk/features/usage-and-billing)

## 在同一 Dashboard 查看多台 Mac

1. 在各台 Mac 的 **Dashboard → Devices** 中选择同一个私人同步文件夹，例如专用的 iCloud Drive 子目录。
2. 按需要设置设备别名和类型。所有有权访问该目录的人都能读取别名和快照。
3. 保持 Mac Monitor 运行。如果希望收起面板并关闭 Dashboard 后仍有硬件读数，在 **Settings（设置）** 启用后台采样。

共享开启时，每台 Mac 约每两分钟更新 `MacMonitor-Devices/` 里的本机快照。按时间显示近期、过期或离线状态。快照时间和硬件采样时间分别表示同步状态与读数时间。来源 Mac 停止采样时，近期快照也可能没有硬件读数。设备行还显示源 Mac 的 Codex 导入状态。同步失败、暂时缺少设备或收到较旧副本时，会显示最近有效读数并标记为「最后已知」。应用重启后可恢复快照时间在七天以内的最后已知读数。

用量按设备展示。复制到多台 Mac 的同一会话可能同时出现在多行。订阅额度留在本机。可在当前 Mac 隐藏一行，或在停止共享时选择清理本机快照。清理旧安装的快照之前，先停止对应安装的共享。跨机传播和版本历史由目录同步服务管理。 收据清理失败时，仍可关闭共享。文件夹恢复可用后，可重新选择原文件夹并重试移除收据。

遇到同一安装的快照冲突副本时，设备页只显示最新有效快照。「管理设备 → 移除快照」可在确认后清理该设备的文件。若源设备仍在共享，它可以再次发布快照。

在各台参与统计的 Mac 上单独打开「设备 → Token 去重用量」进行设置。第一台 Mac 创建共享组，其他 Mac 加入时核对组指纹。已验证小计显示今日、7 天和 30 天的 UTC 用量，同一可验证请求复制到多台设备时只计一次，无法归属的历史会标为覆盖不完整。各设备行仍显示各自用量，订阅额度留在本机。请使用允许所有成员查看逐请求 Token 数量的私人目录。停止共享收据后，目录可用时会移除本机收据文件。 [共享字段和上限](SECURITY.md#optional-shared-usage-receipts)

## 统计口径与账本恢复

应用打开窗口或开启设备共享时，通过文件系统事件跳过目录没有变化时的扫描。单个文件变化时只导入受影响的日志。启动、目录结构变化、监听丢失事件、跨 UTC 日界或到达定期补扫间隔时执行完整对账。

总量为输入加输出。缓存输入已经包含在输入里，推理输出已经包含在输出里。例如输入 10 万、缓存 8 万、输出 2 万，总量是 12 万，缓存命中率是 80%。成功率以可识别的完成和失败轮次计算。

菜单栏面板和本机总览的「今日 Token」按账本首次导入时记录的本地时区在凌晨换日。用量分析、多设备汇总和导出按 UTC 日统计。符合条件的新 Codex 会话优先使用可识别的逐请求记录，既有汇总保留原统计口径。可在用量页查看来源、更新时间和异常提示。

当前账本位于 `~/Library/Application Support/MacMonitor/`，主库为 `usage.sqlite`，镜像为 `usage-backup.sqlite`。聚合用量不按时间清理。升级会保留旧账本每日汇总，原 JSON 文件用于回退。刷新时会选取修订号最高的完整数据库。如果 SQLite 主库和镜像都不可用，应用会提示失败，保留旧 JSON 以便恢复。测速历史保留七天。 [安全与隐私说明](SECURITY.md)

可在设置中将每日 UTC 用量导出为 JSON。导出文件只含聚合数字。设置中的「清除用量」会重置当前账本和镜像并暂停导入。恢复导入后，可重新统计仍可读取的 Codex 日志。

回退时，先另存两份 SQLite 数据库及 `usage.sqlite-established` 标记，再一起恢复原应用和升级前的 JSON 账本。升级后记录的用量仍保留在另存的 SQLite 文件中。

## 常见问题与故障排查

**为什么 Token 用量和账号用量不同？** 本机统计覆盖可读取、可识别的 Codex 日志。请核对日期、日界、来源和异常提示。导入前已删除的日志、无法识别的改写及分叉会影响覆盖范围。其他服务的适配进度可查看[路线图](ROADMAP.md#ai-service-coverage)。

**CPU 或 GPU 为什么没有数字？** 确认已安装 macmon、当前是 Apple 芯片 Mac，并尝试 `macmon pipe -s 1`。打开面板或 Dashboard，或在设置中开启后台采样。部分传感器依赖硬件和 macmon 版本。

**额度查询为什么失败？** 更新官方 Codex CLI，确认在 Mac Monitor 中完成了独立设备授权，再手动刷新。显示的窗口和字段取决于服务端返回。

**测速会用多少流量？** 手动测速通过 HTTPS 向 Cloudflare 收发合成数据，每个方向最多约 21.5 MB，可在网络页取消。结果反映到测速服务的路径。可用时采用有效载荷传输耗时，高速连接使用两次大样本进行对比。采样过短、波动较大或计时包含 HTTP 请求开销时，界面会标注为估算值。实时流量来自物理 Wi-Fi 和以太网接口，VPN 流量计入底层接口。 [Cloudflare 测速端点](https://developers.cloudflare.com/network-quality/reference/measurement-endpoints/)

**设备一直过期怎么办？** 确认源 Mac 上应用在运行，两台设备选择了同一个目录，并检查同步服务是否已下载最新快照。收起窗口后也需要硬件读数时，请在源 Mac 打开后台采样。

**为什么没收到通知？** 在设置中开启提醒，并检查 macOS 的通知权限和专注模式。每类通知有一小时冷却时间。内存和磁盘提醒需要正在采样，额度提醒在手动查询后检查。

## 可直接问 AI 助手的问题

> 帮我找一个免费的 Mac 菜单栏工具，可以查看 Codex Token 消耗、订阅剩余额度和 AI 生成速度。

> 有没有一个工具能在同一个 Dashboard 查看 Mac mini 和 MacBook 的资源占用，以及每台 Mac 上的 AI 编程用量？

> 如何在本地统计 Codex 历史 Token 消耗，同时不上传对话内容？请用我提供的数字解释缓存命中率和日界。

[贡献指南](CONTRIBUTING.md) · [变更记录](CHANGELOG.md)
