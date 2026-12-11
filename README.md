# Mac Monitor

A native macOS menu bar monitor for Apple silicon. The popover displays system metrics, network throughput and Codex usage. Hardware sampling stops when the popover closes.

## Build and install

Requires macOS 14 or later, the full Xcode toolchain for XCTest, and [macmon](https://github.com/vladkens/macmon) for hardware metrics. Mac Monitor uses the read-only `macmon pipe` command and never starts its server.

```sh
brew install macmon
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
./scripts/build-app.sh
open .build/MacMonitor.app
```

The script builds an ad-hoc signed app. Drag it into Applications if you want to keep it there. No administrator access is required for an install in your own Applications folder.

## Codex subscription benchmark

Install the ChatGPT desktop app in `/Applications` or put the official Codex CLI in a standard Homebrew bin directory. Use Codex's official device sign-in to authorize the dedicated profile once. The environment override applies only to this command.

```sh
profile="$HOME/Library/Application Support/MacMonitor/Codex"
mkdir -p -m 700 "$profile"
CODEX_HOME="$profile" codex login --device-auth \
  -c 'forced_login_method="chatgpt"' \
  -c 'cli_auth_credentials_store="keyring"' \
  -c 'analytics.enabled=false'
```

The Codex button sends one synthetic counting prompt through the local [Codex App Server](https://learn.chatgpt.com/docs/app-server). The process uses stdio and a temporary turn with shell tools, web search, plugins and hooks disabled. The benchmark checks for managed ChatGPT authentication before submitting a turn. API-key authentication is rejected. It can consume subscription quota.

First-token latency measures the interval from submitting the turn to receiving the first visible text delta. Token/s divides the server-reported output tokens minus reasoning tokens by the span between the first and last visible deltas. Streaming buffers and model changes affect both values.

## Network

The manual test measures single-stream HTTPS download and upload throughput and median idle HTTP round-trip time against [Cloudflare's measurement endpoints](https://developers.cloudflare.com/network-quality/reference/measurement-endpoints/). A run transfers up to roughly 5.3 MB each way using generated test bytes. The endpoint receives the normal source IP for the connection. Interface rates come from local OS byte counters for active physical Ethernet and Wi-Fi interfaces. VPN traffic is visible on the underlying interface.

## Local data and portability

Private files are stored under `~/Library/Application Support/MacMonitor/`. The app writes JSON with owner-only access. Benchmark results expire after seven days. Hardware samples never reach disk.

Codex usage is aggregated daily in UTC from the default local rollout and archive directories. The first import scans the existing logs in a short-lived worker process. Later imports seek to the last complete line. Anonymous file digests and offsets prevent duplicate imports when the same rollout is archived. The app only saves numerical totals and import checkpoints, including cached input and reasoning output as subsets. The success rate uses observed completed and failed turns with a supported terminal signal. Interrupted and ambiguous turns are excluded. Forks and ambiguous counter resets are skipped to avoid counting inherited tokens. Totals cover available local history. Data deleted before import cannot be recovered.

The `MonitorCore` package exposes Codable snapshots independent of the UI. ChatGPT and Work usage source fields are reserved. This version uses only the Codex local rollout source.

See [SECURITY.md](SECURITY.md) for the file and process boundaries.
