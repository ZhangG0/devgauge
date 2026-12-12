import Foundation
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
    func delta(from prev: Usage) -> Usage? {
        guard prev.input >= 0, prev.output >= 0, prev.cached >= 0, prev.reasoning >= 0,
              input >= prev.input, output >= prev.output, cached >= prev.cached, reasoning >= prev.reasoning else { return nil }
        var u = Usage(); u.input = input-prev.input; u.output = output-prev.output; u.cached = cached-prev.cached; u.reasoning = reasoning-prev.reasoning
        guard u.cached <= u.input, u.reasoning <= u.output else { return nil }; return u
    }
}

private struct ReportedTokens: Decodable {
    let usage: Usage

    private enum CodingKeys: String, CodingKey {
        case input = "input_tokens"
        case cached = "cached_input_tokens"
        case output = "output_tokens"
        case reasoning = "reasoning_output_tokens"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        var usage = Usage()
        usage.input = try values.decode(Int64.self, forKey: .input)
        usage.output = try values.decode(Int64.self, forKey: .output)
        usage.cached = try values.decodeIfPresent(Int64.self, forKey: .cached) ?? 0
        usage.reasoning = try values.decodeIfPresent(Int64.self, forKey: .reasoning) ?? 0
        guard (0...1_000_000_000_000).contains(usage.input),
              (0...1_000_000_000_000).contains(usage.output),
              (0...usage.input).contains(usage.cached),
              (0...usage.output).contains(usage.reasoning) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid token counters"))
        }
        self.usage = usage
    }
}

private struct RolloutRecord: Decodable {
    enum EventKind: String {
        case tokenCount = "token_count"
        case taskStarted = "task_started"
        case taskComplete = "task_complete"
        case taskFailed = "task_failed"
        case turnAborted = "turn_aborted"
        case error
    }

    struct Counters: Decodable {
        let total: ReportedTokens
        let last: ReportedTokens

        private enum CodingKeys: String, CodingKey {
            case total = "total_token_usage"
            case last = "last_token_usage"
        }
    }

    private enum RecordKeys: String, CodingKey { case type, timestamp, payload }
    private enum PayloadKeys: String, CodingKey {
        case type, id, info, status, error, timestamp
        case forkedFrom = "forked_from_id"
        case legacyForkedFrom = "forkedFromId"
        case turnID = "turn_id"
        case willRetry = "will_retry"
        case lastAgentMessage = "last_agent_message"
    }

    var kind: EventKind?
    var timestamp: String?
    var sessionID: String?
    var sessionCreatedAt: String?
    var turnID: String?
    var counters: Counters?
    var isFork = false
    var isMetadata = false
    var willRetry: Bool?
    var status: String?
    var hasError = false
    var hasExplicitSuccess = false

    init(from decoder: Decoder) throws {
        let record = try decoder.container(keyedBy: RecordKeys.self)
        let type = try record.decode(String.self, forKey: .type)
        guard type == "session_meta" || type == "event_msg" else { return }
        let payload = try record.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        if type == "session_meta" {
            isMetadata = true
            sessionID = try payload.decodeIfPresent(String.self, forKey: .id)
            sessionCreatedAt = try payload.decodeIfPresent(String.self, forKey: .timestamp)
            isFork = try Self.hasValue(.forkedFrom, in: payload) || Self.hasValue(.legacyForkedFrom, in: payload)
            return
        }
        guard let kind = EventKind(rawValue: try payload.decode(String.self, forKey: .type)) else { return }
        self.kind = kind
        timestamp = try record.decode(String.self, forKey: .timestamp)
        switch kind {
        case .tokenCount:
            counters = try payload.decodeIfPresent(Counters.self, forKey: .info)
        case .taskStarted, .taskComplete, .taskFailed, .turnAborted, .error:
            turnID = try payload.decodeIfPresent(String.self, forKey: .turnID)
            if kind == .error { willRetry = try payload.decodeIfPresent(Bool.self, forKey: .willRetry) }
            if kind == .taskComplete || kind == .turnAborted {
                status = try payload.decodeIfPresent(String.self, forKey: .status)
                hasError = try Self.hasValue(.error, in: payload)
                // Older Codex builds have no terminal status. Check the field marker without decoding the reply.
                hasExplicitSuccess = try (payload.contains(.error) && payload.decodeNil(forKey: .error))
                    || Self.hasValue(.lastAgentMessage, in: payload)
            }
        }
    }

    private static func hasValue(_ key: PayloadKeys, in payload: KeyedDecodingContainer<PayloadKeys>) throws -> Bool {
        try payload.contains(key) && !payload.decodeNil(forKey: key)
    }
}

struct RolloutFileStamp: Codable, Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: UInt64
    let modifiedSeconds: Int64
    let modifiedNanos: Int64
    let changedSeconds: Int64
    let changedNanos: Int64

    init(_ metadata: stat) {
        device = Int64(metadata.st_dev)
        inode = UInt64(metadata.st_ino)
        size = UInt64(metadata.st_size)
        #if canImport(Darwin)
        let modified = metadata.st_mtimespec
        let changed = metadata.st_ctimespec
        #else
        let modified = metadata.st_mtim
        let changed = metadata.st_ctim
        #endif
        modifiedSeconds = Int64(modified.tv_sec)
        modifiedNanos = Int64(modified.tv_nsec)
        changedSeconds = Int64(changed.tv_sec)
        changedNanos = Int64(changed.tv_nsec)
    }
}

public struct Cursor: Equatable, Codable, Sendable {
    var offset: UInt64 = 0
    var cumulative: Usage?
    var forked = false
    var fingerprint: Data?
    var sessionHash: Data?
    var rolloutHash: Data?
    var modified: Date?
    var fileStamps: [RolloutFileStamp]?
    var conflict: Bool?
    var turnOpen = false
    var terminalError: Bool?
    var turnHash: Data?
    var lastClosedTurn: Data?
    var lastTokenDate: Date?

    mutating func remember(_ stamp: RolloutFileStamp) {
        var known = fileStamps ?? []
        known.removeAll { $0.device == stamp.device && $0.inode == stamp.inode }
        known.append(stamp)
        fileStamps = Array(known.suffix(4))
    }
}

/// Numeric daily totals and import checkpoints only. UTC day boundaries are stable across travel.
public struct Ledger: Equatable, Codable, Sendable {
    public var version = 1
    public private(set) var days: [String: Usage] = [:]
    public var conflicts: Int { cursors.values.filter { $0.conflict == true }.count }
    private var cursors: [String: Cursor] = [:]
    private var rolloutKeys: [String: String]?
    private var aliases: [String: String]?
    fileprivate var localTimeZoneID: String?
    fileprivate var localDays: [String: Usage]?
    fileprivate var revision: UInt64?
    fileprivate var lastImportedAt: Date?
    var forkCount: Int { cursors.values.filter { $0.forked }.count }
    var openTurns: Int { cursors.values.filter { $0.turnOpen && !$0.forked }.count }
    public private(set) var skippedRecords = 0
    public init() {}
    public static func day(_ date: Date, in timeZone: TimeZone = .gmt) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateSeparator(.dash))
    }

    private static func filenameKey(_ filename: String) -> String {
        Data(Self.anonymousID(filename).prefix(16)).base64EncodedString()
    }

    fileprivate mutating func normalizeLegacyKeys() {
        for key in cursors.keys.filter({ $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }) {
            guard let legacy = cursors.removeValue(forKey: key) else { continue }
            let anonymous = Self.filenameKey(key)
            if cursors[anonymous].map({ $0.offset < legacy.offset }) ?? true { cursors[anonymous] = legacy }
        }
    }

    private mutating func indexExistingRollouts() {
        guard rolloutKeys == nil else { return }
        var index: [String: String] = [:]
        for (key, cursor) in cursors.sorted(by: { $0.key < $1.key }) {
            guard let hash = cursor.rolloutHash?.base64EncodedString() else { continue }
            if let existing = index[hash], let previous = cursors[existing], previous.offset >= cursor.offset { continue }
            index[hash] = key
        }
        rolloutKeys = index
    }

    private static let timestampPrefix: StaticString = #"{"timestamp":""#
    private static let rootTypePrefix: StaticString = #"","type":""#
    private static let eventType: StaticString = #"event_msg","payload":{"type":""#
    private static let ignoredTypes: [StaticString] = [#"response_item""#, #"turn_context""#, #"compacted""#]
    private static let trackedEvents: [StaticString] = [
        #"token_count""#, #"task_started""#, #"task_complete""#, #"task_failed""#, #"turn_aborted""#, #"error""#
    ]
    private static let headerLimit = 320
    private static let lineLimit = 1_048_576

    private static func firstByte(_ value: Int32, in bytes: UnsafeRawBufferPointer, from start: Int, to limit: Int) -> Int? {
        guard start < limit, let base = bytes.baseAddress,
              let result = memchr(base.advanced(by: start), value, limit - start) else { return nil }
        return base.distance(to: UnsafeRawPointer(result))
    }

    private static func knownUnrelated(_ bytes: UnsafeRawBufferPointer) -> Bool {
        // Match only Codex's canonical compact header. Other shapes use the typed
        // projection, which skips conversation fields without decoding them.
        let limit = min(bytes.count, headerLimit)
        guard let base = bytes.baseAddress else { return false }
        func matches(_ prefix: StaticString, at offset: Int) -> Bool {
            offset + prefix.utf8CodeUnitCount <= limit
                && memcmp(base.advanced(by: offset), prefix.utf8Start, prefix.utf8CodeUnitCount) == 0
        }
        guard matches(timestampPrefix, at: 0),
              let quote = firstByte(34, in: bytes, from: timestampPrefix.utf8CodeUnitCount, to: limit),
              firstByte(92, in: bytes, from: timestampPrefix.utf8CodeUnitCount, to: quote) == nil,
              matches(rootTypePrefix, at: quote) else { return false }
        let root = quote + rootTypePrefix.utf8CodeUnitCount
        if ignoredTypes.contains(where: { matches($0, at: root) }) { return true }
        guard matches(eventType, at: root) else { return false }
        let event = root + eventType.utf8CodeUnitCount
        guard let end = firstByte(34, in: bytes, from: event, to: limit),
              firstByte(92, in: bytes, from: event, to: end) == nil else { return false }
        return !trackedEvents.contains(where: { matches($0, at: event) })
    }

    private enum LineState {
        case buffering, unrelated, oversized
    }

    private static func anonymousID(_ id: String) -> Data {
        Data(SHA256.hash(data: Data(id.utf8)))
    }

    public func summary(from start: String? = nil, through end: String? = nil) -> Usage {
        days.reduce(into: Usage()) { result, item in
            if let start, item.key < start { return }
            if let end, item.key > end { return }
            result.add(item.value)
        }
    }
    // Called only with a complete newline-delimited record.
    mutating func apply(_ line: Data, cursor: inout Cursor) {
        guard !cursor.forked, !line.withUnsafeBytes(Self.knownUnrelated) else { return }
        applyRelevant(line, cursor: &cursor)
    }

    private mutating func applyRelevant(_ line: Data, cursor: inout Cursor) {
        guard let record = try? JSONDecoder().decode(RolloutRecord.self, from: line) else {
            skippedRecords += 1
            return
        }
        if record.isMetadata {
            cursor.forked = record.isFork
            return
        }
        guard let kind = record.kind, let raw = record.timestamp else { return }
        guard let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw)) else {
            skippedRecords += 1
            return
        }
        let key = Self.day(date)
        let turn = record.turnID.map(Self.anonymousID)
        var usage = Usage()
        switch kind {
        case .tokenCount:
            guard let counters = record.counters else { return }
            let current = counters.total.usage
            let previous = cursor.cumulative ?? Usage()
            if current == previous { return }
            // A replayed older event or a reset cannot move the high-water mark backwards.
            // Wait for a subsequent verifiable delta and surface the unaccounted interval.
            guard cursor.lastTokenDate.map({ date >= $0 }) ?? true,
                  let increment = current.delta(from: previous) else {
                skippedRecords += 1
                return
            }
            cursor.cumulative = current
            cursor.lastTokenDate = date
            guard increment == counters.last.usage else {
                skippedRecords += 1
                return
            }
            usage = increment
        case .taskStarted:
            if let turn, turn == cursor.lastClosedTurn || (cursor.turnOpen && turn == cursor.turnHash) { return }
            if cursor.turnOpen { usage.unknown = 1 }
            cursor.turnOpen = true
            cursor.turnHash = turn
            cursor.terminalError = nil
        case .error:
            if cursor.turnOpen, Self.matches(turn, cursor: cursor), record.willRetry == false {
                cursor.terminalError = true
            }
            return
        case .taskComplete, .taskFailed, .turnAborted:
            guard cursor.turnOpen, Self.matches(turn, cursor: cursor) else { return }
            cursor.turnOpen = false
            cursor.lastClosedTurn = turn ?? cursor.turnHash
            cursor.turnHash = nil
            if kind == .taskFailed || record.status == "failed" || cursor.terminalError == true || record.hasError {
                usage.failed = 1
            } else if kind == .turnAborted || record.status == "interrupted" {
                usage.interrupted = 1
            } else if record.status == "completed" || (record.status == nil && record.hasExplicitSuccess) {
                usage.completed = 1
            } else {
                usage.unknown = 1
            }
            cursor.terminalError = nil
        }
        guard usage != Usage() else { return }
        days[key, default: Usage()].add(usage)
        if let zone = localTimeZoneID.flatMap(TimeZone.init(identifier:)) {
            localDays?[Self.day(date, in: zone), default: Usage()].add(usage)
        }
    }

    private static func matches(_ turn: Data?, cursor: Cursor) -> Bool {
        if let turn, turn == cursor.lastClosedTurn { return false }
        guard let turn, let active = cursor.turnHash else { return true }
        return turn == active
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

    private func rolloutIdentity(_ handle: FileHandle) throws -> (session: Data, rollout: Data)? {
        try handle.seek(toOffset: 0)
        var bytes = Data()
        while bytes.count < 1_048_576 {
            guard let chunk = try handle.read(upToCount: min(8_192, 1_048_576 - bytes.count)), !chunk.isEmpty else { return nil }
            if let end = chunk.firstIndex(of: 10) {
                bytes.append(chunk.prefix(upTo: end))
                guard let meta = try? JSONDecoder().decode(RolloutRecord.self, from: bytes),
                      meta.isMetadata, let id = meta.sessionID, !id.isEmpty else { return nil }
                let session = Self.anonymousID(id)
                // Codex thread revert preserves the thread ID and creates a new rollout generation.
                // The creation timestamp in canonical metadata survives moves and renamed copies.
                let rollout = meta.sessionCreatedAt.map { Self.anonymousID(id + "\u{0}" + $0) } ?? session
                return (session, rollout)
            }
            bytes.append(chunk)
        }
        return nil
    }

    public mutating func ingest(_ url: URL) throws {
        let filename = url.lastPathComponent
        guard filename.hasPrefix("rollout-"), url.pathExtension == "jsonl" else { return }
        let filenameKey = Self.filenameKey(filename)
        let preferredKey = aliases?[filenameKey] ?? filenameKey
        if let known = cursors[preferredKey]?.fileStamps,
           known.contains(try LocalStore.stamp(at: url)) { return }

        let file = try LocalStore.openPrivateRegularFile(url)
        defer { try? file.handle.close() }
        let identity = try rolloutIdentity(file.handle)
        var key = preferredKey
        var cursor = cursors[key] ?? cursors[filename] ?? Cursor()

        if let identity {
            indexExistingRollouts()
            let hash = identity.rollout.base64EncodedString()
            if let existing = rolloutKeys?[hash] {
                key = existing
                cursor = cursors[key] ?? Cursor()
            } else if cursor.rolloutHash.map({ $0 != identity.rollout }) ??
                        cursor.sessionHash.map({ $0 != identity.session }) ?? false {
                // A genuinely new rollout can replace a file while keeping its filename.
                key = filenameKey + "." + hash
                cursor = cursors[key] ?? Cursor()
            }
            cursor.sessionHash = identity.session
            cursor.rolloutHash = identity.rollout
            rolloutKeys?[hash] = key
            if key != filenameKey {
                if aliases == nil { aliases = [:] }
                aliases?[filenameKey] = key
            } else {
                aliases?.removeValue(forKey: filenameKey)
            }
        } else if cursor.sessionHash != nil {
            // A truncated metadata line is not enough evidence to substitute a new rollout.
            cursor.conflict = true
            cursor.remember(file.stamp)
            cursors[key] = cursor
            return
        }

        if cursor.offset > 0 {
            let shorter = file.size < cursor.offset
            let changed = try !shorter && cursor.fingerprint != nil &&
                fingerprint(file.handle, offset: cursor.offset) != cursor.fingerprint
            if shorter || changed {
                cursor.conflict = true
                cursor.remember(file.stamp)
                cursors[key] = cursor
                return
            }
        }
        cursor.conflict = nil
        cursor.modified = nil
        cursor.remember(file.stamp)
        var additions = Ledger()
        additions.localTimeZoneID = localTimeZoneID ?? TimeZone.current.identifier
        additions.localDays = [:]
        let initialOffset = cursor.offset
        if file.size > cursor.offset {
            try file.handle.seek(toOffset: cursor.offset)
            var pending = Data()
            var state = LineState.buffering
            var position = cursor.offset
            var buffer = [UInt8](repeating: 0, count: 65_536)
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
                func consumeChunk() {
                    buffer.withUnsafeBytes { chunk in
                        var start = 0
                        while start < count {
                            let newline = Self.firstByte(10, in: chunk, from: start, to: count)
                            let end = newline ?? count
                            let length = end - start
                            if state == .buffering, !cursor.forked {
                                // Inspect in-place, including rows that continue across chunks.
                                // Search enough of a split header to avoid retaining the body when possible.
                                let bytes = UnsafeRawBufferPointer(rebasing: chunk[start..<end])
                                if pending.isEmpty, Self.knownUnrelated(bytes) {
                                    state = .unrelated
                                } else {
                                    let needsHeader = !pending.isEmpty && pending.count < Self.headerLimit
                                    let fits = pending.count + length <= Self.lineLimit
                                    if fits {
                                        pending.append(contentsOf: bytes)
                                    } else if needsHeader {
                                        pending.append(contentsOf: bytes.prefix(Self.headerLimit - pending.count))
                                    }
                                    if needsHeader, !pending.isEmpty, pending.withUnsafeBytes(Self.knownUnrelated) {
                                        state = .unrelated
                                    } else if !fits {
                                        state = .oversized
                                    }
                                }
                            }
                            position += UInt64(length)
                            guard let newline else { break }
                            if state == .oversized {
                                additions.skippedRecords += 1
                            } else if state == .buffering, !pending.isEmpty {
                                additions.applyRelevant(pending, cursor: &cursor)
                            }
                            pending.removeAll(keepingCapacity: true)
                            state = .buffering
                            position += 1
                            cursor.offset = position
                            start = newline + 1
                        }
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
        let afterRead = try LocalStore.stamp(for: file.handle.fileDescriptor)
        guard afterRead == file.stamp || (afterRead.size > file.stamp.size
            && afterRead.device == file.stamp.device && afterRead.inode == file.stamp.inode) else {
            throw POSIXError(.EAGAIN)
        }
        if key != filename { cursors.removeValue(forKey: filename) }
        cursors[key] = cursor
        for (day, usage) in additions.days { days[day, default: Usage()].add(usage) }
        if let localized = additions.localDays, !localized.isEmpty {
            if localDays == nil { localDays = [:] }
            localTimeZoneID = additions.localTimeZoneID
            for (day, usage) in localized { localDays?[day, default: Usage()].add(usage) }
        }
        skippedRecords += additions.skippedRecords
    }
}

public enum LocalStore {
    private static let currentLedgerVersion = 2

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
    static func stamp(at url: URL) throws -> RolloutFileStamp {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try validatedStamp(metadata)
    }

    static func stamp(for descriptor: Int32) throws -> RolloutFileStamp {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try validatedStamp(metadata)
    }

    private static func validatedStamp(_ metadata: stat) throws -> RolloutFileStamp {
        guard (metadata.st_mode & S_IFMT) == S_IFREG, metadata.st_uid == getuid(), metadata.st_size >= 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return RolloutFileStamp(metadata)
    }

    static func openPrivateRegularFile(_ url: URL) throws -> (handle: FileHandle, size: UInt64, stamp: RolloutFileStamp) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            let stamp = try stamp(for: fd)
            return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), stamp.size, stamp)
        } catch {
            close(fd)
            throw error
        }
    }

    public static func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard let data = try readData(from: url) else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func readData(from url: URL) throws -> Data? {
        do {
            let file = try openPrivateRegularFile(url)
            defer { try? file.handle.close() }
            return try file.handle.readToEnd() ?? Data()
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
    }

    public static func save<T: Encodable>(_ value: T, to url: URL) throws {
        try writePrivate(encode(value), to: url)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? file.close()
            unlink(temporary.path)
        }
        try file.write(contentsOf: data)
        guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try file.close()
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func withUsageLock<T>(in folder: URL, _ operation: () throws -> T) throws -> T {
        let path = folder.appendingPathComponent("usage.lock")
        let lock = open(path.path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        _ = try stamp(for: lock)
        while flock(lock, LOCK_EX) == -1 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try operation()
    }

    public static func refreshUsage() throws -> UsageSummary {
        let folder = try directory()
        return try withUsageLock(in: folder) {
            let location = folder.appendingPathComponent("usage.json")
            var unreadableRollouts = 0
            var summary = try updateLedger(at: location) { ledger in
                let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
                let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw CocoaError(.fileReadNoPermission)
                }
                unreadableRollouts = try importUsage(root: root, ledger: &ledger)
            }
            summary.unreadableRollouts = unreadableRollouts
            return summary
        }
    }

    /// Clears Mac Monitor's primary and recovery copies. The original Codex rollouts are untouched.
    public static func clearUsage() throws {
        try clearUsage(in: directory())
    }

    static func clearUsage(in folder: URL) throws {
        try withUsageLock(in: folder) {
            let location = folder.appendingPathComponent("usage.json")
            let backupURL = folder.appendingPathComponent("usage-backup.json")
            let (primary, backup) = try readCopies(primary: location, backup: backupURL)
            let previous = max(primary.value?.revision ?? 0, backup.value?.revision ?? 0)
            guard previous < UInt64.max else { throw CocoaError(.fileWriteUnknown) }
            var empty = Ledger()
            empty.version = currentLedgerVersion
            empty.revision = previous + 1
            let bytes = try encode(empty)
            try writePrivate(bytes, to: backupURL)
            try writePrivate(bytes, to: location)
        }
    }

    private enum LedgerCopy {
        case missing, damaged, available(Ledger)

        var value: Ledger? {
            if case let .available(ledger) = self { return ledger }
            return nil
        }
    }

    private struct LedgerVersion: Decodable { let version: Int }

    private static func readCopies(primary: URL, backup: URL) throws -> (LedgerCopy, LedgerCopy) {
        let primaryData = try readData(from: primary)
        let backupData = try readData(from: backup)
        let ledger = try readCopy(primaryData)
        // Both files receive the same bytes on a successful commit. A mutation or
        // interrupted commit still gets an independent decode and revision check.
        if primaryData == backupData { return (ledger, ledger) }
        return (ledger, try readCopy(backupData))
    }

    private static func readCopy(_ data: Data?) throws -> LedgerCopy {
        guard let data else { return .missing }
        let decoder = JSONDecoder()
        do {
            let ledger = try decoder.decode(Ledger.self, from: data)
            // An older binary must not roll a future ledger back to a format it knows.
            guard (1...currentLedgerVersion).contains(ledger.version) else { throw CocoaError(.fileReadUnsupportedScheme) }
            guard (0...1_000_000_000_000).contains(ledger.skippedRecords), ledger.days.values.allSatisfy(validTotals),
                  ledger.localDays?.values.allSatisfy(validTotals) ?? true else { return .damaged }
            return .available(ledger)
        } catch is DecodingError {
            // Future formats may remove fields required by the current decoder.
            if let header = try? decoder.decode(LedgerVersion.self, from: data),
               !(1...currentLedgerVersion).contains(header.version) {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            return .damaged
        }
    }

    private static func validTotals(_ value: Usage) -> Bool {
        let maximum: Int64 = 1_000_000_000_000_000
        return [value.input, value.output, value.completed, value.failed, value.interrupted, value.unknown]
            .allSatisfy { (0...maximum).contains($0) }
            && (0...value.input).contains(value.cached) && (0...value.output).contains(value.reasoning)
    }

    private static func latestLedger(primary: LedgerCopy, backup: LedgerCopy) throws -> Ledger? {
        if let old = primary.value {
            if let saved = backup.value, (saved.revision ?? 0) > (old.revision ?? 0) { return saved }
            return old
        }
        if let saved = backup.value { return saved }
        if case .missing = primary, case .missing = backup { return nil }
        throw CocoaError(.fileReadCorruptFile)
    }

    static func updateLedger(at location: URL, update: (inout Ledger) throws -> Void) throws -> UsageSummary {
        let backupURL = location.deletingLastPathComponent().appendingPathComponent("usage-backup.json")
        let (primary, backup) = try readCopies(primary: location, backup: backupURL)
        let original = try latestLedger(primary: primary, backup: backup)
        let restored = original != nil && original != primary.value
        var ledger = original ?? Ledger()
        ledger.normalizeLegacyKeys()
        ledger.version = currentLedgerVersion
        try update(&ledger)
        if ledger != original {
            let previous = ledger.revision ?? 0
            guard previous < UInt64.max else { throw CocoaError(.fileWriteUnknown) }
            ledger.revision = previous + 1
            ledger.lastImportedAt = Date()
        }
        if primary.value != ledger || backup.value != ledger {
            let data = try encode(ledger)
            // Stage the newest complete state first. Recovery compares revisions if the second
            // atomic rename was interrupted, so archived/deleted source logs are not needed.
            if backup.value != ledger { try writePrivate(data, to: backupURL) }
            if primary.value != ledger { try writePrivate(data, to: location) }
        }
        return UsageSummary(ledger, restored: restored)
    }

    public static func loadUsageAnalysis() throws -> UsageAnalysis? {
        let folder = try directory()
        let (primary, backup) = try readCopies(primary: folder.appendingPathComponent("usage.json"),
                                               backup: folder.appendingPathComponent("usage-backup.json"))
        return try latestLedger(primary: primary, backup: backup).map(UsageAnalysis.init)
    }

    @discardableResult
    public static func importUsage(root: URL, ledger: inout Ledger) throws -> Int {
        var unreadable = 0
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        for sub in ["sessions", "archived_sessions"] {
            let base = root.appendingPathComponent(sub, isDirectory: true)
            guard manager.fileExists(atPath: base.path) else { continue }
            guard try base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            guard let files = manager.enumerator(
                at: base, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in unreadable += 1; return true }
            ) else { unreadable += 1; continue }
            for case let url as URL in files {
                do {
                    let metadata = try url.resourceValues(forKeys: keys)
                    if metadata.isSymbolicLink == true { files.skipDescendants(); continue }
                    if metadata.isRegularFile == true,
                       url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("rollout-") {
                        try ledger.ingest(url)
                    }
                } catch let error as POSIXError where error.code == .ENOENT {
                    // An active rollout can move into archived_sessions during enumeration.
                    continue
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    continue
                } catch {
                    unreadable += 1
                }
            }
        }
        return unreadable
    }

}

/// Local analytics. This contains daily aggregates but no import checkpoints or identifiers.
public struct UsageAnalysis: Sendable {
    public let days: [String: Usage]
    public let localDays: [String: Usage]
    public let localTimeZoneID: String?
    public let lastImportedAt: Date?
    public let hasLegacyUTCTotals: Bool

    init(_ ledger: Ledger) {
        days = ledger.days
        localDays = ledger.localDays ?? [:]
        localTimeZoneID = ledger.localTimeZoneID
        lastImportedAt = ledger.lastImportedAt
        let localized = localDays.values.reduce(into: Usage()) { $0.add($1) }
        hasLegacyUTCTotals = localized != ledger.summary()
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
    public let refreshedAt: Date?
    public let unattributedForks: Int?
    public let openTurns: Int?
    public fileprivate(set) var unreadableRollouts: Int?

    public init(_ ledger: Ledger, now: Date = Date(), restored: Bool = false) {
        self.restored = restored
        refreshedAt = now
        unattributedForks = ledger.forkCount
        openTurns = ledger.openTurns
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
