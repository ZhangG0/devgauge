# Mac Monitor · Codex token tracker for the macOS menu bar

[中文说明与提示词](README.zh-CN.md) · [Build from source](#build-and-install) · [Privacy](SECURITY.md)

Track **OpenAI Codex CLI token usage** and subscription limits across your workflow on Apple silicon, measure time to first token (TTFT) and tokens per second, and check live network traffic alongside CPU, GPU and memory. Native Swift and SwiftUI, with a Chinese interface.

在 Mac 菜单栏查看 Codex 每日 Token 消耗、缓存命中率和用量趋势，手动测首 Token 延迟、生成速度和网速。

| Question | Where to look |
| --- | --- |
| How many Codex tokens did I use today? | Select 今日, 7 天 or 累计 for today, the last seven UTC days or all imported history. Expand Token 消耗 for the 7/30-day chart and cache hit rate. |
| Is Codex slow or is my connection slow? | Compare a manual Codex streaming benchmark with a separate Cloudflare speed test. Different endpoints make this a diagnostic clue, not a definitive diagnosis. |
| Can I monitor my Mac without running a dashboard server? | Open the menu bar panel for Apple silicon system metrics and live Wi-Fi/Ethernet throughput. Close it to stop hardware sampling. |

Local usage tracking needs **no API key or additional sign-in**. It covers available local Codex rollout logs only. Local logs alone cannot show your account limits, API bill or usage on other devices. Quota checks and the optional benchmark require separate sign-in. The benchmark runs a synthetic prompt and can consume subscription quota.

## Prompts for a coding assistant

**Build and verify locally**

> Review https://github.com/ZhangG0/mac-monitor and its SECURITY.md. Check my macOS version, Apple silicon, Xcode and macmon. Show missing prerequisites, run the Swift tests and build the menu bar app locally. Do not sign in, run paid benchmarks, upload logs or replace an installed copy.

**Understand my Codex usage**

> Help me interpret Mac Monitor's 7-day Codex token usage using only the totals I provide. Explain UTC day boundaries, cached input and reasoning output. Calculate cache hit rate without counting cached tokens twice. Flag incomplete coverage and avoid estimating my remaining quota.

## Build and install

Requires macOS 14 or later, the full Xcode toolchain for XCTest, and [macmon](https://github.com/vladkens/macmon) for hardware metrics. Mac Monitor uses the read-only `macmon pipe` command and never starts its server.

```sh
git clone https://github.com/ZhangG0/mac-monitor.git
cd mac-monitor
brew install macmon
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
./scripts/build-app.sh
open .build/MacMonitor.app
```

The script builds an ad-hoc signed app. Drag it into Applications if you want to keep it there. No administrator access is required for an install in your own Applications folder.

## Multi-Mac dashboard and Codex subscription limits

Choose **多台 Mac → 选择共享目录** on each Mac and select the same private folder synced by your own service, such as iCloud Drive. Keep the app running. Each installation writes one replaceable JSON snapshot to `MacMonitor-Devices/` every five minutes and on panel refresh. A random device code identifies each row. The dashboard shows today's local token total per Mac, snapshot age and available CPU, GPU, RAM and transfer rates. Hardware and traffic are only sampled while the source panel is open. Today's UTC total excludes previous days and snapshots older than ten minutes. Copied logs on multiple Macs can be counted more than once. Stop sync on each device before deleting snapshots. Use a dedicated folder accessible only to you.

For **Codex quota**, sign in and click **查询额度**. The [Codex App Server](https://developers.openai.com/codex/app-server/) reads `account/rateLimits/read` without starting a model turn. The panel shows remaining percentages for returned Codex windows and local reset times when provided. Values apply to the signed-in profile, stay in memory and are never summed across devices. No API billing, monetary balance or other provider quotas are inferred.

> Help me set up a private multi-Mac Codex usage dashboard with Mac Monitor. Explain what leaves each Mac, how to recognize stale data and why shared subscription limits must not be added across devices. Ask before enabling sync.

## Codex subscription benchmark

Install the ChatGPT desktop app in `/Applications` or put the official Codex CLI in a standard Homebrew bin directory. In the Codex section of Mac Monitor, select **登录 ChatGPT** (Sign in with ChatGPT), copy the device code from the panel, then open the official authorization page and paste it. Authorization status updates when you return. Sign-in and benchmarking are separate actions, and Mac Monitor uses a dedicated Codex profile.

The Codex button sends one synthetic counting prompt through the local [Codex App Server](https://learn.chatgpt.com/docs/app-server). The process uses stdio and a temporary turn with shell tools, web search, plugins and hooks disabled. The benchmark checks for managed ChatGPT authentication before submitting a turn. API-key authentication is rejected. It can consume subscription quota.

First-token latency measures the interval from submitting the turn to receiving the first visible text delta. Token/s divides the server-reported output tokens minus reasoning tokens by the span between the first and last visible deltas. Streaming buffers and model changes affect both values.

## Network

The manual test measures single-stream HTTPS download and upload throughput and median idle HTTP round-trip time against [Cloudflare's measurement endpoints](https://developers.cloudflare.com/network-quality/reference/measurement-endpoints/). A run transfers up to roughly 5.3 MB each way using generated test bytes. The endpoint receives the normal source IP for the connection. Interface rates come from local OS byte counters for active physical Ethernet and Wi-Fi interfaces. VPN traffic is visible on the underlying interface.

## Local data and portability

Private files are stored under `~/Library/Application Support/MacMonitor/`. The app writes JSON with owner-only access. Benchmark results expire after seven days. Hardware samples never reach disk.

Codex usage is aggregated daily in UTC from the default local rollout and archive directories. The first import scans the existing logs in a short-lived worker process. Later imports seek to the last complete line. Anonymous file digests and offsets prevent duplicate imports when the same rollout is archived. The app only saves numerical totals and import checkpoints, including cached input and reasoning output as subsets. The success rate uses observed completed and failed turns with a supported terminal signal. Interrupted and ambiguous turns are excluded. Forks and ambiguous counter resets are skipped to avoid counting inherited tokens. Totals cover available local history. Data deleted before import cannot be recovered.

While the panel is open, the app checks for updates about every 30 seconds. It enumerates the log directories but skips opening unchanged complete files using their size and modification date. Sampled SHA-256 fingerprints check the beginning and end of previously imported data. Same-name logs with distinct session IDs get separate checkpoints. Ambiguous rewrites are flagged and paused. Changes confined to the unsampled middle or preserving both metadata fields can go undetected. Legacy checkpoints acquire fingerprints on first refresh.

A local mirror (`usage-backup.json`) can restore a missing or undecodable `usage.json`. This is not versioned history. To erase the stored totals, quit the app and remove **both** files. Available rollout logs will be imported again on next use.

The `MonitorCore` package exposes Codable snapshots independent of the UI. ChatGPT and Work usage source fields are reserved. This version uses only the Codex local rollout source.

See [SECURITY.md](SECURITY.md) for the file and process boundaries.
