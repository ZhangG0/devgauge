import Foundation

public enum UsageReceiptExportError: Error, Equatable {
    case invalidUTCRange, invalidReceiptLimit, unavailableDatabase, unsupportedDatabase
}

/// The exported representation intentionally omits sessions, owners, paths, and import state.
public struct UsageReceiptExport: Codable, Equatable, Sendable {
    public struct Amounts: Codable, Equatable, Sendable {
        public let input: Int64
        public let output: Int64
        public let cached: Int64
        public let reasoning: Int64

        init(input: Int64 = 0, output: Int64 = 0, cached: Int64 = 0, reasoning: Int64 = 0) {
            self.input = input
            self.output = output
            self.cached = cached
            self.reasoning = reasoning
        }

        init(_ value: Usage) {
            self.init(input: value.input, output: value.output, cached: value.cached, reasoning: value.reasoning)
        }

        func adding(_ other: Self) throws -> Self {
            let (input, inputOverflow) = input.addingReportingOverflow(other.input)
            let (output, outputOverflow) = output.addingReportingOverflow(other.output)
            let (cached, cachedOverflow) = cached.addingReportingOverflow(other.cached)
            let (reasoning, reasoningOverflow) = reasoning.addingReportingOverflow(other.reasoning)
            guard !inputOverflow, !outputOverflow, !cachedOverflow, !reasoningOverflow else {
                throw ReceiptDatabaseError.damaged
            }
            return Self(input: input, output: output, cached: cached, reasoning: reasoning)
        }

        func isCovered(by total: Self) -> Bool {
            input <= total.input && output <= total.output && cached <= total.cached && reasoning <= total.reasoning
        }
    }

    public struct Receipt: Codable, Equatable, Sendable {
        /// The 32-byte SHA-256 request key. This is different from the receipt's usage digest.
        public let id: Data
        public let utcDay: String
        public let amounts: Amounts
    }

    public enum Coverage: String, Codable, Sendable {
        case complete, uncoveredHistory, receiptLimit, scanLimit
    }

    public struct Day: Codable, Equatable, Sendable {
        public let utcDay: String
        public let ledgerAmounts: Amounts
        public let exportedAmounts: Amounts
        public let coverage: Coverage
        public let receipts: [Receipt]
    }

    public let revision: UInt64
    public let days: [Day]

    static func utcDays(from first: String, through last: String) throws -> [String] {
        func parse(_ value: String) -> Date? {
            guard value.utf8.count == 10,
                  let date = try? Date.ISO8601FormatStyle().parse(value + "T00:00:00Z"),
                  Ledger.day(date) == value else { return nil }
            return date
        }

        guard let start = parse(first), let end = parse(last), start <= end,
              end.timeIntervalSince(start) <= 30 * 86_400 else {
            throw UsageReceiptExportError.invalidUTCRange
        }
        let count = Int(end.timeIntervalSince(start) / 86_400) + 1
        return (0..<count).map { Ledger.day(start.addingTimeInterval(Double($0) * 86_400)) }
    }
}
