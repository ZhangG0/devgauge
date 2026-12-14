# Changelog

## Unreleased

### Dashboard and device monitoring

- Mark previous Codex totals when the current usage refresh fails.
- Keep the daily usage save panel attached to the Dashboard window.
- Stop device sharing even when receipt settings cannot be read, and keep receipt publishing off until cleanup succeeds.
- Start alert cooldown only after macOS accepts the notification request.
- Reduce Overview layout work during live updates while keeping narrow-window layouts.
- Added a separate Dashboard for overview, devices, AI usage, AI performance, network and settings.
- Dismiss the menu bar popover on outside clicks, switching apps and Escape.
- Prioritize AI in the popover with compact token totals, recent output speed and on-open quota checks.
- Show synchronized Macs on Overview and add local reading freshness, recent speed test results and a 30-day usage trend.
- Make remaining quota easier to scan and localize query and reset times.
- Make the Dashboard overview responsive, use a single UTC reporting day, and clarify that quota checks read remaining quota.
- Add a Finder app icon and group the menu bar popover into hardware, traffic and daily Codex usage.
- Restore an open Dashboard after sleep and resume foreground hardware collection when the display returns.
- Reuse the menu bar popover while reopening on the same display, and stop foreground collectors when it closes.
- Expanded private folder snapshots with device aliases and types, hardware-sample time, disk availability and thirty-day local token totals. Added snapshot status, conflict-copy selection, and confirmation before removing a device snapshot.
- Preserve the selected folder’s last-known device readings through temporary sync failures and show the Codex collection state on each device.
- Added optional background hardware sampling and adjustable refresh intervals. Device rows show use on the source Mac.
- Added a separately approved token subtotal that deduplicates verifiable Codex requests from Macs sharing a private folder.
- Added menu bar metric selection, open at login, notification thresholds and daily usage export.

### Codex and network

- Import rollout files selected by filesystem events during active sessions, with periodic full reconciliation.

- Add an opt-in Copilot quota connector for a locally installed official SDK and CLI.
- Render Codex quota buckets and windows from the official response, with plan, reset and refresh information when available.
- Require confirmation for each synthetic model benchmark. Show recent performance trends and P50/P95 for first visible Token, output rate and end-to-end time.
- Use adaptive HTTPS transfer sizes, payload timing, paired larger probes, a bounded retry, cancellation and per-phase quality for manual network tests. Keep live interface traffic separate from bandwidth results.

### Data and development

- Pause local log imports, export numerical UTC totals, or confirm clearing the active ledger and its mirror in Settings.
- Skip quiet rollout scans with FSEvents while retaining periodic reconciliation. Bound child process lifetime and reduce copying unrelated records while scanning.
- Preserve historical UTC usage when migrating to mirrored SQLite databases. Count direct Codex request records on eligible new threads and expose reconciliation warnings. Keep the original JSON pair for rollback.
- Show daily averages, period comparisons, recorded turn metrics and a yearly heatmap in AI Usage.
- Add macOS CI for Swift tests and the signed Release app build. Live service and hardware acceptance remains a separate local check.
