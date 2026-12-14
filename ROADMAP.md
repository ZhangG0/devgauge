# Roadmap

Mac Monitor currently focuses on local Codex usage, official Codex quota and response benchmarks, Apple silicon monitoring and private folder-based device snapshots. The items below describe future work and integration limits.

## Data and multi-Mac

- Validate the private-folder workflow across two physical Macs, including iCloud delay, offline returns, device reinstall and conflicting copies. Snapshots show device-local totals. Verify the optional group subtotal for authenticated, deduplicated Codex receipts on the same physical-device run. Account quotas remain on the signed-in Mac.
- Evaluate projects, models and accounts as optional analysis dimensions when a reliable source and safe aliases are available.
- FSEvents suppresses quiet scans and selects changed rollout files while sessions are active. Measure busy-session import and periodic reconciliation on larger real histories.
- The installed ledger uses mirrored SQLite transactions to keep daily totals and dedupe receipts together as the receipt index grows. The pre-upgrade JSON files are preserved for rollback. Keep benchmarking cold imports, active updates and recovery on long histories.
- Consider LAN, self-hosted and web views after validating the existing server-free workflow. These transports are not implemented.
- Evaluate Developer ID signing and notarization for prebuilt releases.

## AI service coverage

The connector boundary is the read-only quota provider. A future connector needs its own authorized account context and a documented, stable interface. Usage, billing and quota figures have different scopes.

| Service | Mac Monitor coverage | Official data access and integration status |
| --- | --- | --- |
| OpenAI Codex | Local rollout totals, account quota and response benchmark | The official Codex App Server supports a managed sign-in, `account/rateLimits/read` and temporary streaming turns. [App Server](https://learn.chatgpt.com/docs/app-server) |
| ChatGPT | No separate personal chat integration | Supported plans are moving to a shared agentic usage allowance. The Codex-connected balance applies to the service bucket returned for the authorized account. Separate personal ChatGPT conversation limits are outside current coverage. [OpenAI Help](https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-usage-limits) |
| Claude Code | Pending a suitable connector | An authorized CLI session can display `/usage`. Official, opt-in OpenTelemetry supports usage and performance events. Integration needs an explicitly enabled source scoped to the data the user chooses to share. [Usage and costs](https://code.claude.com/docs/en/costs#using-the-usage-command), [monitoring](https://code.claude.com/docs/en/monitoring-usage), [applicable terms](https://code.claude.com/docs/en/legal-and-compliance) |
| Gemini CLI | Pending a suitable connector | `/stats model` displays model usage and quota inside the CLI. OpenTelemetry is opt-in. The quota view is an interactive CLI command. [Commands](https://geminicli.com/docs/reference/commands/#stats), [telemetry](https://geminicli.com/docs/cli/telemetry/) |
| Cursor | Personal entitlement unavailable | Team usage and spending are documented via the Admin API with an administrator-issued key. That data source covers organizational consumption. [Teams documentation](https://prod.cursor.com/docs/account/teams/pricing), [Admin API](https://cursor.com/docs/account/teams/admin-api) |
| GitHub Copilot | Optional read-only SDK connector | Mac Monitor uses `account.getQuota` with a user-selected official SDK and CLI. The official runtime completed a live read that returned no buckets on the test Mac. A live account that returns displayable quota is still needed. [SDK usage and billing](https://docs.github.com/en/copilot/how-tos/copilot-sdk/features/usage-and-billing) |

### Measuring ordinary turns

The official Codex App Server streams visible text deltas and usage updates while a turn runs. A consenting integration could measure ordinary turns if its client observes the request and the first and last visible deltas, and can attribute the output count to the same turn. Mac Monitor's separate client uses this stream for synthetic benchmarks triggered on demand or when an eligible view opens. [Codex App Server event documentation](https://learn.chatgpt.com/docs/app-server)

The local rollout importer reads usage records and terminal events. Its supported records lack the client-observed first and last visible delta timings. A passive integration remains deferred until an opt-in source provides those timings and an attributable visible output count for the same turn. The local ledger continues to provide usage totals for ordinary turns.
