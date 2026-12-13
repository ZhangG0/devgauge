#if os(macOS)
import Foundation

public enum CopilotQuotaError: Error, Equatable {
    case prerequisitesMissing, unsupportedSDK, queryFailed, timedOut, noQuotaAvailable, invalidResponse
}

/// An explicit, local integration with the official Copilot SDK's account.getQuota method.
public struct CopilotQuota: QuotaProvider {
    public struct Configuration: Codable, Equatable, Sendable {
        public let nodePath: String
        public let sdkPath: String
        public let cliPath: String

        public init(nodePath: String, sdkPath: String, cliPath: String) {
            self.nodePath = nodePath
            self.sdkPath = sdkPath
            self.cliPath = cliPath
        }
    }

    // Leave time for the SDK to retire its CLI after the 22-second request deadline.
    private static let watchdogTimeout: TimeInterval = 30
    private let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    public func readQuota() throws -> SubscriptionQuota {
        let (scratch, arguments) = try prepare()
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            let data = try ProcessRunner.run(configuration.nodePath, arguments, timeout: Self.watchdogTimeout)
            return try Self.parse(data)
        } catch {
            throw Self.queryError(error)
        }
    }

    public func readQuotaCancellable() async throws -> SubscriptionQuota {
        try Task.checkCancellation()
        let (scratch, arguments) = try prepare()
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            let data = try await ProcessRunner.runCancellable(configuration.nodePath, arguments, timeout: Self.watchdogTimeout)
            return try Self.parse(data)
        } catch {
            throw Self.queryError(error)
        }
    }

    private func prepare() throws -> (URL, [String]) {
        let manager = FileManager.default
        let paths = [configuration.nodePath, configuration.sdkPath, configuration.cliPath]
        guard paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }),
              manager.isExecutableFile(atPath: configuration.nodePath),
              manager.isExecutableFile(atPath: configuration.cliPath),
              manager.isReadableFile(atPath: URL(fileURLWithPath: configuration.sdkPath, isDirectory: true)
                  .appendingPathComponent("package.json").path) else {
            throw CopilotQuotaError.prerequisitesMissing
        }
        let scratch = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try LocalStore.ensurePrivateDirectory(scratch)
        return (scratch, ["--eval", Self.query, "--", configuration.sdkPath, configuration.cliPath, scratch.path])
    }

    private static func queryError(_ error: Error) -> Error {
        if error is CopilotQuotaError || error is CancellationError { return error }
        if error as? CollectorError == .timedOut { return CopilotQuotaError.timedOut }
        return CopilotQuotaError.queryFailed
    }

    private struct Reply: Decodable {
        enum Status: String, Decodable { case ok, unsupported, failed, timedOut, invalidResponse }
        struct Snapshot: Decodable {
            let entitlementRequests: Int?
            let remainingPercentage: Double?
            let resetDate: String?
        }
        let status: Status
        let snapshots: [String: Snapshot]?
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> SubscriptionQuota {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw CopilotQuotaError.invalidResponse
        }
        switch reply.status {
        case .unsupported: throw CopilotQuotaError.unsupportedSDK
        case .failed: throw CopilotQuotaError.queryFailed
        case .timedOut: throw CopilotQuotaError.timedOut
        case .invalidResponse: throw CopilotQuotaError.invalidResponse
        case .ok: break
        }
        guard let snapshots = reply.snapshots, snapshots.count <= 128 else {
            throw CopilotQuotaError.invalidResponse
        }
        guard !snapshots.isEmpty else { throw CopilotQuotaError.noQuotaAvailable }
        let decoder = JSONDecoder()
        let timestamp = ISO8601DateFormatter()
        let fractionalTimestamp = ISO8601DateFormatter()
        fractionalTimestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let buckets = snapshots.keys.sorted().compactMap { id -> QuotaBucket? in
            guard id.utf8.count <= 64, id.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil,
                  let snapshot = snapshots[id], let entitlement = snapshot.entitlementRequests else { return nil }
            if entitlement == -1 {
                return QuotaBucket(id: id, label: nil, plan: nil, windows: [])
            }
            guard entitlement >= 0, let remaining = snapshot.remainingPercentage,
                  (0...100).contains(remaining) else { return nil }
            var values: [String: Any] = ["usedPercent": 100 - remaining]
            if let value = snapshot.resetDate, value.utf8.count <= 64,
               let reset = timestamp.date(from: value) ?? fractionalTimestamp.date(from: value),
               (1...253_402_300_799).contains(reset.timeIntervalSince1970) {
                values["resetsAt"] = Int64(reset.timeIntervalSince1970)
            }
            guard let json = try? JSONSerialization.data(withJSONObject: values),
                  var window = try? decoder.decode(QuotaWindow.self, from: json) else { return nil }
            window.id = id
            return QuotaBucket(id: id, label: nil, plan: nil, windows: [window])
        }
        guard !buckets.isEmpty else { throw CopilotQuotaError.invalidResponse }
        return SubscriptionQuota(plan: nil, fetchedAt: now, buckets: buckets)
    }

    // The SDK owns all authentication and its own CLI transport. No account/session content leaves this process.
    private static let query = #"""
        const fs = require("node:fs");
        const path = require("node:path");
        const { createRequire } = require("node:module");
        const [directory, cli, scratch] = process.argv.slice(1);
        const emit = (message) => process.stdout.write(JSON.stringify(message) + "\n");

        async function readQuota() {
            let client;
            let timer;
            let expired = false;
            let interrupt;
            const interrupted = new Promise((_, reject) => {
                interrupt = () => reject();
            });
            process.once("SIGTERM", interrupt);
            try {
                process.chdir(scratch);
                const cwd = process.cwd();
                process.env.COPILOT_AUTO_UPDATE = "false";
                process.env.COPILOT_TELEMETRY_DISABLED = "true";
                process.env.COPILOT_GITHUB_TELEMETRY_DISABLED = "true";
                process.env.COPILOT_OTEL_ENABLED = "false";
                process.env.COPILOT_CACHE_HOME = cwd;
                process.env.GH_PROMPT_DISABLED = "1";
                process.env.PATH = path.dirname(process.execPath) + ":" + process.env.PATH + ":/opt/homebrew/bin:/usr/local/bin";
                const root = fs.realpathSync(directory);
                const manifestPath = path.join(root, "package.json");
                const manifestInfo = fs.lstatSync(manifestPath);
                if (!manifestInfo.isFile() || manifestInfo.size > 131072) return { status: "unsupported" };
                const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
                const { name, repository } = manifest;
                const origin = typeof repository === "string" ? repository : repository?.url;
                const officialOrigin = /^(?:git\+)?https:\/\/github\.com\/(?:github|microsoft)\/(?:copilot-sdk|copilot-agent-runtime)(?:\.git)?\/?$/;
                if ((name !== "@github/copilot-sdk" && name !== "@microsoft/copilot-sdk")
                    || !officialOrigin.test(origin ?? "")) {
                    return { status: "unsupported" };
                }
                const load = createRequire(manifestPath);
                const entry = fs.realpathSync(load.resolve(name));
                if (!entry.startsWith(path.join(root, "dist") + path.sep)) return { status: "unsupported" };
                const { CopilotClient, RuntimeConnection } = load(entry);
                if (typeof CopilotClient !== "function") return { status: "unsupported" };
                const args = ["--disable-client-telemetry", "--disable-builtin-mcps",
                              "--no-custom-instructions", "--log-dir=" + cwd];
                if (typeof RuntimeConnection?.forSpawnedStdio === "function") {
                    client = new CopilotClient({
                        mode: "coding-agent",
                        runtime: RuntimeConnection.forSpawnedStdio({ path: cli, args, workingDirectory: cwd }),
                        github: { useLoggedInUser: true, telemetryEnabled: false },
                        observability: { logLevel: "none" }
                    });
                } else if (typeof RuntimeConnection?.forStdio === "function") {
                    client = new CopilotClient({
                        connection: RuntimeConnection.forStdio({ path: cli, args }),
                        workingDirectory: cwd,
                        useLoggedInUser: true,
                        logLevel: "none"
                    });
                } else {
                    return { status: "unsupported" };
                }

                const deadline = new Promise((_, reject) => {
                    timer = setTimeout(() => { expired = true; reject(); }, 22000);
                });
                return await Promise.race([deadline, interrupted, (async () => {
                    await client.start();
                    if (typeof client.rpc?.account?.getQuota !== "function") return { status: "unsupported" };
                    const result = await client.rpc.account.getQuota({});
                    const source = result?.quotaSnapshots;
                    if (!source || typeof source !== "object" || Array.isArray(source)) {
                        return { status: "invalidResponse" };
                    }
                    const entries = Object.entries(source);
                    if (entries.length > 128) return { status: "invalidResponse" };
                    const snapshots = Object.create(null);
                    for (const [key, value] of entries) {
                        if (!/^[a-zA-Z0-9_-]{1,64}$/.test(key) || !value || typeof value !== "object") continue;
                        snapshots[key] = {
                            entitlementRequests: Number.isSafeInteger(value.entitlementRequests) ? value.entitlementRequests : null,
                            remainingPercentage: Number.isFinite(value.remainingPercentage) ? value.remainingPercentage : null,
                            resetDate: typeof value.resetDate === "string" && value.resetDate.length <= 64 ? value.resetDate : null
                        };
                    }
                    if (entries.length && !Object.keys(snapshots).length) return { status: "invalidResponse" };
                    return { status: "ok", snapshots };
                })()]);
            } catch {
                return { status: expired ? "timedOut" : "failed" };
            } finally {
                clearTimeout(timer);
                if (client) {
                    try { await client.forceStop(); } catch {}
                }
                process.removeListener("SIGTERM", interrupt);
            }
        }

        readQuota().then(emit, () => emit({ status: "failed" }));
        """#
}
#endif
