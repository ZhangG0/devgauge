# Security and privacy

To report a vulnerability, use the repository's private reporting option when available or contact the maintainer privately. Keep account details, source logs, credential material and identifying screenshots out of public issues. A synthetic reproduction is preferred. [Repository security page](https://github.com/ZhangG0/mac-monitor/security)

## Local collection and storage

- The Apple silicon hardware collector runs a separately installed `macmon pipe` with fixed arguments, direct process invocation and read-only hardware access. Its native data coverage depends on the host and the installed version. Mac Monitor runs under your normal user account and exposes no listening port.
- The Codex importer accepts owner-owned regular files, skips symlinked entries and directories, and bounds individual record size. It uses the fields needed for usage, event attribution and import checkpoints. Persisted data includes aggregates, import checkpoints and hashed request identifiers with numerical counts. Raw prompts, responses and tool content are excluded from the ledger.
- The usage ledger keeps daily aggregates and a revisioned recovery mirror on the same disk. Other local files use owner-only atomic JSON writes. Benchmark history keeps recent measurements for seven days. A user-selected export includes daily UTC aggregates only.
- The macOS user account and its local processes are part of the trust boundary. Keep the support folder private and protect it with the same backups as other local application data.

### SQLite ledger and rollback

The active ledger uses two owner-only SQLite files. Each replica commits daily totals, import cursors, hashed receipt identifiers and credited numeric usage in one transaction. The original JSON pair remains available for pre-upgrade rollback. Keep both SQLite replicas and the establishment marker together when backing up the current ledger. To return to an older app, preserve the SQLite set separately and restore the pre-upgrade app with its matching JSON pair. Usage recorded after that upgrade remains in the SQLite set.

A refresh recovers from the newest complete SQLite replica. The establishment marker prevents rebuilding current data from older JSON when both database files are lost. An explicit clear from Mac Monitor clears the active ledger and the original JSON pair.

## Manual connections

- Optional Copilot quota checks run the user-selected Node.js, official SDK and CLI as trusted local dependencies only on manual request. The CLI manages existing authentication. Mac Monitor and its adapter do not open credentials or start a session. Only quota bucket names, numerical limits and reset timestamps are returned; the adapter does not persist account data or enable telemetry.
- The manual network test uses Cloudflare HTTPS endpoints and ephemeral requests with normal TLS validation. Redirects and cookies are disabled. Uploads use generated random bytes. Cloudflare receives the usual connection metadata such as the source IP.
- The Codex reader and benchmark use the official App Server over standard input and output. The separate Mac Monitor profile uses the Keychain via Codex, with authorization through the official device flow. Mac Monitor handles a temporary device code and selects account type, plan and quota fields from server responses. Codex manages the Keychain and authentication tokens. Account names and emails are not retained by Mac Monitor.
- The subprocess uses a restricted launch environment, a private working directory, a fixed OpenAI origin and standard TLS. It can use an applicable system HTTP CONNECT proxy without forwarding proxy credentials. The manual quota request opens no model turn.
- The benchmark checks for a managed ChatGPT account and verifies the effective session configuration before sending one synthetic prompt in a temporary, read-only session. Shell tools, web search, hooks, plugins and apps are disabled. Mac Monitor retains numerical timings and the reported model, and discards benchmark text. A benchmark may use subscription quota. When you open the panel or AI Performance, automatic testing can start at most once every 24 hours if the signed-in account has fresh quota above 10%. You can turn it off in Settings.
- There is no Mac Monitor telemetry SDK. The app uses Swift system frameworks. macmon and Codex are separate installations.

## Optional device snapshots

Sharing starts when a folder is selected. The active snapshot can contain a random installation ID, user-chosen alias and device type, sample times, hardware and network counters, the Codex collection state, and today, seven-day and thirty-day token totals. It contains no ledger, credentials, quota buckets, account identity or source path. Anyone who can read the folder can read the snapshot. Participants with write access can modify or forge it, so treat remote values as informational and use a dedicated private folder. Your sync service controls transport, access and any retained copies. Stopping sharing can optionally remove this installation's active file. The selected folder's last-known peer readings may be cached in an owner-only file on this Mac. Missing snapshots age out of the cache on refresh, and stopping or changing sharing clears it locally.

## Optional shared usage receipts

Device snapshot sharing and receipt sharing have separate controls. Receipt sharing starts only after approving a new group or confirming an existing folder fingerprint. The app remembers consent locally for that folder and checks the full namespace ID on each sync.

The folder contains a group key and per-installation UTC day files. Receipt fields include a group-keyed request identifier, UTC date, four numerical token counts and an authentication tag. Shards add a random installation ID, revision and coverage state. No raw request ID, local source digest, account, quota, model name, file path or conversation content is shared. Everyone with folder access can read the counts and group key. A participant with write access and the key can forge records. Use a private folder among trusted participants.

The app checks recorded versions and flags inconsistent or unavailable data. The verified subtotal only includes attributable receipts. Legacy aggregates and capped exports can leave incomplete coverage. The app publishes up to 2,048 receipts per installation per UTC day within a 30-day UTC window, and enforces a 16 MiB folder limit for receipt files. It removes its own expired files while syncing and attempts to remove its own published receipt files when you disable sharing. Your sync provider can retain older copies. Retry removal from the same folder if it is unavailable.
