import Foundation

public struct Usage: Codable, Equatable, Sendable {
    public var input: Int64 = 0, cached: Int64 = 0, output: Int64 = 0, reasoning: Int64 = 0
    public var completed: Int64 = 0, failed: Int64 = 0, interrupted: Int64 = 0, unknown: Int64 = 0
    public init() {}
    public var total: Int64 { input + output }
    public var completionRate: Double? { completed + failed == 0 ? nil : Double(completed) / Double(completed + failed) }
    public mutating func add(_ other: Usage) {
        input += other.input; cached += other.cached; output += other.output; reasoning += other.reasoning
        completed += other.completed; failed += other.failed; interrupted += other.interrupted; unknown += other.unknown
    }
    static func tokens(_ obj: [String: Any]) -> Usage? {
        func number(_ key: String) -> Int64? {
            guard let x = obj[key] as? NSNumber, x.doubleValue >= 0, x.doubleValue <= 1e12, x.doubleValue.rounded() == x.doubleValue else { return nil }
            return x.int64Value
        }
        guard let i = number("input_tokens"), let o = number("output_tokens") else { return nil }
        let c = number("cached_input_tokens") ?? 0, r = number("reasoning_output_tokens") ?? 0
        guard c <= i, r <= o else { return nil }
        var u = Usage(); u.input = i; u.cached = c; u.output = o; u.reasoning = r; return u
    }
    func delta(from prev: Usage) -> Usage? {
        guard input >= prev.input, output >= prev.output, cached >= prev.cached, reasoning >= prev.reasoning else { return nil }
        var u = Usage(); u.input = input-prev.input; u.output = output-prev.output; u.cached = cached-prev.cached; u.reasoning = reasoning-prev.reasoning
        guard u.cached <= u.input, u.reasoning <= u.output else { return nil }; return u
    }
}

public struct Cursor: Codable, Sendable {
    var offset: UInt64 = 0
    var cumulative: Usage?
    var forked = false
    var turnOpen = false
}

/// Numeric daily totals and import checkpoints only. UTC day boundaries are stable across travel.
public struct Ledger: Codable, Sendable {
    public var version = 1
    public private(set) var days: [String: Usage] = [:]
    private var cursors: [String: Cursor] = [:]
    public private(set) var skippedRecords = 0
    public init() {}
    public static func day(_ date: Date) -> String { String(ISO8601DateFormatter().string(from: date).prefix(10)) }
    public func summary(from day: String? = nil) -> Usage {
        days.reduce(into: Usage()) { result, item in if day == nil || item.key >= day! { result.add(item.value) } }
    }
    // Called with a complete newline-delimited record. Never store message contents.
    mutating func apply(_ line: Data, cursor: inout Cursor) {
        guard let root = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let type = root["type"] as? String, let payload = root["payload"] as? [String: Any] else { skippedRecords += 1; return }
        if type == "session_meta" {
            if payload["forked_from_id"] is String || payload["forkedFromId"] is String { cursor.forked = true }
            return
        }
        guard !cursor.forked, type == "event_msg", let event = payload["type"] as? String else { return }
        guard ["token_count", "task_started", "task_complete", "task_failed", "turn_aborted"].contains(event) else { return }
        guard let raw = root["timestamp"] as? String, raw.count >= 10 else { skippedRecords += 1; return }
        let parser = ISO8601DateFormatter(); parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: raw) ?? ISO8601DateFormatter().date(from: raw) else { skippedRecords += 1; return }
        let key = Self.day(date); var u = Usage()
        switch event {
        case "token_count":
            guard let info = payload["info"] as? [String: Any] else { return }
            guard let rawTotal = info["total_token_usage"] as? [String: Any], let current = Usage.tokens(rawTotal) else { skippedRecords += 1; return }
            let previous = cursor.cumulative ?? Usage()
            cursor.cumulative = current
            guard let increment = current.delta(from: previous), let lastRaw = info["last_token_usage"] as? [String: Any], let last = Usage.tokens(lastRaw) else { skippedRecords += 1; return }
            if increment.total == 0 { return }
            // Refuse ambiguous cumulative jumps, inherited usage, and resets rather than inventing consumption.
            guard increment == last else { skippedRecords += 1; return }
            u = increment
        case "task_started": cursor.turnOpen = true; return
        case "task_complete":
            guard cursor.turnOpen else { return }; cursor.turnOpen = false
            if let status = payload["status"] as? String {
                if status == "completed" { u.completed = 1 } else if status == "failed" { u.failed = 1 } else if status == "interrupted" { u.interrupted = 1 } else { u.unknown = 1 }
            } else { u.unknown = 1 } // A legacy task_complete alone does not prove success.
        case "task_failed": guard cursor.turnOpen else { return }; cursor.turnOpen = false; u.failed = 1
        case "turn_aborted": guard cursor.turnOpen else { return }; cursor.turnOpen = false; u.interrupted = 1
        default: return
        }
        days[key, default: Usage()].add(u)
    }
    /// Read only complete lines. Fixed-size chunks; very large lines are discarded without retaining their contents.
    public mutating func ingest(_ url: URL) throws {
        let rv = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard rv.isRegularFile == true, rv.isSymbolicLink != true, url.lastPathComponent.hasPrefix("rollout-"), url.pathExtension == "jsonl" else { return }
        let key = url.lastPathComponent // remains stable when Codex archives the same rollout
        var cursor = cursors[key] ?? Cursor()
        guard UInt64(rv.fileSize ?? 0) >= cursor.offset else { skippedRecords += 1; return }
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        try h.seek(toOffset: cursor.offset)
        var buffer = Data(), dropping = false, position = cursor.offset
        while let chunk = try h.read(upToCount: 65536), !chunk.isEmpty {
            for byte in chunk {
                position += 1
                if byte == 10 {
                    if dropping { skippedRecords += 1 } else if !buffer.isEmpty { apply(buffer, cursor: &cursor) }
                    buffer.removeAll(keepingCapacity: true); dropping = false; cursor.offset = position
                } else if !dropping {
                    if buffer.count >= 1_048_576 { buffer.removeAll(keepingCapacity: false); dropping = true } else { buffer.append(byte) }
                }
            }
        }
        cursors[key] = cursor
    }
}

public enum LocalStore {
    public static func directory() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = home.appendingPathComponent("Library/Application Support/MacMonitor", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let rv = try path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rv.isDirectory == true, rv.isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path
    }
    public static func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]).isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
    public static func save<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func importUsage(root: URL, ledger: inout Ledger) throws {
        for sub in ["sessions", "archived_sessions"] {
            let base = root.appendingPathComponent(sub, isDirectory: true)
            guard FileManager.default.fileExists(atPath: base.path) else { continue }
            guard try base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files {
                if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { files.skipDescendants(); continue }
                if url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("rollout-") { try ledger.ingest(url) }
            }
        }
    }
}
