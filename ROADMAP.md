# Release gates

- [ ] Run build and UI on an actual Apple Silicon Mac; verify MenuBarExtra lifecycle, missing metrics, sleep/wake, no work when closed, child process teardown and memory/CPU targets.
- [ ] Check real local Codex rollout schema with anonymized/synthetic fixtures; improve duplicate/fork handling and terminal status coverage. Validate usage totals against known counts. Never upload raw logs.
- [ ] Implement active Codex test using documented App Server stdio. Verify `account/read` ChatGPT-managed auth, fail closed for API-key or unsupported providers, no credential handling by the monitor. Use isolated temporary cwd, read-only sandbox, no approvals, no tools, ephemeral turn, bounded request/timeout; review config/hooks/plugins/MCP risk before enabling. Time from turn start to first visible delta, then visible output throughput only when token count is valid; otherwise label unavailable/estimated. Persist only numerical results for seven days. Store benchmark token usage long term without double counting.
- [ ] Add fixture tests for auth rejection, missing events, failed/interrupted turns, timeouts, benchmark cancellation and privacy; verify no request sent automatically.
- [ ] Measure idle and open-panel CPU/memory and disk use on Mac; targets idle CPU near 0%, memory <30 MB as an aspirational target, small local files. No unsupported guarantee.
- [ ] Public repo: secret scan staged source, inspect commit metadata, no personal data, then enable security advisories and dependency update review.
