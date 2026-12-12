# Changelog

## Unreleased

### Dashboard and device monitoring

- Added a separate Dashboard for overview, devices, AI usage, AI performance, network and settings.
- Expanded private folder snapshots with device aliases and types, hardware-sample time, disk availability and thirty-day local token totals. Added snapshot status and controls to hide devices or stop sharing and remove the local snapshot.
- Added optional background hardware sampling and adjustable refresh intervals. Device usage remains scoped to the source Mac.
- Added menu bar metric selection, open at login, notification thresholds and daily usage export.

### Codex and network

- Render Codex quota buckets and windows from the official response, with plan, reset and refresh information when available.
- Require confirmation for each synthetic model benchmark. Show recent performance samples with model, latency and output-speed information.
- Use adaptive HTTPS transfer sizes, a bounded retry, cancellation and per-phase results for manual network tests. Keep live interface traffic separate from bandwidth results.

### Data and development

- Pause local log imports, export numerical UTC totals, or confirm clearing the active ledger and its mirror in Settings.
- Preserve historical UTC usage in the ledger while recording local-day totals for eligible new imports. Use revisioned recovery copies and avoid rewriting equivalent ledgers.
- Show daily averages, period comparisons, recorded turn metrics and a yearly heatmap in AI Usage.
- Add macOS CI for Swift tests and the signed Release app build. Live service and hardware acceptance remains a separate local check.
