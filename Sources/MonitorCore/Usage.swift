import Foundation
import CoreFoundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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
            guard let x = obj[key] as? NSNumber, CFGetTypeID(x) != CFBooleanGetTypeID(), x.doubleValue >= 0, x.doubleValue <= 1e12, x.doubleValue.rounded() == x.doubleValue else { return nil }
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

public struct Cursor: Equatable, Codable, Sendable {
    var offset: UInt64 = 0
    var cumulative: Usage?
    var forked = false
    var fingerprint: Data?
    var sessionHash: Data?
    var modified: Date?
    var conflict: Bool?
    var turnOpen = false
    var terminalError: Bool?
}

/// Numeric daily totals and import checkpoints only. UTC day boundaries are stable across travel.
public struct Ledger: Equatable, Codable, Sendable {
    public var version = 1
    public private(set) var days: [String: Usage] = [:]
    public var conflicts: Int { cursors.values.filter { $0.conflict == true }.count }
    private var cursors: [String: Cursor] = [:]
    public private(set) var skippedRecords = 0
    public init() {}
    public static func day(_ date: Date) -> String {
        String(date.formatted(.iso8601.year().month().day().dateSeparator(.dash)).prefix(10))
    }

    private static let typeMarker = Data("\"type\":\"".utf8)
    private static let payloadMarker = Data("\"payload\":{\"type\":\"".utf8)
    private static let eventType = Data("\"type\":\"event_msg\"".utf8)
    private static let commonIgnored = ["response_item", "turn_context", "compacted"].map {
        Data("\"type\":\"\($0)\"".utf8)
    }
    private static let trackedEvents: Set<String> = [
        "token_count", "task_started", "task_complete", "task_failed", "turn_aborted", "error"
    ]
    private static let trackedMarkers = trackedEvents.map { Data("\"type\":\"\($0)\"".utf8) }

    public func summary(from start: String? = nil, through end: String? = nil) -> Usage {
        days.reduce(into: Usage()) { result, item in
            if let start, item.key < start { return }
            if let end, item.key > end { return }
            result.add(item.value)
        }
    }
    // Called with a complete newline-delimited record. Never store message contents.
    mutating func apply(_ line: Data, cursor: inout Cursor) {
        // Codex emits compact JSON with the root type before the payload. Drop known non-metric records
        // before materializing their potentially large message fields.
        let prefix = line.prefix(320)
        if let firstType = prefix.range(of: Self.typeMarker)?.lowerBound {
            let typeAndPayload = prefix.suffix(from: firstType)
            if Self.commonIgnored.contains(where: { typeAndPayload.starts(with: $0) }) { return }
            if typeAndPayload.starts(with: Self.eventType),
               let payload = prefix.suffix(from: firstType + Self.eventType.count).range(of: Self.payloadMarker),
               let quote = prefix.suffix(from: payload.upperBound).firstIndex(of: 34),
               !Self.trackedMarkers.contains(where: { prefix[(payload.upperBound - Self.typeMarker.count)...quote].elementsEqual($0) }) { return }
        }
        guard let root = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let type = root["type"] as? String, let payload = root["payload"] as? [String: Any] else { skippedRecords += 1; return }
        if type == "session_meta" {
            if payload["forked_from_id"] is String || payload["forkedFromId"] is String { cursor.forked = true }
            return
        }
        guard !cursor.forked, type == "event_msg", let event = payload["type"] as? String else { return }
        guard Self.trackedEvents.contains(event) else { return }
        guard let raw = root["timestamp"] as? String, raw.count >= 10 else { skippedRecords += 1; return }
        guard let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw)) else { skippedRecords += 1; return }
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
        case "task_started":
            cursor.turnOpen = true
            cursor.terminalError = nil
            return
        case "error":
            if cursor.turnOpen, payload["will_retry"] as? Bool == false { cursor.terminalError = true }
            return
        case "task_complete":
            guard cursor.turnOpen else { return }; cursor.turnOpen = false
            if let status = payload["status"] as? String {
                if status == "completed" { u.completed = 1 } else if status == "failed" { u.failed = 1 } else if status == "interrupted" { u.interrupted = 1 } else { u.unknown = 1 }
            } else if cursor.terminalError == true || (payload["error"] != nil && !(payload["error"] is NSNull)) {
                u.failed = 1
            } else if payload["error"] is NSNull || (payload["last_agent_message"] as? String)?.isEmpty == false {
                u.completed = 1
            } else {
                u.unknown = 1
            }
            cursor.terminalError = nil
        case "task_failed": guard cursor.turnOpen else { return }; cursor.turnOpen = false; u.failed = 1
        case "turn_aborted":
            guard cursor.turnOpen else { return }
            cursor.turnOpen = false
            if cursor.terminalError == true || (payload["error"] != nil && !(payload["error"] is NSNull)) {
                u.failed = 1
            } else {
                u.interrupted = 1
            }
            cursor.terminalError = nil
        default: return
        }
        days[key, default: Usage()].add(u)
    }
    // Compare both ends of the committed prefix, never the incomplete trailing line.
    private func fingerprint(_ handle: FileHandle, offset: UInt64) throws -> Data {
        let count = min(512, Int(clamping: offset))
        var sample = Data()
        for position in [0, offset - UInt64(count)] {
            try handle.seek(toOffset: position)
            guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
                throw CocoaError(.fileReadUnknown)
            }
            sample.append(bytes)
        }
        return Data(SHA256.hash(data: sample))
    }

    private func sessionHash(_ handle: FileHandle) throws -> Data? {
        try handle.seek(toOffset: 0)
        guard let bytes = try handle.read(upToCount: 65_536), let end = bytes.firstIndex(of: 10),
              let meta = try? JSONSerialization.jsonObject(with: bytes.prefix(upTo: end)) as? [String: Any],
              meta["type"] as? String == "session_meta",
              let payload = meta["payload"] as? [String: Any],
              let id = payload["id"] as? String, !id.isEmpty else { return nil }
        return Data(SHA256.hash(data: Data(id.utf8)))
    }

    public mutating func ingest(_ url: URL) throws {
        try ingest(url, metadata: nil)
    }

    mutating func ingest(_ url: URL, metadata: URLResourceValues?) throws {
        let filename = url.lastPathComponent
        guard filename.hasPrefix("rollout-"), url.pathExtension == "jsonl" else { return }
        var key = Data(SHA256.hash(data: Data(filename.utf8)).prefix(16)).base64EncodedString()
        var cursor = cursors[key] ?? cursors[filename] ?? Cursor()
        if let metadata, let modified = metadata.contentModificationDate,
           modified == cursor.modified, metadata.fileSize == Int(exactly: cursor.offset),
           cursor.fingerprint != nil, cursor.conflict != true { return }

        let file = try LocalStore.openPrivateRegularFile(url)
        defer { try? file.handle.close() }
        // Keep separate checkpoints if two distinct sessions share a filename.
        if let previous = cursor.sessionHash, let current = try sessionHash(file.handle), previous != current {
            key += "." + current.base64EncodedString()
            cursor = cursors[key] ?? Cursor()
        }
        if cursor.offset > 0 {
            let shorter = file.size < cursor.offset
            let changed = try !shorter && cursor.fingerprint != nil &&
                fingerprint(file.handle, offset: cursor.offset) != cursor.fingerprint
            if shorter || changed {
                cursor.conflict = true
                cursors[key] = cursor
                return
            }
        }
        cursor.conflict = nil
        cursor.modified = metadata?.contentModificationDate
        if cursor.sessionHash == nil, file.size > 0 { cursor.sessionHash = try sessionHash(file.handle) }
        let initialOffset = cursor.offset
        if file.size > cursor.offset {
            try file.handle.seek(toOffset: cursor.offset)
            var pending = Data()
            var dropping = false
            var position = cursor.offset
            var buffer = Data(count: 65_536)
            while position < file.size {
                let requested = min(buffer.count, Int(clamping: file.size - position))
                let count = buffer.withUnsafeMutableBytes {
                    read(file.handle.fileDescriptor, $0.baseAddress, requested)
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if count == 0 { break }
                let chunk = buffer.prefix(count)
                func consumeChunk() {
                    var start = chunk.startIndex
                    while start < chunk.endIndex {
                        let newline = chunk[start...].firstIndex(of: 10)
                        let end = newline ?? chunk.endIndex
                        if !dropping {
                            if pending.count + (end - start) > 1_048_576 {
                                pending.removeAll(keepingCapacity: false)
                                dropping = true
                            } else {
                                pending.append(contentsOf: chunk[start..<end])
                            }
                        }
                        position += UInt64(end - start)
                        guard let newline else { break }
                        if dropping {
                            skippedRecords += 1
                        } else if !pending.isEmpty {
                            apply(pending, cursor: &cursor)
                        }
                        pending.removeAll(keepingCapacity: true)
                        dropping = false
                        position += 1
                        cursor.offset = position
                        start = newline + 1
                    }
                }
                #if canImport(Darwin)
                autoreleasepool { consumeChunk() }
                #else
                consumeChunk()
                #endif
            }
        }
        if cursor.offset > 0, cursor.offset != initialOffset || cursor.fingerprint == nil {
            cursor.fingerprint = try fingerprint(file.handle, offset: cursor.offset)
        }
        if key != filename { cursors.removeValue(forKey: filename) }
        cursors[key] = cursor
    }
}

public enum LocalStore {
    public static func directory() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = home.appendingPathComponent("Library/Application Support/MacMonitor", isDirectory: true)
        try ensurePrivateDirectory(path)
        return path
    }
    static func ensurePrivateDirectory(_ path: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path.path) {
            try fm.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let rv = try path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rv.isDirectory == true, rv.isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }
    static func openPrivateRegularFile(_ url: URL) throws -> (handle: FileHandle, size: UInt64) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == getuid(), metadata.st_size >= 0 else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), UInt64(metadata.st_size))
    }

    public static func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        do {
            let file = try openPrivateRegularFile(url)
            defer { try? file.handle.close() }
            return try JSONDecoder().decode(type, from: file.handle.readToEnd() ?? Data())
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
    }
    public static func save<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func refreshUsage() throws -> UsageSummary {
        let folder = try directory()
        let lock = open(folder.appendingPathComponent("usage.lock").path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(lock) }
        var metadata = stat()
        guard fstat(lock, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == getuid(), flock(lock, LOCK_EX) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let location = folder.appendingPathComponent("usage.json")
        return try updateLedger(at: location) { ledger in
            let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
            let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileReadNoPermission)
            }
            try importUsage(root: root, ledger: &ledger)
        }
    }

    static func updateLedger(at location: URL, update: (inout Ledger) throws -> Void) throws -> UsageSummary {
        let backup = location.deletingLastPathComponent().appendingPathComponent("usage-backup.json")
        var original: Ledger?
        var restored = false
        do {
            original = try load(Ledger.self, from: location)
        } catch is DecodingError {
            guard let copy = try load(Ledger.self, from: backup) else { throw CocoaError(.fileReadCorruptFile) }
            original = copy
            restored = true
        }
        if original == nil, let copy = try load(Ledger.self, from: backup) {
            original = copy
            restored = true
        }
        var ledger = original ?? Ledger()
        guard ledger.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
        try update(&ledger)
        if restored || ledger != original {
            try save(ledger, to: location)
        }
        let summary = UsageSummary(ledger, restored: restored)
        if ledger != original || !FileManager.default.fileExists(atPath: backup.path) {
            try save(ledger, to: backup)
        }
        return summary
    }

    public static func importUsage(root: URL, ledger: inout Ledger) throws {
        for sub in ["sessions", "archived_sessions"] {
            let base = root.appendingPathComponent(sub, isDirectory: true)
            guard FileManager.default.fileExists(atPath: base.path) else { continue }
            guard try base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files {
                let metadata = try url.resourceValues(forKeys: keys)
                if metadata.isSymbolicLink == true { files.skipDescendants(); continue }
                if url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("rollout-") {
                    do {
                        try ledger.ingest(url, metadata: metadata)
                    } catch let error as POSIXError where error.code == .ENOENT {
                        // Codex can move an active rollout to the archive while enumeration is in progress.
                        continue
                    }
                }
            }
        }
    }
}

/// Small display/export snapshot. Import checkpoints stay in the on-disk ledger.
public struct UsageSummary: Codable, Sendable {
    public let today: Usage
    public let week: Usage
    public let all: Usage
    public let skippedRecords: Int
    public let source: UsageSource
    public let chatGPTSource: UsageSource?
    public let workSource: UsageSource?

    public let daily: [Int64]
    public let conflicts: Int
    public let restored: Bool

    public init(_ ledger: Ledger, now: Date = Date(), restored: Bool = false) {
        self.restored = restored
        conflicts = ledger.conflicts
        daily = (0..<30).reversed().map { ago in
            ledger.days[Ledger.day(now.addingTimeInterval(-Double(ago) * 86_400))]?.total ?? 0
        }
        today = ledger.summary(from: Ledger.day(now), through: Ledger.day(now))
        week = ledger.summary(from: Ledger.day(now.addingTimeInterval(-6 * 86_400)), through: Ledger.day(now))
        all = ledger.summary()
        skippedRecords = ledger.skippedRecords
        source = .codexLocalRollout
        chatGPTSource = nil
        workSource = nil
    }
}

public enum UsageSource: String, Codable, Sendable {
    case codexLocalRollout
}
