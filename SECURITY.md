# Security and privacy

Development preview; no guarantee of absence of vulnerabilities. Before public release perform a source review, macOS runtime checks and secret scanning. Report issues privately to the repository maintainer; do not attach real Codex logs, auth files or usage data to public issues.

- No `auth.json` access, credential copying, API keys or account information collection. No analytics, listener, remote command API or upload path.
- Only known rollout JSONL files under the local sessions and archived_sessions directories are read. Symlinked entries are skipped; parsed text is not retained or printed. Local filesystem races and malicious same-user file replacement are outside the current threat model; harden file descriptor checks before untrusted multi-user deployment.
- Launch fixed executable paths with fixed arguments, not a shell. macmon is an externally installed dependency: verify its provenance. No automatic sudo or privilege elevation.
- NetworkQuality is invoked only by explicit user action and uses Apple's network test endpoints. It can consume bandwidth.
- Local numeric data is sensitive; application support is outside the source tree, owner-only permissions, atomic writes. Do not include local data in diagnostics or public repository commits.
- Codex active benchmarking remains disabled until we can verify ChatGPT-managed authentication, tool isolation, request budget and event semantics. No token extraction or undocumented endpoints.
