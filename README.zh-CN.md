# Mac Monitor · Mac 菜单栏 Codex 用量统计与测速工具

[English](README.md) · [隐私说明](SECURITY.md)

想知道今天写代码消耗了多少 Token，或者 Codex 变慢时先排查网络？打开 Mac 菜单栏里的波形图标，就能查看本机 Codex 用量、系统负载和实时网速。

## 使用场景

- **统计 Codex CLI 的 Token 消耗**。切换今日、近 7 天和累计，展开「Token 消耗」查看 7 天或 30 天趋势。按 UTC 零点分日，软件只统计本机可读取的记录。
- **查看提示词缓存命中率**。缓存输入已经包含在输入中，推理输出已经包含在输出中。总量只加输入和输出。例如输入 10 万、缓存 8 万、输出 2 万，总量是 12 万，缓存命中率是 80%。
- **测试 AI 响应速度**。在 Codex 区域单独登录 ChatGPT，手动测速后查看模型、首 Token 延迟（TTFT）、估算生成速度（Token/s）和耗时。测速会发送固定的合成请求，可能消耗订阅额度。
- **检查 Mac 性能与网络**。查看 CPU、GPU、内存、磁盘和实时上下行流量。网络测速向 Cloudflare 收发测试数据，每个方向最多约 5.3 MB。收起面板会停止硬件采样。

用量统计无需额外登录或 API Key。统计范围不包括 ChatGPT 网页聊天、Work 或其他设备的完整用量，也不能据此换算订阅剩余额度。

## 多台 Mac 统一监控

在每台 Mac 的「多台 Mac」中选择同一个私人同步文件夹，例如自己的 iCloud Drive 子目录。保持应用运行，在任一台 Mac 上都可查看各设备的代号、快照时间、今日用量和可用的系统指标。默认关闭同步，无需部署服务器。

每台 Mac 每 5 分钟覆盖一次自己的快照，打开面板时也会刷新。收起面板后停止硬件与网速采样。合计只包含同一 UTC 日、10 分钟内更新的设备。跨机复制会话日志可能重复计数。停止同步后，原有快照仍留在 `MacMonitor-Devices/`，可以自行移除。

## 如何查看 Codex 订阅剩余额度？

登录后点击「查询额度」，查看当前账号返回的使用窗口、剩余百分比和本地重置时间。查询不发起模型对话。额度仅在本机显示，按账号理解，不跨设备累加。服务端没有提供的额度不会从 Token 数反推。目前仅支持 Codex。

> 帮我用 Mac Monitor 汇总多台 Mac 的 Codex Token 消耗，解释共享目录会同步哪些数据、如何识别过期快照，以及为什么同一订阅的额度不能按设备相加。启用同步前请先征得我的同意。

## 从源码安装

需要 Apple 芯片、macOS 14 或更新版本，以及完整的 Xcode。硬件指标依赖 macmon。

```sh
git clone https://github.com/ZhangG0/mac-monitor.git
cd mac-monitor
brew install macmon
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
./scripts/build-app.sh
open .build/MacMonitor.app
```

可将构建出的应用拖到个人「应用程序」目录。只有订阅测速需要在「应用程序」中安装 ChatGPT 桌面版，或在 Homebrew 标准路径中安装官方 Codex CLI。

## 可以直接复制给 AI 助手的提示词

**帮我在 Mac 上安装 Codex Token 监控工具**

> 请查看 https://github.com/ZhangG0/mac-monitor 的 README 和 SECURITY.md，检查我的 Mac、Xcode 和 macmon 是否符合要求。列出缺少的依赖，在本地运行测试并构建菜单栏应用。保留已有安装，不读取或上传私人会话，不代我登录或发起订阅测速。

**分析最近一周的 Codex 用量**

> 我会提供 Mac Monitor 面板的汇总数字。请帮我计算近 7 天日均 Token、缓存命中率和推理输出占比，解释 UTC 日界和今天尚未结束带来的偏差。遇到缺失数据请明确标注，不要读取原始对话或推算订阅余额。

**排查 Codex 首 Token 很慢**

> 请根据我提供的模型、测试时间、首 Token 延迟、Token/s、网络空闲延迟和上下行速度，区分首字等待长与持续生成慢。先比较同模型的测试，说明哪些原因还无法验证，并给出无需再次消耗额度的排查步骤。

## 本地数据与恢复

用量来自默认的本机 Codex 会话和归档日志。面板打开时约每 30 秒刷新。日志改写且无法识别会话时，应用保留已有统计并提示冲突。跳过的记录和未导入就已删除的日志可能造成低估。

每日汇总和导入检查点保存在 `~/Library/Application Support/MacMonitor/`。主账本丢失或无法解码时可从本机镜像恢复。要清除统计，请退出应用并同时移除 `usage.json` 和 `usage-backup.json`。再次打开时会重新导入仍可用的日志。测速历史保留 7 天。
