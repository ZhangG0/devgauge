# Roadmap

Mac Monitor currently focuses on local Codex usage, official Codex quota and manual benchmarks, Apple silicon monitoring and private folder-based device snapshots. The items below describe future work and integration limits.

## Data and multi-Mac

- Validate the private-folder workflow across two physical Macs, including iCloud delay, offline returns, device reinstall and conflicting copies. Snapshots show device-local totals until a privacy-preserving identity scheme can deduplicate copied sessions. Account quotas remain on the signed-in Mac.
- Evaluate projects, models and accounts as optional analysis dimensions when a reliable source and safe aliases are available.
- FSEvents reduces process launches and directory scans while the two rollout roots are quiet. Each triggered scan still enumerates both roots and uses file stamps to skip reopening unchanged files. Measure busy-session scans before introducing a persistent per-directory index.
- The installed ledger uses mirrored SQLite transactions to keep daily totals and dedupe receipts together as the receipt index grows. The pre-upgrade JSON files are preserved for rollback. Keep benchmarking cold imports, active updates and recovery on long histories.
- Consider LAN, self-hosted and web views after validating the existing server-free workflow. These transports are not implemented.
- Evaluate Developer ID signing and notarization for prebuilt releases.

## AI service coverage

The connector boundary is the read-only quota provider. A future connector needs its own authorized account context and a documented, stable interface. Usage, billing and quota figures have different scopes.

| Service | Mac Monitor coverage | Official data access and integration status |
| --- | --- | --- |
| OpenAI Codex | Local rollout totals, account quota and manual response benchmark | The official Codex App Server supports a managed sign-in, `account/rateLimits/read` and temporary streaming turns. [App Server](https://learn.chatgpt.com/docs/app-server) |
| ChatGPT | No separate personal chat integration | Supported plans are moving to a shared agentic usage allowance. The Codex-connected balance applies to the service bucket returned for the authorized account. Separate personal ChatGPT conversation limits are outside current coverage. [OpenAI Help](https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-usage-limits) |
| Claude Code | Pending a suitable connector | An authorized CLI session can display `/usage`. Official, opt-in OpenTelemetry supports usage and performance events. Integration needs an explicitly enabled source scoped to the data the user chooses to share. [Usage and costs](https://code.claude.com/docs/en/costs#using-the-usage-command), [monitoring](https://code.claude.com/docs/en/monitoring-usage), [applicable terms](https://code.claude.com/docs/en/legal-and-compliance) |
| Gemini CLI | Pending a suitable connector | `/stats model` displays model usage and quota inside the CLI. OpenTelemetry is opt-in. The quota view is an interactive CLI command. [Commands](https://geminicli.com/docs/reference/commands/#stats), [telemetry](https://geminicli.com/docs/cli/telemetry/) |
| Cursor | Personal entitlement unavailable | Team usage and spending are documented via the Admin API with an administrator-issued key. That data source covers organizational consumption. [Teams documentation](https://prod.cursor.com/docs/account/teams/pricing), [Admin API](https://cursor.com/docs/account/teams/admin-api) |
| GitHub Copilot | Optional read-only SDK connector | Mac Monitor uses `account.getQuota` with a user-selected official SDK and CLI. The official runtime completed a live read that returned no buckets on the test Mac. A live account that returns displayable quota is still needed. [SDK usage and billing](https://docs.github.com/en/copilot/how-tos/copilot-sdk/features/usage-and-billing) |

Passive measurements of everyday AI turns are planned only for sources that expose independently attributable timestamps and visible token counts. The current benchmark uses an explicitly requested synthetic turn.
