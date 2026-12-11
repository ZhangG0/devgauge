# Mac Monitor

A local-first, minimal macOS menu bar monitor. One icon, one panel. **Development preview**, not a released or notarized application.

## Scope

- Apple Silicon/macOS 14+: on-demand CPU/GPU activity, RAM, disk space, CPU temperature and network traffic via macmon and native APIs. Missing sensors display `—`.
- Manual networkQuality test: bandwidth and measured idle latency (not live RTT); retain numerical results for seven days.
- Local Codex rollout import: long-term daily UTC token totals, cached input and reasoning output subsets. No hardware history, server, telemetry or database.
- Task success rate only when explicit terminal status is available. Unknown and interrupted turns are excluded; old logs often lack explicit success. No claim of account-wide coverage.
- **Pending**: active Codex subscription benchmark, accurate streamed visible-token TPS/TTFT, native macOS integration tests and resource measurements. The benchmark button is disabled rather than issuing unverified requests. See ROADMAP.md.

## Build on a Mac

Install Xcode command line tools and `macmon` via Homebrew (`brew install macmon`). Review the source before running. No sudo, network daemon or automatic dependency download from the application.

```sh
swift test
./scripts/build-app.sh
open .build/MacMonitor.app
```

The development build is ad-hoc signed locally. The app has no Dock icon. The Linux Swift test suite exercises only MonitorCore, not SwiftUI or macOS commands. No claim of successful macOS build until tested there.

## Data

Private local directory `~/Library/Application Support/MacMonitor/` (0700), files 0600. `usage.json` contains numeric daily aggregates plus rollout filenames/checkpoints, not conversation text. Long-term usage is retained without automatic expiry; import only runs when the panel opens. If source logs are deleted before import, missing data cannot be recovered. `benchmarks.json` contains seven days of numeric network results, pruned on open and after a new test. Delete the local directory to reset; never commit or share it. Import does not modify Codex logs.

The conservative parser accepts matching cumulative and last-request increments, skips duplicates, ambiguous jumps, resets, oversized lines and explicit forks. Unmarked copied history, newer/paginated log formats, alternate CODEX_HOME locations, file replacements and incomplete records can make totals inaccurate or incomplete. The importer does not claim exact accounting. It scans original logs on first use; subsequent imports seek to stored offsets. Initial IO can be significant for large histories. No background monitoring while the menu is closed is intended; verify actual SwiftUI lifecycle and process cleanup on a Mac.

## Portability

`MonitorCore` is a Swift package with Foundation-only parsing and storage, independent of SwiftUI. The JSON format is versioned. Other hosts can use the schema or add a small CLI adapter later, without changing persisted data. No Paperclip dependency.

## Security

See SECURITY.md. The repository must contain source code and synthetic test data only. No credentials, session logs, device identifiers or personal usage data.

References: [macmon](https://github.com/vladkens/macmon), [networkQuality manual](https://manp.gs/mac/8/networkQuality), [Codex App Server](https://developers.openai.com/codex/app-server/).
