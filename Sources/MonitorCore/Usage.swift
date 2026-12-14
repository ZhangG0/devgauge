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

private struct NativeTokenReceipt: Decodable {
    let owner: String
    let response: String
    let counters: ReportedTokens

    private enum CodingKeys: String, CodingKey {
        case owner = "thread_id"
        case response = "response_id"
        case counters = "usage"
    }

    var keyIsValid: Bool {
        UUID(uuidString: owner) != nil && (1...512).contains(response.utf8.count)
            && response.utf8.allSatisfy { $0 >= 33 && $0 <= 126 }
    }
}

public struct NativeUsageIssues: Codable, Equatable, Sendable {
    public fileprivate(set) var ambiguousTransitions = 0
    public fileprivate(set) var responseConflicts = 0
    public fileprivate(set) var unpairedLegacySamples = 0
    public fileprivate(set) var capacityLimited = 0
    public fileprivate(set) var malformedReceipts = 0

    fileprivate mutating func add(_ incoming: Self) {
        let maximum = 1_000_000_000_000
        ambiguousTransitions = min(maximum, ambiguousTransitions + incoming.ambiguousTransitions)
        responseConflicts = min(maximum, responseConflicts + incoming.responseConflicts)
        unpairedLegacySamples = min(maximum, unpairedLegacySamples + incoming.unpairedLegacySamples)
        capacityLimited = min(maximum, capacityLimited + incoming.capacityLimited)
        malformedReceipts = min(maximum, malformedReceipts + incoming.malformedReceipts)
    }

    fileprivate var isValid: Bool {
        [ambiguousTransitions, responseConflicts, unpairedLegacySamples, capacityLimited, malformedReceipts]
            .allSatisfy { (0...1_000_000_000_000).contains($0) }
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
    var isNative = false
    var nativeReceipt: NativeTokenReceipt?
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
        if type == "token_usage_record" {
            isNative = true
            timestamp = try? record.decode(String.self, forKey: .timestamp)
            nativeReceipt = try? record.decode(NativeTokenReceipt.self, forKey: .payload)
            return
        }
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
    var lastLegacyCredit: Usage?
    var lastLegacyCreditDate: Date?
    var nativeCandidate: Bool?
    var latestNativeUsage: Usage?
    var pendingNativeUsage: Usage?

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
    private var nativeStart: Date?
    // An authoritative owner stays native across later generations, including
    // vendor downgrade or cumulative reset.
    private var nativeOwners: [String: Bool]?
    fileprivate var nativeReceipts: [String: Data]?
    fileprivate var databaseReceiptCount: Int64?
    public private(set) var nativeIssues: NativeUsageIssues?
    private static let nativeReceiptLimit = 65_536
    var forkCount: Int { cursors.values.filter { $0.forked }.count }
    var openTurns: Int { cursors.values.filter { $0.turnOpen && !$0.forked }.count }
    public private(set) var skippedRecords = 0
    public init() {}

    fileprivate mutating func migrate(to target: Int, at now: Date) {
        normalizeLegacyKeys()
        if target >= 3, nativeStart == nil { nativeStart = now }
        version = target
    }

    fileprivate var validNativeState: Bool {
        guard version < 3 || (nativeStart?.timeIntervalSince1970.isFinite ?? false) else { return false }
        if version >= 4 {
            return nativeReceipts == nil && databaseReceiptCount.map({ $0 >= 0 }) == true && (nativeIssues?.isValid ?? true)
        }
        let receiptCount = nativeReceipts?.count ?? 0
        return receiptCount <= Self.nativeReceiptLimit
            && (nativeOwners?.count ?? 0) <= receiptCount
            && (nativeReceipts?.values.allSatisfy { $0.count == 32 } ?? true)
            && (nativeIssues?.isValid ?? true)
    }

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
    private static func parseDate(_ raw: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    private struct NativeImport {
        let owner: Data
        let dateRange: ClosedRange<Date>
        let known: [String: Data]
        let batch: NativeReceiptBatch?
        var authoritative: Bool
        var added: [String: NativeReceiptRow] = [:]
        var issues = NativeUsageIssues()

        mutating func apply(_ record: RolloutRecord, cursor: inout Cursor) throws -> (Date, Usage)? {
            guard let receipt = record.nativeReceipt, receipt.keyIsValid,
                  let raw = record.timestamp, let date = Ledger.parseDate(raw) else {
                issues.malformedReceipts += 1
                return nil
            }
            guard Ledger.anonymousID(receipt.owner) == owner else { return nil }
            guard dateRange.contains(date) else {
                issues.malformedReceipts += 1
                return nil
            }

            let usage = receipt.counters.usage
            let key = Ledger.anonymousID(owner.base64EncodedString() + "\u{0}" + receipt.response).base64EncodedString()
            let digest = Ledger.anonymousID("\(usage.input)/\(usage.output)/\(usage.cached)/\(usage.reasoning)")
            let wasAuthoritative = authoritative
            if let previous = try added[key]?.digest ?? known[key] ?? batch?.digest(for: key) {
                authoritative = true
                if previous == digest {
                    cursor.latestNativeUsage = usage
                } else {
                    issues.responseConflicts += 1
                }
                return nil
            }
            guard batch != nil || known.count + added.count < Ledger.nativeReceiptLimit else {
                issues.capacityLimited += 1
                return nil
            }
            authoritative = true
            cursor.latestNativeUsage = usage
            cursor.pendingNativeUsage = cursor.pendingNativeUsage ?? Usage()
            cursor.pendingNativeUsage?.add(usage)

            // The supported writer persists the receipt before its cumulative event.
            // A potentially overlapping legacy credit at the first receipt stays booked
            // once. Its receipt identity is still retained so a retry cannot add it.
            let overlaps = !wasAuthoritative && (cursor.lastLegacyCreditDate.map {
                date <= $0 || cursor.lastLegacyCredit == usage
            } ?? false)
            added[key] = NativeReceiptRow(digest: digest, utcDay: Ledger.day(date), credited: overlaps ? nil : usage)
            if overlaps {
                issues.ambiguousTransitions += 1
                return nil
            }
            return (date, usage)
        }

        mutating func observeLegacy(_ counters: RolloutRecord.Counters, at date: Date, cursor: inout Cursor) {
            let previous = cursor.cumulative ?? Usage()
            let current = counters.total.usage
            guard current != previous else { return }
            guard cursor.lastTokenDate.map({ date >= $0 }) ?? true else {
                issues.unpairedLegacySamples += 1
                return
            }
            cursor.cumulative = current
            cursor.lastTokenDate = date
            let last = counters.last.usage
            let delta = current.delta(from: previous)
            let paired = delta.map { $0 == cursor.pendingNativeUsage } ?? false
            let latestMatches = last.total > 0 && last == cursor.latestNativeUsage
            cursor.pendingNativeUsage = nil
            cursor.latestNativeUsage = nil
            if !paired && !latestMatches { issues.unpairedLegacySamples += 1 }
        }
    }

    // Called only with a complete newline-delimited record.
    mutating func apply(_ line: Data, cursor: inout Cursor) {
        guard !cursor.forked, !line.withUnsafeBytes(Self.knownUnrelated) else { return }
        var native: NativeImport?
        try? applyRelevant(line, cursor: &cursor, native: &native)
    }

    private mutating func applyRelevant(_ line: Data, cursor: inout Cursor, native: inout NativeImport?) throws {
        guard let record = try? JSONDecoder().decode(RolloutRecord.self, from: line) else {
            skippedRecords += 1
            return
        }
        if record.isMetadata {
            if native == nil || cursor.offset == 0 { cursor.forked = record.isFork }
            return
        }
        if record.isNative {
            if let (date, usage) = try native?.apply(record, cursor: &cursor) { add(usage, at: date) }
            return
        }
        guard !cursor.forked, let kind = record.kind, let raw = record.timestamp else { return }
        guard let date = Self.parseDate(raw) else {
            skippedRecords += 1
            return
        }
        let turn = record.turnID.map(Self.anonymousID)
        var usage = Usage()
        switch kind {
        case .tokenCount:
            guard let counters = record.counters else { return }
            if native?.authoritative == true {
                native?.observeLegacy(counters, at: date, cursor: &cursor)
                return
            }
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
            if native != nil {
                cursor.lastLegacyCredit = increment
                cursor.lastLegacyCreditDate = date
            }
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
        add(usage, at: date)
    }

    private mutating func add(_ usage: Usage, at date: Date) {
        guard usage != Usage() else { return }
        days[Self.day(date), default: Usage()].add(usage)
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

    private struct RolloutIdentity {
        let session: Data
        let rollout: Data
        let threadCreatedAt: Date?
        let createdAt: Date?
    }

    private static func threadCreationTime(_ id: String) -> Date? {
        // Official Codex ThreadId::new uses UUIDv7. Revert changes the rollout
        // generation timestamp but preserves this owner ID and its creation time.
        guard let bytes = UUID(uuidString: id)?.uuid, bytes.6 >> 4 == 7, bytes.8 >> 6 == 2 else { return nil }
        let millis = [bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5]
            .reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Date(timeIntervalSince1970: Double(millis) / 1000)
    }

    private func rolloutIdentity(_ handle: FileHandle) throws -> RolloutIdentity? {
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
                return RolloutIdentity(session: session, rollout: rollout, threadCreatedAt: Self.threadCreationTime(id),
                                       createdAt: meta.sessionCreatedAt.flatMap(Self.parseDate))
            }
            bytes.append(chunk)
        }
        return nil
    }

    public mutating func ingest(_ url: URL) throws {
        try ingest(url, seenAt: Date())
    }

    mutating func ingest(_ url: URL, seenAt: Date, receiptBatch: NativeReceiptBatch? = nil) throws {
        guard url.pathExtension == "jsonl" else { return }
        try ingest(filename: url.lastPathComponent, seenAt: seenAt, receiptBatch: receiptBatch,
                   stamp: { try LocalStore.stamp(at: url) }, open: { try LocalStore.openPrivateRegularFile(url) })
    }

    mutating func ingest(filename: String, seenAt: Date, receiptBatch: NativeReceiptBatch?,
                         stamp: () throws -> RolloutFileStamp, open: () throws -> LocalStore.OpenedFile) throws {
        guard filename.hasPrefix("rollout-"), filename.hasSuffix(".jsonl") else { return }
        let filenameKey = Self.filenameKey(filename)
        let preferredKey = aliases?[filenameKey] ?? filenameKey
        if let known = cursors[preferredKey]?.fileStamps,
           known.contains(try stamp()) { return }

        let file = try open()
        defer { try? file.handle.close() }
        let identity = try rolloutIdentity(file.handle)
        var key = preferredKey
        var cursor = cursors[key] ?? cursors[filename] ?? Cursor()
        var native: NativeImport?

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
            let ownerKey = identity.session.base64EncodedString()
            if let fence = nativeStart, let born = identity.threadCreatedAt, let created = identity.createdAt,
               born > fence, born <= created, created <= seenAt {
                let authoritative = nativeOwners?[ownerKey] == true
                let alreadySeen = cursors[key] != nil || cursors[filename] != nil
                // Incomplete legacy history from multiple pre-adoption generations
                // cannot safely switch to the new source mid-stream.
                let competingGeneration = !authoritative && cursors.contains {
                    $0.key != key && $0.value.sessionHash == identity.session
                }
                if (!alreadySeen || cursor.nativeCandidate == true), !competingGeneration {
                    cursor.nativeCandidate = true
                    native = NativeImport(owner: identity.session, dateRange: created...seenAt.addingTimeInterval(5),
                                          known: nativeReceipts ?? [:], batch: receiptBatch, authoritative: authoritative)
                }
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
                func consumeChunk() throws {
                    try buffer.withUnsafeBytes { chunk in
                        var start = 0
                        while start < count {
                            let newline = Self.firstByte(10, in: chunk, from: start, to: count)
                            let end = newline ?? count
                            let length = end - start
                            if state == .buffering, !cursor.forked || native != nil {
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
                                try additions.applyRelevant(pending, cursor: &cursor, native: &native)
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
                try autoreleasepool { try consumeChunk() }
                #else
                try consumeChunk()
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
        let nativeChanges = native.map { ($0.owner, $0.authoritative, $0.added, $0.issues) }
        native = nil
        if let (owner, authoritative, receipts, issues) = nativeChanges {
            if authoritative {
                if nativeOwners == nil { nativeOwners = [:] }
                nativeOwners?[owner.base64EncodedString()] = true
            }
            if !receipts.isEmpty {
                if let receiptBatch {
                    try receiptBatch.stage(receipts)
                } else {
                    if nativeReceipts == nil { nativeReceipts = [:] }
                    for (key, value) in receipts { nativeReceipts?[key] = value.digest }
                }
            }
            if issues != NativeUsageIssues() {
                if nativeIssues == nil { nativeIssues = NativeUsageIssues() }
                nativeIssues?.add(issues)
            }
        }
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
    private static let currentLedgerVersion = 3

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

    static func validatedStamp(_ metadata: stat) throws -> RolloutFileStamp {
        guard (metadata.st_mode & S_IFMT) == S_IFREG, metadata.st_uid == getuid(), metadata.st_size >= 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return RolloutFileStamp(metadata)
    }

    typealias OpenedFile = (handle: FileHandle, size: UInt64, stamp: RolloutFileStamp)

    static func openPrivateRegularFile(_ url: URL) throws -> OpenedFile {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try adoptPrivateRegularFile(fd)
    }

    /// Consumes the descriptor on both success and failure.
    static func adoptPrivateRegularFile(_ fd: Int32) throws -> OpenedFile {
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
            var unreadableRollouts = 0
            var summary = try updateUsageDatabase(in: folder) { ledger, batch in
                let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
                let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw CocoaError(.fileReadNoPermission)
                }
                unreadableRollouts = try importUsage(root: root, ledger: &ledger, receiptBatch: batch)
            }
            summary.unreadableRollouts = unreadableRollouts
            return summary
        }
    }

    /// Refresh only the listed relative file events, leaving recovery and history
    /// unchanged when the batch exceeds the supported bound.
    public static func refreshUsage(changedRollouts: [String]) throws -> RolloutDeltaRefresh {
        guard changedRollouts.count <= maximumRolloutDeltaPaths else {
            return RolloutDeltaRefresh(summary: nil, outcome: .fullScanRequired)
        }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        return try refreshUsage(changedRollouts: changedRollouts, root: root, folder: directory())
    }

    static func refreshUsage(changedRollouts: [String], root: URL, folder: URL) throws -> RolloutDeltaRefresh {
        guard changedRollouts.count <= maximumRolloutDeltaPaths else {
            return RolloutDeltaRefresh(summary: nil, outcome: .fullScanRequired)
        }
        return try withUsageLock(in: folder) {
            var outcome = RolloutDeltaResult()
            var summary = try updateUsageDatabase(in: folder) { ledger, batch in
                outcome = try importChangedUsage(root: root, relativePaths: changedRollouts, ledger: &ledger, receiptBatch: batch)
            }
            summary.unreadableRollouts = outcome.unreadableRollouts
            return RolloutDeltaRefresh(summary: summary, outcome: outcome)
        }
    }

    /// Clears Mac Monitor's primary and recovery copies. The original Codex rollouts are untouched.
    public static func clearUsage() throws {
        let folder = try directory()
        try withUsageLock(in: folder) {
            if let (primary, mirror, original, _) = try openUsageDatabases(in: folder) {
                let batch = NativeReceiptBatch(primary: primary, mirror: mirror)
                var empty = Ledger()
                empty.migrate(to: databaseLedgerVersion, at: Date())
                empty.revision = try nextRevision(after: original.revision)
                try batch.clear()
                empty.databaseReceiptCount = try batch.receiptCount()
                try batch.commit(revision: empty.revision ?? 0, payload: encode(empty))
            }
            // The explicit clear also clears the old JSON rollback copies.
            try clearUsageJSON(in: folder)
        }
    }

    static func clearUsage(in folder: URL) throws {
        try withUsageLock(in: folder) { try clearUsageJSON(in: folder) }
    }

    private static func clearUsageJSON(in folder: URL) throws {
        let location = folder.appendingPathComponent("usage.json")
        let backupURL = folder.appendingPathComponent("usage-backup.json")
        let (primary, backup) = try readCopies(primary: location, backup: backupURL)
        let previous = max(primary.value?.revision ?? 0, backup.value?.revision ?? 0)
        var empty = Ledger()
        empty.migrate(to: currentLedgerVersion, at: Date())
        empty.revision = try nextRevision(after: previous)
        let bytes = try encode(empty)
        try writePrivate(bytes, to: backupURL)
        try writePrivate(bytes, to: location)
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
            guard ledger.validNativeState, (0...1_000_000_000_000).contains(ledger.skippedRecords),
                  ledger.days.values.allSatisfy(validTotals),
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

    static func updateLedger(at location: URL, now: Date = Date(), update: (inout Ledger) throws -> Void) throws -> UsageSummary {
        let backupURL = location.deletingLastPathComponent().appendingPathComponent("usage-backup.json")
        let (primary, backup) = try readCopies(primary: location, backup: backupURL)
        let original = try latestLedger(primary: primary, backup: backup)
        let restored = original != nil && original != primary.value
        var ledger = original ?? Ledger()
        ledger.migrate(to: currentLedgerVersion, at: now)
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

    private static let databaseLedgerVersion = 4

    private enum DatabaseReplica {
        case missing, damaged, available(ReceiptDatabase, Ledger)

        var state: (database: ReceiptDatabase, ledger: Ledger)? {
            if case let .available(database, ledger) = self { return (database, ledger) }
            return nil
        }
    }

    private static func nextRevision(after previous: UInt64?) throws -> UInt64 {
        let revision = previous ?? 0
        guard revision < UInt64.max else { throw CocoaError(.fileWriteUnknown) }
        return revision + 1
    }

    private static func readDatabase(at url: URL, readOnlySnapshot: Bool = false) throws -> DatabaseReplica {
        do {
            let database = try ReceiptDatabase(url: url, readOnlySnapshot: readOnlySnapshot)
            let row = try database.state()
            let decoder = JSONDecoder()
            guard let header = try? decoder.decode(LedgerVersion.self, from: row.payload) else {
                return .damaged
            }
            guard header.version == databaseLedgerVersion else { throw ReceiptDatabaseError.unsupportedSchema }
            let ledger = try decoder.decode(Ledger.self, from: row.payload)
            guard row.revision == ledger.revision, ledger.validNativeState,
                  row.receiptCount == ledger.databaseReceiptCount,
                  (0...1_000_000_000_000).contains(ledger.skippedRecords), ledger.days.values.allSatisfy(validTotals),
                  ledger.localDays?.values.allSatisfy(validTotals) ?? true else { return .damaged }
            return .available(database, ledger)
        } catch let error as POSIXError where error.code == .ENOENT {
            return .missing
        } catch ReceiptDatabaseError.damaged {
            return .damaged
        } catch is DecodingError {
            return .damaged
        }
    }

    private static func newestDatabase(_ primary: DatabaseReplica, _ mirror: DatabaseReplica)
        throws -> (database: ReceiptDatabase, ledger: Ledger)? {
        if let first = primary.state {
            if let second = mirror.state {
                let revision = first.ledger.revision ?? 0
                let mirrorRevision = second.ledger.revision ?? 0
                if revision == mirrorRevision, first.ledger != second.ledger {
                    throw ReceiptDatabaseError.damaged
                }
                if mirrorRevision > revision { return second }
            }
            return first
        }
        if let second = mirror.state { return second }
        if case .missing = primary, case .missing = mirror { return nil }
        // Existing databases may hold newer native receipts absent from the old JSON;
        // a stale rollback copy cannot safely substitute for two damaged replicas.
        throw ReceiptDatabaseError.damaged
    }

    private static func databaseURLs(in folder: URL) -> (primary: URL, mirror: URL) {
        (folder.appendingPathComponent("usage.sqlite"), folder.appendingPathComponent("usage-backup.sqlite"))
    }

    /// Reads one coherent on-disk revision. This API does not import, migrate, repair, or write.
    /// A nil result means that no SQLite ledger has been established at the supplied folder.
    public static func exportUsageReceipts(in folder: URL, from firstUTCDay: String, through lastUTCDay: String,
                                           maximumReceiptsPerDay: Int = 512) throws -> UsageReceiptExport? {
        let days = try UsageReceiptExport.utcDays(from: firstUTCDay, through: lastUTCDay)
        guard (1...4_096).contains(maximumReceiptsPerDay) else { throw UsageReceiptExportError.invalidReceiptLimit }
        guard folder.isFileURL else { throw UsageReceiptExportError.unavailableDatabase }
        do {
            let urls = databaseURLs(in: folder)
            let primary = try readDatabase(at: urls.primary, readOnlySnapshot: true)
            let mirror = try readDatabase(at: urls.mirror, readOnlySnapshot: true)
            guard let selected = try newestDatabase(primary, mirror) else {
                guard !FileManager.default.fileExists(atPath: markerURL(in: folder).path) else {
                    throw ReceiptDatabaseError.damaged
                }
                return nil
            }
            guard let revision = selected.ledger.revision else { throw ReceiptDatabaseError.damaged }
            let rows = try selected.database.readExportRows(days: days, maximumPerDay: maximumReceiptsPerDay)
            let slices = try days.map { day -> UsageReceiptExport.Day in
                let totals = UsageReceiptExport.Amounts(selected.ledger.days[day] ?? Usage())
                let receipts = rows.receipts[day] ?? []
                let exported = try receipts.reduce(UsageReceiptExport.Amounts()) { try $0.adding($1.amounts) }
                guard exported.isCovered(by: totals) else { throw ReceiptDatabaseError.damaged }

                let coverage: UsageReceiptExport.Coverage
                if rows.limitedDays.contains(day) { coverage = .receiptLimit }
                else if rows.scanLimited { coverage = .scanLimit }
                else if exported == totals { coverage = .complete }
                else { coverage = .uncoveredHistory }
                return .init(utcDay: day, ledgerAmounts: totals, exportedAmounts: exported,
                             coverage: coverage, receipts: receipts)
            }
            return UsageReceiptExport(revision: revision, days: slices)
        } catch ReceiptDatabaseError.unsupportedSchema {
            throw UsageReceiptExportError.unsupportedDatabase
        } catch {
            throw UsageReceiptExportError.unavailableDatabase
        }
    }

    private static let establishedDatabaseRecord = Data("Mac Monitor SQLite ledger v4\n".utf8)

    private static func markerURL(in folder: URL) -> URL {
        folder.appendingPathComponent("usage.sqlite-established")
    }

    private static func confirmDatabaseEstablished(in folder: URL) throws {
        let marker = markerURL(in: folder)
        if try readData(from: marker) == establishedDatabaseRecord { return }
        try writePrivate(establishedDatabaseRecord, to: marker)
        try synchronizeDirectory(folder)
    }

    private static func synchronizeDirectory(_ folder: URL) throws {
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func installDatabase(at destination: URL, initialize: (ReceiptDatabase) throws -> Void) throws {
        let folder = destination.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".usage-store-" + UUID().uuidString)
        defer { unlink(temporary.path) }
        do {
            let database = try ReceiptDatabase(url: temporary, create: true)
            try initialize(database)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try synchronizeDirectory(folder)
    }

    private static func openUsageDatabases(in folder: URL)
        throws -> (primary: ReceiptDatabase, mirror: ReceiptDatabase, ledger: Ledger, restored: Bool)? {
        let urls = databaseURLs(in: folder)
        let primary = try readDatabase(at: urls.primary)
        let mirror = try readDatabase(at: urls.mirror)
        guard let newest = try newestDatabase(primary, mirror) else {
            guard try readData(from: markerURL(in: folder)) == nil else { throw ReceiptDatabaseError.damaged }
            return nil
        }
        try confirmDatabaseEstablished(in: folder)
        let restored = primary.state?.ledger.revision != newest.ledger.revision
        func synchronized(_ copy: DatabaseReplica, at url: URL) throws -> ReceiptDatabase {
            if let copy = copy.state, copy.ledger.revision == newest.ledger.revision { return copy.database }
            try installDatabase(at: url) { try newest.database.copyContents(to: $0) }
            return try ReceiptDatabase(url: url)
        }
        return (try synchronized(primary, at: urls.primary), try synchronized(mirror, at: urls.mirror), newest.ledger, restored)
    }

    private static func migrateUsageDatabase(in folder: URL, at now: Date)
        throws -> (primary: ReceiptDatabase, mirror: ReceiptDatabase, ledger: Ledger, restored: Bool) {
        let (json, backup) = try readCopies(primary: folder.appendingPathComponent("usage.json"),
                                            backup: folder.appendingPathComponent("usage-backup.json"))
        var ledger = try latestLedger(primary: json, backup: backup) ?? Ledger()
        let legacyReceipts = ledger.nativeReceipts?.mapValues { NativeReceiptRow(digest: $0, utcDay: nil, credited: nil) } ?? [:]
        ledger.nativeReceipts = nil
        ledger.databaseReceiptCount = Int64(legacyReceipts.count)
        ledger.migrate(to: databaseLedgerVersion, at: now)
        let revision = try nextRevision(after: ledger.revision)
        ledger.revision = revision
        let payload = try encode(ledger)
        let urls = databaseURLs(in: folder)
        try installDatabase(at: urls.mirror) { database in
            try database.begin()
            try database.insert(legacyReceipts)
            try database.writeState(revision: revision, payload: payload)
            try database.commit()
        }
        let mirror = try ReceiptDatabase(url: urls.mirror)
        try installDatabase(at: urls.primary) { try mirror.copyContents(to: $0) }
        try confirmDatabaseEstablished(in: folder)
        return (try ReceiptDatabase(url: urls.primary), mirror, ledger, false)
    }

    // The caller holds the process lock in the normal app entry points.
    static func updateUsageDatabase(in folder: URL, now: Date = Date(),
                                    update: (inout Ledger, NativeReceiptBatch) throws -> Void) throws -> UsageSummary {
        let (primary, mirror, original, restored) = try openUsageDatabases(in: folder) ?? migrateUsageDatabase(in: folder, at: now)
        // This optional index does not change receipt or ledger data. The exporter
        // can still use a bounded scan if index creation cannot complete.
        try? primary.installReceiptExportIndex()
        try? mirror.installReceiptExportIndex()
        let batch = NativeReceiptBatch(primary: primary, mirror: mirror)
        var ledger = original
        try update(&ledger, batch)
        if ledger != original {
            let revision = try nextRevision(after: ledger.revision)
            ledger.revision = revision
            ledger.lastImportedAt = now
            ledger.databaseReceiptCount = try batch.receiptCount()
            try batch.commit(revision: revision, payload: encode(ledger))
        }
        return UsageSummary(ledger, restored: restored)
    }

    public static func loadUsageAnalysis() throws -> UsageAnalysis? {
        let folder = try directory()
        let urls = databaseURLs(in: folder)
        if let current = try newestDatabase(readDatabase(at: urls.primary), readDatabase(at: urls.mirror)) {
            return UsageAnalysis(current.ledger)
        }
        guard try readData(from: markerURL(in: folder)) == nil else { throw ReceiptDatabaseError.damaged }
        let (primary, backup) = try readCopies(primary: folder.appendingPathComponent("usage.json"),
                                               backup: folder.appendingPathComponent("usage-backup.json"))
        return try latestLedger(primary: primary, backup: backup).map(UsageAnalysis.init)
    }

    @discardableResult
    public static func importUsage(root: URL, ledger: inout Ledger) throws -> Int {
        try importUsage(root: root, ledger: &ledger, receiptBatch: nil)
    }

    private static func importUsage(root: URL, ledger: inout Ledger, receiptBatch: NativeReceiptBatch?) throws -> Int {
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
                        try ledger.ingest(url, seenAt: Date(), receiptBatch: receiptBatch)
                    }
                } catch let error as ReceiptDatabaseError {
                    throw error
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
    private let localTimeZoneID: String?
    private let localTokenTotals: [String: Int64]?
    public let skippedRecords: Int
    public let source: UsageSource
    public let chatGPTSource: UsageSource?
    public let workSource: UsageSource?

    public let daily: [Int64]
    public let conflicts: Int
    public let restored: Bool
    public let refreshedAt: Date?
    public let unattributedForks: Int?
    public let nativeIssues: NativeUsageIssues?
    public let openTurns: Int?
    public fileprivate(set) var unreadableRollouts: Int?

    public func localTokenTotal(on date: Date) -> Int64? {
        guard let localTimeZoneID, let zone = TimeZone(identifier: localTimeZoneID) else { return nil }
        return localTokenTotals?[Ledger.day(date, in: zone)]
    }

    public init(_ ledger: Ledger, now: Date = Date(), restored: Bool = false) {
        self.restored = restored
        refreshedAt = now
        unattributedForks = ledger.forkCount
        nativeIssues = ledger.nativeIssues
        openTurns = ledger.openTurns
        conflicts = ledger.conflicts
        daily = (0..<30).reversed().map { ago in
            ledger.days[Ledger.day(now.addingTimeInterval(-Double(ago) * 86_400))]?.total ?? 0
        }
        today = ledger.summary(from: Ledger.day(now), through: Ledger.day(now))
        week = ledger.summary(from: Ledger.day(now.addingTimeInterval(-6 * 86_400)), through: Ledger.day(now))
        all = ledger.summary()
        let localDays = ledger.localDays ?? (ledger.days.isEmpty ? [:] : nil)
        let localZone = ledger.localTimeZoneID.flatMap(TimeZone.init(identifier:)) ?? .current
        localTimeZoneID = localDays == nil ? nil : localZone.identifier
        if let localDays {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = localZone
            let adjacentDays = (-1...1).compactMap { calendar.date(byAdding: .day, value: $0, to: now) }
            localTokenTotals = Dictionary(uniqueKeysWithValues: adjacentDays.map { date in
                let day = Ledger.day(date, in: localZone)
                return (day, localDays[day]?.total ?? 0)
            })
        } else {
            localTokenTotals = nil
        }
        skippedRecords = ledger.skippedRecords
        source = .codexLocalRollout
        chatGPTSource = nil
        workSource = nil
    }
}

public enum UsageSource: String, Codable, Sendable {
    case codexLocalRollout
}
