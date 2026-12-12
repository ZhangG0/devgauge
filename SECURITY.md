# Security and privacy

To report a vulnerability, use the repository's private reporting option when available or contact the maintainer privately. Keep account details, source logs, credential material and identifying screenshots out of public issues. A synthetic reproduction is preferred. [Repository security page](https://github.com/ZhangG0/mac-monitor/security)

## Local collection and storage

- The Apple silicon hardware collector runs a separately installed `macmon pipe` with fixed arguments, direct process invocation and read-only hardware access. Its native data coverage depends on the host and the installed version. Mac Monitor runs under your normal user account and exposes no listening port.
- The Codex importer accepts owner-owned regular files, skips symlinked entries and directories, and bounds individual record size. It uses the fields needed for usage, event attribution and import checkpoints. Persisted data consists of aggregates and checkpoint metadata. Raw prompts, responses and tool content are excluded from the ledger.
- The app writes owner-only local JSON atomically. The usage ledger keeps daily aggregates and a revisioned recovery mirror. The mirror protects against an interrupted write or an unreadable primary file. Both files are on the same disk. Benchmark history keeps recent measurements for seven days. A user-selected export includes daily UTC aggregates only.
- The macOS user account and its local processes are part of the trust boundary. Keep the support folder private and protect it with the same backups as other local application data.

## Manual connections

- Optional Copilot quota checks run the user-selected Node.js, official SDK and CLI as trusted local dependencies only on manual request. The CLI manages existing authentication. Mac Monitor and its adapter do not open credentials or start a session. Only quota bucket names, numerical limits and reset timestamps are returned; the adapter does not persist account data or enable telemetry.
- The manual network test uses Cloudflare HTTPS endpoints and ephemeral requests with normal TLS validation. Redirects and cookies are disabled. Uploads use generated random bytes. Cloudflare receives the usual connection metadata such as the source IP.
- The Codex reader and benchmark use the official App Server over standard input and output. The separate Mac Monitor profile uses the Keychain via Codex, with authorization through the official device flow. Mac Monitor handles a temporary device code and selects account type, plan and quota fields from server responses. Codex manages the Keychain and authentication tokens. Account names and emails are not retained by Mac Monitor.
- The subprocess uses a restricted launch environment, a private working directory, a fixed OpenAI origin and standard TLS. It can use an applicable system HTTP CONNECT proxy without forwarding proxy credentials. The manual quota request opens no model turn.
- The benchmark checks for a managed ChatGPT account and verifies the effective session configuration before sending one synthetic prompt in a temporary, read-only session. Shell tools, web search, hooks, plugins and apps are disabled. Mac Monitor retains numerical timings and the reported model, and discards benchmark text. A benchmark may use subscription quota.
- There is no Mac Monitor telemetry SDK. The app uses Swift system frameworks. macmon and Codex are separate installations.

## Optional device snapshots

Sharing starts when a folder is selected. The active snapshot can contain a random installation ID, user-chosen alias and device type, sample times, hardware and network counters, the Codex collection state, and today, seven-day and thirty-day token totals. It contains no ledger, credentials, quota buckets, account identity or source path. Anyone who can read the folder can read the snapshot. Participants with write access can modify or forge it, so treat remote values as informational and use a dedicated private folder. Your sync service controls transport, access and any retained copies. Stopping sharing can optionally remove this installation's active file. The selected folder's last-known peer readings may be cached in an owner-only file on this Mac. Missing snapshots age out of the cache on refresh, and stopping or changing sharing clears it locally.
