# Mac Monitor

[简体中文](README.zh-CN.md) · [Installation](#build-and-install) · [Privacy](SECURITY.md) · [Roadmap](ROADMAP.md)

Mac Monitor is a native macOS menu bar monitor for Apple silicon. Check CPU, GPU, memory, disk, live network traffic and today's OpenAI Codex token use in the popover. Open **Dashboard** for local AI coding usage, Codex subscription quota, response benchmarks and snapshots from your other Macs.

- **AI Usage** reads local Codex CLI rollout logs. View daily trends, a yearly activity heatmap, cache hit rate and observed turn outcomes without an account or API key.
- **AI Performance** shows service-reported Codex quota and benchmarks time to first Token and visible output speed.
- **Devices** displays each participating Mac's last known status using a private shared folder. Sharing and background hardware sampling are optional.
- **Network** separates live interface traffic from an on-demand bandwidth and idle HTTP round-trip test.
- **Settings** controls the menu bar metric, sampling intervals, open at login, opt-in alerts and local export.

![Mac Monitor Dashboard settings in light appearance, shown in Chinese](docs/images/settings-light.png)

[View dark appearance](docs/images/settings-dark.png)

## Build and install

Use an Apple silicon Mac running macOS 14 or later and a full installation of Xcode. Install [macmon](https://github.com/vladkens/macmon) for hardware readings.

```sh
git clone https://github.com/ZhangG0/mac-monitor.git
cd mac-monitor
brew install macmon
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/build-app.sh
open .build/MacMonitor.app
```

The build script produces an ad-hoc signed app. For a permanent installation, quit any running copy and move the bundle to your personal Applications folder. Click the waveform in the menu bar, then choose **Dashboard**.

## Codex quota and response benchmarks

Use the official Codex CLI in a standard Homebrew location or the CLI bundled with the ChatGPT desktop app in `/Applications`. In **AI Performance**, start **Sign In with ChatGPT** and enter the device code on the official authorization page. Mac Monitor uses a separate Codex profile with Codex-managed Keychain credentials.

The menu bar popover and AI Performance page check the remaining Codex quota when opened, reusing a result briefly across both views. **Check Remaining Quota** runs the same read-only query on demand. Both read `account/rateLimits/read` through the Codex App Server without starting a model turn. The dashboard shows the plan, buckets, windows, used and remaining percentages, reset times and last successful check as available. The result belongs to the signed-in account and stays in memory. Subscription limits come from the service. Local token totals describe only the files that Mac Monitor imported. [Codex App Server documentation](https://learn.chatgpt.com/docs/app-server)

When you open the menu bar panel or AI Performance, Mac Monitor checks for a recent speed sample. With a signed-in Codex account and fresh quota above 10%, it can automatically run one test every 24 hours. A recent sample or failed attempt also delays the next automatic test. You can turn off automatic testing in Settings or start a manual test in AI Performance. Each benchmark sends one fixed synthetic prompt in a temporary Codex session and may consume subscription quota. First-Token latency measures the time from sending the turn request to receiving the first visible text delta. Estimated output speed divides the reported output count minus reasoning tokens by the time between the first and last visible deltas. End-to-end duration ends when the client receives turn completion. Compare recent samples from the same model alongside the Network readings. Endpoint and model differences limit what these measurements can diagnose.

### Optional GitHub Copilot limits

In **AI Performance → GitHub Copilot → Configure**, choose Node.js, the installed official SDK package folder containing `package.json`, and your official Copilot CLI executable. **Check Remaining Quota** uses the SDK's read-only account quota method with the CLI's existing authorization. It starts a short-lived local SDK process, without installing software or starting a Copilot session. Copilot quota is displayed separately from Codex. If the service returns no quota buckets for the current authorization, the app reports that state. [GitHub Copilot SDK usage and billing](https://docs.github.com/en/copilot/how-tos/copilot-sdk/features/usage-and-billing)

## Monitor more than one Mac

1. In **Dashboard → Devices**, choose the same private, synced folder on each Mac, such as a dedicated iCloud Drive folder.
2. Give each Mac an optional alias and device type. Use an alias you are comfortable sharing with anyone who can read the folder.
3. Keep Mac Monitor running. To continue sampling with both app views closed, enable background hardware sampling in **Settings**.

Each installation writes one replaceable snapshot under `MacMonitor-Devices/`. The app attempts an update about every two minutes while sharing is active. Snapshots show current, stale or offline based on their age. A recent snapshot may have no hardware data if the source Mac stopped sampling. Check the hardware-sample time and the snapshot time separately. The row also shows the source Mac’s Codex import state. If a sync fails, omits a recent peer, or delivers an older version, the newest cached reading is labeled **Last known**. Last-known rows can be restored after a restart for up to seven days of snapshot age.

Usage stays grouped by device. A copied rollout can still appear on both source Macs. Account quotas stay local. **Hide** removes a row from this Mac’s display. **Remove Snapshot** deletes the selected device’s snapshots from the folder after confirmation. The device may publish again if sharing is still on. When conflict copies are available, the Dashboard displays the newest valid snapshot for that installation. **Stop Sharing** can keep or remove this Mac's snapshot. To remove an old installation's snapshot from the folder, stop that installation from sharing first. Your sync provider controls propagation and any version history. If receipt cleanup fails, **Stop Sharing** still turns sharing off. Select the same folder and retry receipt removal when it is available.

In **Devices → Deduplicated Token Usage**, set up receipt sharing separately on each participating Mac. Create the group on the first Mac and check the matching group fingerprint when joining from another Mac. The verified subtotal covers today, seven and thirty UTC days. It counts copied requests with the same verified identity once and shows incomplete coverage when it cannot attribute part of the history. Device rows still show device-local totals, and quota balances stay on the signed-in Mac. Use a folder where everyone with access may see per-request token counts. Stopping receipt sharing removes this installation's receipt files when the folder is available. [Shared receipt fields and limits](SECURITY.md#optional-shared-usage-receipts)

## Local usage and recovery

The importer reads available records in the local Codex sessions and archive folders. On macOS, a file-system event watcher skips quiet scans while a window or sharing is active. File events import only the affected rollouts. A full reconciliation runs at startup, after structural or dropped events, at UTC midnight, and periodically as a fallback. It keeps daily counts and hashed import checkpoints. Eligible new Codex threads use independently identifiable request records when present. Existing imported totals retain their original accounting. Input includes cached input and output includes reasoning, so total tokens equal input plus output. Cache hit rate is cached input divided by input. Observed completed and failed turns are the basis for the success rate.

Today's Token count in the menu bar panel and local overview rolls over at midnight in the local time zone recorded when the ledger first imports usage. Usage analysis, shared device totals, and exports use UTC.

Daily usage, charts and exports use UTC and include all imported history. The usage view shows import timing and data-quality warnings when available.

The active ledger and its mirror live in `~/Library/Application Support/MacMonitor/` as `usage.sqlite` and `usage-backup.sqlite`. Numeric usage stays in the ledger without a time-based expiry. Migration preserves existing daily totals and keeps the original JSON pair for rollback. A refresh uses the newest complete SQLite copy. If both copies are unavailable, the app reports the loss and keeps the older JSON files for recovery. Benchmark history is retained for seven days. [Security and privacy details](SECURITY.md)

**Settings → Export Daily Usage** saves daily UTC counts without source paths, checkpoints, or device data. **Settings → Clear Usage** resets the active ledger and recovery mirror and pauses local import. When you resume import, any still-available Codex rollouts can be imported again.

For rollback, save both SQLite copies and `usage.sqlite-established` separately before restoring the older app and its matching pre-upgrade JSON files. Keep the SQLite set to recover any usage recorded after the upgrade.

## FAQ and troubleshooting

**Why are the usage numbers different from my account usage?** Imports cover only supported records available on this Mac. Check source, time range, time zone and import warnings. Deleted records that were never imported, ambiguous rewrites and fork attribution can leave gaps. The [roadmap](ROADMAP.md#ai-service-coverage) lists coverage for other AI providers.

**Why are CPU or GPU blank?** Confirm that `macmon` is installed and that your Apple silicon Mac returns data with `macmon pipe -s 1`. Open the menu panel or Dashboard, or enable background sampling. Missing sensors depend on the host and macmon version.

**Why is quota unavailable?** Check that the official Codex CLI is current and finish device authorization for Mac Monitor. Retry the manual check in **AI Performance**. Available quota windows depend on the account and what the service returns.

**How much traffic does a speed test use?** The HTTPS test sends generated bytes and may transfer up to about 21.5 MB per direction. Cancel from **Network** if needed. Throughput depends on the route to Cloudflare. The app uses payload timing where available and compares two larger transfers on fast connections. It labels short or variable samples and timings that include HTTP request overhead as approximate. Live counters track physical Ethernet and Wi-Fi, with VPN traffic counted on the underlying interface. [Cloudflare measurement endpoints](https://developers.cloudflare.com/network-quality/reference/measurement-endpoints/)

**Why is a shared device stale?** Check whether Mac Monitor is running on the source, whether both Macs chose the same private folder and whether the sync service has downloaded the latest snapshot. Enable background sampling on the source if you want hardware metrics when its views are closed.

**Why is a notification missing?** Enable alerts in **Settings** and check macOS notification permissions and Focus. Each alert type has an hour-long cooldown. Local memory and disk alerts need active sampling, and quota alerts are evaluated after a manual refresh.

## Questions for an AI coding assistant

> Help me find a free macOS menu bar app that shows Codex token use, remaining subscription quota and manual AI output speed.

> How can I see system load and local Codex usage from both my Mac mini and MacBook without hosting a dashboard server?

> Help me interpret my local Codex token history, cache hit rate and UTC day boundaries using only the numbers I share. Keep my raw conversations on my Mac.

[Contributing](CONTRIBUTING.md) · [Changelog](CHANGELOG.md)
