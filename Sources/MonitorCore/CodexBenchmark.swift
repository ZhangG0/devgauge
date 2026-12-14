#if os(macOS)
import Foundation
import CFNetwork

public struct CodexResult: Codable, Sendable {
    public let date: Date
    public let tokensPerSecond: Double
    public let firstVisibleTokenMilliseconds: Double
    public let visibleOutputTokens: Int
    public let totalModelTokens: Int?
    public let model: String?
    public let durationSeconds: Double?
}

public enum CodexBenchmarkError: Error {
    case cliUnavailable, subscriptionRequired, unsafeConfiguration, incomplete
}

public struct CodexDeviceCode: Sendable {
    public let verificationURL: URL
    public let userCode: String
}

/// The CLI owns its dedicated profile and Keychain authorization. Only local stdio is used.
public enum CodexBenchmark {
    public static let automaticInterval: TimeInterval = 60 * 60

    public static func automaticDelay(now: Date, latestSample: Date?, lastAttempt: Date?) -> TimeInterval {
        guard let latest = [latestSample, lastAttempt].compactMap({ $0 }).max() else { return 0 }
        return min(automaticInterval, max(0, latest.addingTimeInterval(automaticInterval).timeIntervalSince(now)))
    }

    public static func shouldRunAutomatically(now: Date, latestSample: Date?, lastAttempt: Date?,
                                              quota: SubscriptionQuota?) -> Bool {
        guard automaticDelay(now: now, latestSample: latestSample, lastAttempt: lastAttempt) == 0 else { return false }
        guard let quota, (0...60).contains(now.timeIntervalSince(quota.fetchedAt)) else { return false }
        let windows = quota.codexWindows(at: now)
        return !windows.isEmpty && windows.allSatisfy { $0.remaining > 10 }
    }

    private static let executables = [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "/opt/homebrew/bin/codex",
        "/usr/local/bin/codex"
    ]

    public static func isSignedIn() throws -> Bool {
        try checkAccount(cancellation: nil)
    }

    public static func checkAccountCancellable() async throws -> Bool {
        try await ProcessCancellation.perform { try checkAccount(cancellation: $0) }
    }

    private static func checkAccount(cancellation: ProcessCancellation?) throws -> Bool {
        try withServer(timeout: 12, cancellation: cancellation) {
            Self.isChatGPTAccount(try $0.call("account/read", id: 3, params: ["refreshToken": false]))
        }
    }

    public static func signIn(onCode: @escaping @MainActor @Sendable (CodexDeviceCode) -> Void) async throws {
        let cancellation = ProcessCancellation()
        let events = AsyncThrowingStream<CodexDeviceCode, Error> { continuation in
            continuation.onTermination = { _ in cancellation.cancel() }
            Task.detached(priority: .utility) {
                do {
                    try withServer(timeout: 930, cancellation: cancellation) { rpc in
                        let account = try rpc.call("account/read", id: 3, params: ["refreshToken": false])
                        if Self.isChatGPTAccount(account) { return }
                        let login = try rpc.call("account/login/start", id: 4, params: ["type": "chatgptDeviceCode"])
                        let expectedURL = "https://auth.openai.com/codex/device"
                        guard login["type"] as? String == "chatgptDeviceCode",
                              let id = login["loginId"] as? String,
                              login["verificationUrl"] as? String == expectedURL,
                              let url = URL(string: expectedURL),
                              let code = login["userCode"] as? String,
                              code.range(of: "^[A-Z0-9-]{5,20}$", options: .regularExpression) != nil else {
                            throw CodexBenchmarkError.incomplete
                        }
                        continuation.yield(CodexDeviceCode(verificationURL: url, userCode: code))
                        while let message = try rpc.next() {
                            if message["id"] != nil, message["method"] != nil { throw CodexBenchmarkError.unsafeConfiguration }
                            guard message["method"] as? String == "account/login/completed",
                                  let params = message["params"] as? Object,
                                  params["loginId"] as? String == id else { continue }
                            guard params["success"] as? Bool == true,
                                  Self.isChatGPTAccount(try rpc.call("account/read", id: 5, params: ["refreshToken": false])) else {
                                throw CodexBenchmarkError.subscriptionRequired
                            }
                            return
                        }
                        throw CodexBenchmarkError.incomplete
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        for try await code in events { await onCode(code) }
        try Task.checkCancellation()
    }

    private static func isChatGPTAccount(_ result: Object) -> Bool {
        (result["account"] as? Object)?["type"] as? String == "chatgpt"
            && result["requiresOpenaiAuth"] as? Bool == true
    }

    private static func systemProxyEnvironment(for endpoint: String) -> [String: String] {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let url = URL(string: endpoint),
              let authURL = URL(string: "https://auth.openai.com/") else { return [:] }

        func route(_ destination: URL) -> [String: Any]? {
            (CFNetworkCopyProxiesForURL(destination as CFURL, settings).takeRetainedValue()
             as? [[String: Any]])?.first
        }

        func connectProxy(_ route: [String: Any]?) -> String? {
            guard let route, let type = route[kCFProxyTypeKey as String] as? String,
                  type == kCFProxyTypeHTTPS as String || type == kCFProxyTypeHTTP as String,
                  route[kCFProxyUsernameKey as String] == nil, route[kCFProxyPasswordKey as String] == nil,
                  let host = route[kCFProxyHostNameKey as String] as? String, !host.isEmpty,
                  let port = route[kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(port) else { return nil }
            var address = URLComponents()
            address.scheme = "http"
            address.host = host
            address.port = port
            guard let url = address.url, url.host != nil, url.user == nil, url.password == nil else { return nil }
            return url.absoluteString
        }

        guard let proxy = connectProxy(route(url)), let authRoute = route(authURL) else { return [:] }
        if connectProxy(authRoute) == proxy { return ["HTTPS_PROXY": proxy] }
        if authRoute[kCFProxyTypeKey as String] as? String == kCFProxyTypeNone as String {
            return ["HTTPS_PROXY": proxy, "NO_PROXY": "auth.openai.com"]
        }
        return [:]
    }

    private static func withServer<T>(timeout: Double, cancellation: ProcessCancellation? = nil,
                                      _ operation: (RPC) throws -> T) throws -> T {
        guard let executable = executables.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw CodexBenchmarkError.cliUnavailable
        }
        let profile = try LocalStore.directory().appendingPathComponent("Codex", isDirectory: true)
        try LocalStore.ensurePrivateDirectory(profile)
        let untrusted = ["config.toml", "AGENTS.md", "AGENTS.override.md", "hooks.json"]
        guard !untrusted.contains(where: { FileManager.default.fileExists(atPath: profile.appendingPathComponent($0).path) }) else {
            throw CodexBenchmarkError.unsafeConfiguration
        }
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try LocalStore.ensurePrivateDirectory(cwd)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let safeEndpoint = "https://chatgpt.com/backend-api/"
        let pathEncoder = JSONEncoder()
        pathEncoder.outputFormatting = .withoutEscapingSlashes
        let scratchPath = String(decoding: try pathEncoder.encode(cwd.path), as: UTF8.self)
        let settings = [
            "model_provider=\"openai\"", "forced_login_method=\"chatgpt\"",
            "chatgpt_base_url=\"\(safeEndpoint)\"", "cli_auth_credentials_store=\"keyring\"",
            "analytics.enabled=false", "feedback.enabled=false", "history.persistence=\"none\"",
            "web_search=\"disabled\"", "project_doc_max_bytes=0",
            "model_reasoning_effort=\"low\"", "service_tier=\"default\"",
            "sqlite_home=\(scratchPath)", "log_dir=\(scratchPath)"
        ]
        let disabled = [
            "shell_tool", "hooks", "plugins", "apps", "remote_plugin", "goals", "view_image",
            "shell_snapshot", "skill_mcp_dependency_install", "prevent_idle_sleep", "ultrafast_mode"
        ]
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server", "--listen", "stdio://"]
            + settings.flatMap { ["-c", $0] }
            + disabled.flatMap { ["--disable", $0] }
        process.currentDirectoryURL = cwd
        var environment = ProcessRunner.environment
        environment["CODEX_HOME"] = profile.path
        environment["RUST_LOG"] = "off"
        environment.merge(systemProxyEnvironment(for: safeEndpoint)) { _, value in value }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        if let cancellation { try cancellation.start(process) }
        else { try process.run() }
        let watchdog = ProcessRunner.watchdog(process, after: timeout)
        defer {
            watchdog.cancel()
            ProcessRunner.stop(process)
            process.waitUntilExit()
        }

        let rpc = RPC(input: input.fileHandleForWriting, output: output.fileHandleForReading, cwd: cwd)
        _ = try rpc.call("initialize", id: 1, params: ["clientInfo": ["name": "mac_monitor", "version": "0.1.0"]])
        try rpc.send("initialized")
        let configResult = try rpc.call("config/read", id: 2, params: ["includeLayers": false, "cwd": cwd.path])
        guard let config = configResult["config"] as? Object,
              config["model_provider"] as? String == "openai",
              config["forced_login_method"] as? String == "chatgpt",
              config["chatgpt_base_url"] as? String == safeEndpoint,
              config["web_search"] as? String == "disabled",
              (config["analytics"] as? Object)?["enabled"] as? Bool == false,
              (config["mcp_servers"] as? [String: Object] ?? [:]).values.allSatisfy({ $0["enabled"] as? Bool == false }) else {
            throw CodexBenchmarkError.unsafeConfiguration
        }
        return try operation(rpc)
    }

    public static func run() throws -> CodexResult {
        try withServer(timeout: 65, runBenchmark)
    }

    public static func runCancellable() async throws -> CodexResult {
        try await ProcessCancellation.perform {
            try withServer(timeout: 65, cancellation: $0, runBenchmark)
        }
    }

    private static func runBenchmark(_ rpc: RPC) throws -> CodexResult {
        let account = try rpc.call("account/read", id: 3, params: ["refreshToken": false])
        guard isChatGPTAccount(account) else { throw CodexBenchmarkError.subscriptionRequired }
        let start = try rpc.call("thread/start", id: 4, params: [
            "modelProvider": "openai", "cwd": rpc.cwd.path, "ephemeral": true,
            "approvalPolicy": "never", "sandbox": "read-only",
            "baseInstructions": "Return only the requested synthetic test text. Do not use tools.",
            "developerInstructions": "Return plain text."
        ])
        guard let thread = start["thread"] as? Object, let id = thread["id"] as? String,
              thread["ephemeral"] as? Bool == true, start["modelProvider"] as? String == "openai",
              start["approvalPolicy"] as? String == "never",
              (start["sandbox"] as? Object)?["type"] as? String == "readOnly",
              (start["instructionSources"] as? [String] ?? []).isEmpty else {
            throw CodexBenchmarkError.unsafeConfiguration
        }

        let started = ProcessInfo.processInfo.systemUptime
        try rpc.send("turn/start", id: 5, params: [
            "threadId": id,
            "input": [["type": "text", "text": "Write the integers 1 through 256, in order, separated by single spaces. No other text.", "text_elements": []]]
        ])
        var first: TimeInterval?
        var last: TimeInterval?
        var visibleTokens = 0
        var totalModelTokens: Int?
        while let message = try rpc.next() {
            if message["error"] != nil || (message["id"] != nil && message["method"] != nil) {
                throw CodexBenchmarkError.incomplete
            }
            guard let params = message["params"] as? Object, params["threadId"] as? String == id else { continue }
            switch message["method"] as? String {
            case "item/agentMessage/delta":
                guard let delta = params["delta"] as? String, !delta.isEmpty else { continue }
                let now = ProcessInfo.processInfo.systemUptime
                first = first ?? now
                last = now
            case "item/started":
                if let type = (params["item"] as? Object)?["type"] as? String,
                   !["userMessage", "agentMessage", "reasoning"].contains(type) {
                    throw CodexBenchmarkError.unsafeConfiguration
                }
            case "thread/tokenUsage/updated":
                if let total = (params["tokenUsage"] as? Object)?["total"] as? Object,
                   let output = total["outputTokens"] as? Int, let reasoning = total["reasoningOutputTokens"] as? Int,
                   output >= reasoning, reasoning >= 0 {
                    visibleTokens = output - reasoning
                    if let count = total["totalTokens"] as? Int, count >= output { totalModelTokens = count }
                }
            case "turn/completed":
                guard (params["turn"] as? Object)?["status"] as? String == "completed",
                      let first, let last, last > first, visibleTokens > 0 else {
                    throw CodexBenchmarkError.incomplete
                }
                return CodexResult(date: Date(), tokensPerSecond: Double(visibleTokens) / (last - first),
                                   firstVisibleTokenMilliseconds: (first - started) * 1000,
                                   visibleOutputTokens: visibleTokens, totalModelTokens: totalModelTokens,
                                   model: start["model"] as? String,
                                   durationSeconds: ProcessInfo.processInfo.systemUptime - started)
            default: break
            }
        }
        throw CodexBenchmarkError.incomplete
    }
}

private typealias Object = [String: Any]

private final class RPC {
    let cwd: URL
    private let input: FileHandle
    private let output: FileHandle
    private var pending = Data()

    init(input: FileHandle, output: FileHandle, cwd: URL) {
        self.cwd = cwd
        self.input = input
        self.output = output
    }

    func send(_ method: String, id: Int? = nil, params: Object = [:]) throws {
        var message: Object = ["method": method, "params": params]
        if let id { message["id"] = id }
        var bytes = try JSONSerialization.data(withJSONObject: message)
        bytes.append(10)
        try input.write(contentsOf: bytes)
    }

    func call(_ method: String, id: Int, params: Object) throws -> Object {
        try send(method, id: id, params: params)
        while let message = try next() {
            if message["id"] != nil && message["method"] != nil {
                throw CodexBenchmarkError.unsafeConfiguration
            }
            if message["id"] as? Int == id, let result = message["result"] as? Object { return result }
            if message["id"] as? Int == id { break }
        }
        throw CodexBenchmarkError.incomplete
    }

    func next() throws -> Object? {
        while true {
            if let end = pending.firstIndex(of: 10) {
                let json = try JSONSerialization.jsonObject(with: pending.prefix(upTo: end)) as? Object
                pending.removeSubrange(...end)
                guard let json else { throw CodexBenchmarkError.incomplete }
                return json
            }
            guard pending.count < 1_048_576 else { throw CodexBenchmarkError.incomplete }
            // availableData returns as soon as a pipe message is available.
            let chunk = output.availableData
            guard !chunk.isEmpty else { return nil }
            pending.append(chunk)
        }
    }
}
#endif

#if os(macOS)
public struct CodexQuota: QuotaProvider {
    public init() {}
    public func readQuota() throws -> SubscriptionQuota { try CodexBenchmark.quota() }

    public func readQuotaCancellable() async throws -> SubscriptionQuota {
        try await ProcessCancellation.perform { try CodexBenchmark.quota(cancellation: $0) }
    }

    static func parse(_ response: [String: Any], accountPlan: String? = nil,
                      now: Date = Date()) throws -> SubscriptionQuota {
        let mapped = response["rateLimitsByLimitId"] as? [String: Any]
        let legacy = response["rateLimits"] as? [String: Any]
        let active = mapped.flatMap { $0.isEmpty ? nil : $0 } ?? legacy.map {
            [($0["limitId"] as? String ?? "codex"): $0]
        } ?? [:]

        func label(_ value: Any?) -> String? {
            guard let value = value as? String, !value.isEmpty, value.utf8.count <= 160,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return value
        }

        let buckets = active.keys.sorted().compactMap { id -> QuotaBucket? in
            guard label(id) != nil, let limits = active[id] as? [String: Any] else { return nil }
            let windows = ["primary", "secondary"].compactMap { key -> QuotaWindow? in
                guard let value = limits[key] as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: value),
                      var window = try? JSONDecoder().decode(QuotaWindow.self, from: data),
                      window.usedPercent.isFinite, window.usedPercent >= 0,
                      (window.windowDurationMins ?? 1) > 0 else { return nil }
                window.id = key
                return window
            }
            guard !windows.isEmpty else { return nil }
            return QuotaBucket(id: id, label: label(limits["limitName"]), plan: label(limits["planType"]), windows: windows)
        }
        guard !buckets.isEmpty else { throw CodexBenchmarkError.incomplete }
        return SubscriptionQuota(plan: label(accountPlan) ?? label(legacy?["planType"]) ?? buckets.first(where: { $0.id == "codex" })?.plan,
                                 fetchedAt: now, buckets: buckets)
    }
}

extension CodexBenchmark {
    fileprivate static func quota(cancellation: ProcessCancellation? = nil) throws -> SubscriptionQuota {
        try withServer(timeout: 18, cancellation: cancellation) { rpc in
            let account = try rpc.call("account/read", id: 3, params: ["refreshToken": false])
            guard isChatGPTAccount(account) else { throw CodexBenchmarkError.subscriptionRequired }
            let result = try rpc.call("account/rateLimits/read", id: 4, params: ["excludeResetCreditDetails": true])
            return try CodexQuota.parse(result, accountPlan: (account["account"] as? Object)?["planType"] as? String)
        }
    }
}
#endif
