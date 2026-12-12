import CryptoKit
import Foundation

public enum SharedUsageError: Error, Equatable, Sendable {
    case invalidNamespaceKey
    case invalidSourceDigest
    case invalidDay
    case invalidCounters
    case namespaceMismatch
    case counterOverflow
}

/// A canonical Gregorian day in UTC, represented only by its calendar date.
public struct SharedUsageDay: Codable, Hashable, Sendable {
    public let value: String

    public init(_ value: String) throws {
        let bytes = Array(value.utf8)
        let digits = [0, 1, 2, 3, 5, 6, 8, 9]
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
              digits.allSatisfy({ (48...57).contains(bytes[$0]) }) else {
            throw SharedUsageError.invalidDay
        }
        func number(_ range: Range<Int>) -> Int {
            bytes[range].reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        let year = number(0..<4)
        let month = number(5..<7)
        let day = number(8..<10)
        let leap = year.isMultiple(of: 400) || (year.isMultiple(of: 4) && !year.isMultiple(of: 100))
        let monthLengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard year > 0, (1...12).contains(month), (1...monthLengths[month - 1]).contains(day) else {
            throw SharedUsageError.invalidDay
        }
        self.value = value
    }

    public init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// Exact token counts. Cached and reasoning counts are subsets of input and output.
public struct SharedUsageCounters: Codable, Equatable, Sendable {
    public let input: Int64
    public let cached: Int64
    public let output: Int64
    public let reasoning: Int64
    public var total: Int64 { input + output }

    public init(input: Int64, cached: Int64, output: Int64, reasoning: Int64) throws {
        guard input >= 0, output >= 0, (0...input).contains(cached), (0...output).contains(reasoning) else {
            throw SharedUsageError.invalidCounters
        }
        guard !input.addingReportingOverflow(output).overflow else {
            throw SharedUsageError.counterOverflow
        }
        self.input = input
        self.cached = cached
        self.output = output
        self.reasoning = reasoning
    }

    private enum CodingKeys: String, CodingKey { case input, cached, output, reasoning }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            input: values.decode(Int64.self, forKey: .input),
            cached: values.decode(Int64.self, forKey: .cached),
            output: values.decode(Int64.self, forKey: .output),
            reasoning: values.decode(Int64.self, forKey: .reasoning)
        )
    }

    fileprivate func adding(_ other: Self) throws -> Self {
        func sum(_ left: Int64, _ right: Int64) throws -> Int64 {
            let (value, overflow) = left.addingReportingOverflow(right)
            guard !overflow else { throw SharedUsageError.counterOverflow }
            return value
        }
        return try Self(
            input: sum(input, other.input),
            cached: sum(cached, other.cached),
            output: sum(output, other.output),
            reasoning: sum(reasoning, other.reasoning)
        )
    }
}

/// Shareable receipt fields. The identifier and the payload tag are keyed separately.
public struct SharedUsageReceipt: Codable, Equatable, Sendable {
    public let id: Data
    public let utcDay: SharedUsageDay
    public let counters: SharedUsageCounters
    public let payloadTag: Data

    fileprivate init(id: Data, utcDay: SharedUsageDay, counters: SharedUsageCounters, payloadTag: Data) {
        self.id = id
        self.utcDay = utcDay
        self.counters = counters
        self.payloadTag = payloadTag
    }
}

public enum SharedUsageCoverage: String, Codable, Sendable {
    /// Totals cover the supplied authenticated receipts.
    case receiptsOnly
    /// Some history lacks receipts or could not be reconciled.
    case unknownHistory
}

public struct SharedUsageInput: Codable, Sendable {
    public let namespaceID: Data
    public let receipts: [SharedUsageReceipt]
    public let coverage: SharedUsageCoverage

    public init(namespaceID: Data, receipts: [SharedUsageReceipt], coverage: SharedUsageCoverage) {
        self.namespaceID = namespaceID
        self.receipts = receipts
        self.coverage = coverage
    }
}

public struct SharedUsageReconciliation: Equatable, Sendable {
    public let namespaceID: Data
    public let verifiedTotalsByDay: [SharedUsageDay: SharedUsageCounters]
    public let acceptedReceiptCount: Int
    public let rejectedReceiptCount: Int
    public let quarantinedReceiptIDs: Set<Data>
    public let coverage: SharedUsageCoverage
}

/// In-memory reconciliation for one group. Callers supply a unique, user-approved
/// 32-byte key for that group's folder and retain any original receipt evidence locally.
public struct SharedUsageGroup: Sendable {
    private static let namespaceDomain = Data("MacMonitor.SharedUsage.namespace.v1\0".utf8)
    private static let receiptDomain = Data("MacMonitor.SharedUsage.receipt.v1\0".utf8)
    private static let payloadDomain = Data("MacMonitor.SharedUsage.payload.v1\0".utf8)
    private static let shardDomain = Data("MacMonitor.SharedUsage.shard.v1\0".utf8)
    private static let installationDomain = Data("MacMonitor.SharedUsage.installation.v1\0".utf8)
    private static let digestSize = 32

    public let namespaceID: Data
    private let key: SymmetricKey

    public init(approvedNamespaceKey: Data) throws {
        guard approvedNamespaceKey.count == Self.digestSize else { throw SharedUsageError.invalidNamespaceKey }
        let key = SymmetricKey(data: approvedNamespaceKey)
        self.key = key
        namespaceID = Data(HMAC<SHA256>.authenticationCode(for: Self.namespaceDomain, using: key))
    }

    /// The stable source digest comes from an independently verifiable receipt.
    /// It is an input only. The shareable record holds its group-keyed identifier.
    public func receipt(sourceDigest: Data, utcDay: SharedUsageDay, counters: SharedUsageCounters) throws -> SharedUsageReceipt {
        guard sourceDigest.count == Self.digestSize else { throw SharedUsageError.invalidSourceDigest }
        let id = Data(HMAC<SHA256>.authenticationCode(for: Self.receiptDomain + sourceDigest, using: key))
        let payload = Self.payload(id: id, day: utcDay, counters: counters)
        let tag = Data(HMAC<SHA256>.authenticationCode(for: payload, using: key))
        return SharedUsageReceipt(id: id, utcDay: utcDay, counters: counters, payloadTag: tag)
    }

    public func reconcile(_ inputs: [SharedUsageInput]) throws -> SharedUsageReconciliation {
        guard inputs.allSatisfy({ $0.namespaceID == namespaceID }) else { throw SharedUsageError.namespaceMismatch }
        var accepted: [Data: SharedUsageReceipt] = [:]
        var quarantine = Set<Data>()
        var rejected = 0
        for input in inputs {
            for receipt in input.receipts {
                guard authenticates(receipt) else {
                    rejected += 1
                    continue
                }
                guard !quarantine.contains(receipt.id) else { continue }
                if let previous = accepted[receipt.id] {
                    if previous != receipt {
                        accepted.removeValue(forKey: receipt.id)
                        quarantine.insert(receipt.id)
                    }
                } else {
                    accepted[receipt.id] = receipt
                }
            }
        }

        var byDay: [SharedUsageDay: SharedUsageCounters] = [:]
        for receipt in accepted.values {
            if let existing = byDay[receipt.utcDay] {
                byDay[receipt.utcDay] = try existing.adding(receipt.counters)
            } else {
                byDay[receipt.utcDay] = receipt.counters
            }
        }
        let unknown = inputs.isEmpty || rejected > 0 || !quarantine.isEmpty ||
            inputs.contains { $0.coverage == .unknownHistory }
        return SharedUsageReconciliation(
            namespaceID: namespaceID,
            verifiedTotalsByDay: byDay,
            acceptedReceiptCount: accepted.count,
            rejectedReceiptCount: rejected,
            quarantinedReceiptIDs: quarantine,
            coverage: unknown ? .unknownHistory : .receiptsOnly
        )
    }

    func authenticates(_ receipt: SharedUsageReceipt) -> Bool {
        guard receipt.id.count == Self.digestSize, receipt.payloadTag.count == Self.digestSize else { return false }
        let payload = Self.payload(id: receipt.id, day: receipt.utcDay, counters: receipt.counters)
        return HMAC<SHA256>.isValidAuthenticationCode(receipt.payloadTag, authenticating: payload, using: key)
    }

    func shardTag(for bytes: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Self.shardDomain + bytes, using: key))
    }

    func authenticatesShard(_ bytes: Data, tag: Data) -> Bool {
        tag.count == Self.digestSize &&
            HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Self.shardDomain + bytes, using: key)
    }

    func installationID(for localID: UUID) -> UUID {
        let input = Self.installationDomain + Data(localID.uuidString.utf8)
        var id = Array(HMAC<SHA256>.authenticationCode(for: input, using: key).prefix(16))
        id[6] = id[6] & 0x0F | 0x80
        id[8] = id[8] & 0x3F | 0x80
        return UUID(uuid: (id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7],
                           id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]))
    }

    private static func payload(id: Data, day: SharedUsageDay, counters: SharedUsageCounters) -> Data {
        var payload = payloadDomain + id
        payload.append(contentsOf: day.value.utf8)
        for value in [counters.input, counters.cached, counters.output, counters.reasoning] {
            withUnsafeBytes(of: value.bigEndian) { payload.append(contentsOf: $0) }
        }
        return payload
    }
}
