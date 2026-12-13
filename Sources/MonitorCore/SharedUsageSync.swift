import CryptoKit
import Foundation

public struct SharedUsageTotals: Equatable, Sendable {
    public let today: Int64
    public let week: Int64
    public let month: Int64
    public let hasIncompleteCoverage: Bool
    public let refreshedAt: Date
}

/// Local consent and replay protection for a single approved folder. The folder
/// fingerprint and installation UUID are kept in the private app directory.
public struct SharedUsageSync: Codable, Sendable {
    private enum State: String, Codable, Sendable { case enabled, removing }

    private let folderID: Data
    private let namespaceID: Data
    private let installationID: UUID
    private var state: State
    private var observed: [SharedUsageShardID: SharedUsageShardStamp] = [:]

    public var fingerprint: String {
        namespaceID.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public var removalPending: Bool { state == .removing }

    private static func stateFile(in store: URL, folderID: Data) -> URL {
        let ID = folderID.map { String(format: "%02x", $0) }.joined()
        return store.appendingPathComponent("shared-usage-\(ID).json")
    }

    private static func folderID(_ folder: URL) -> Data {
        Data(SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)))
    }

    public static func load(folder: URL, store: URL) throws -> Self? {
        let id = folderID(folder)
        guard let session = try LocalStore.load(Self.self, from: stateFile(in: store, folderID: id)) else { return nil }
        guard session.folderID == id else { throw SharedUsageDirectoryError.namespaceMismatch }
        return session
    }

    public static func enable(folder: URL, store: URL, expectedNamespaceID: Data?) throws -> Self {
        guard try load(folder: folder, store: store) == nil else { throw CocoaError(.fileWriteFileExists) }
        let id = UUID()
        let directory: SharedUsageDirectory
        if let expectedNamespaceID {
            directory = try .join(inApprovedFolder: folder, installationID: id, expectedNamespaceID: expectedNamespaceID)
        } else {
            directory = try .create(inApprovedFolder: folder, installationID: id)
        }
        let session = Self(folderID: folderID(folder), namespaceID: directory.group.namespaceID,
                           installationID: id, state: .enabled)
        try session.persist(in: store)
        return session
    }

    public static func disable(folder: URL, store: URL) throws {
        guard var session = try load(folder: folder, store: store) else { return }
        // Commit the opt-out first so a failed removal or restart cannot publish again.
        session.state = .removing
        try session.persist(in: store)
        let directory = try session.directory(in: folder)
        _ = try directory.removeLocalShards()
        try FileManager.default.removeItem(at: stateFile(in: store, folderID: session.folderID))
    }

    public static func synchronize(folder: URL, store: URL, at now: Date = Date()) throws -> SharedUsageTotals? {
        guard var session = try load(folder: folder, store: store), !session.removalPending else { return nil }
        let directory = try session.directory(in: folder)
        let today = Ledger.day(now)
        let week = Ledger.day(now.addingTimeInterval(-6 * 86_400))
        let month = Ledger.day(now.addingTimeInterval(-29 * 86_400))
        let cutoff = try SharedUsageDay(month)

        try directory.expireLocalShards(policy: .removeLocalBefore(cutoff))
        let previous = session.observed.filter { $0.key.utcDay.value >= month }
        let initial = try directory.read(previous: previous)
        try session.remember(initial, since: month, in: store)
        var current = initial
        let export = try LocalStore.exportUsageReceipts(in: store, from: month, through: today,
                                                       maximumReceiptsPerDay: SharedUsageDirectory.maxReceiptsPerShard)
        if let export {
            var wroteShard = false
            for day in export.days {
                let utcDay = try SharedUsageDay(day.utcDay)
                let shardID = SharedUsageShardID(installationID: directory.groupInstallationID, utcDay: utcDay)
                let stamp = initial.readState.stamps[shardID]
                guard !day.receipts.isEmpty || day.coverage != .complete || stamp != nil else { continue }
                let receipts = try day.receipts.map { row in
                    let tokens = row.amounts
                    return try directory.group.receipt(
                        sourceDigest: row.id, utcDay: utcDay,
                        counters: SharedUsageCounters(input: tokens.input, cached: tokens.cached,
                                                      output: tokens.output, reasoning: tokens.reasoning)
                    )
                }
                let coverage: SharedUsageCoverage = day.coverage == .complete ? .receiptsOnly : .unknownHistory
                let prior = stamp?.revision ?? 0
                let (next, overflow) = prior.addingReportingOverflow(1)
                guard !overflow else { throw SharedUsageError.counterOverflow }
                if try directory.write(utcDay: utcDay, revision: max(next, export.revision),
                                       receipts: receipts, coverage: coverage) == .replaced {
                    wroteShard = true
                }
            }
            if wroteShard { current = try directory.read(previousState: initial.readState) }
        }

        try session.remember(current, since: month, in: store)
        let report = current.reconciliation
        let totals = report.verifiedTotalsByDay.filter { (month...today).contains($0.key.value) }
        var weekTotal: Int64 = 0
        var monthTotal: Int64 = 0
        for (day, tokens) in totals {
            monthTotal = try adding(monthTotal, tokens.total)
            if day.value >= week { weekTotal = try adding(weekTotal, tokens.total) }
        }
        let todayTotal = totals.first { $0.key.value == today }?.value.total ?? 0
        return SharedUsageTotals(today: todayTotal, week: weekTotal, month: monthTotal,
                                 hasIncompleteCoverage: export == nil || report.coverage == .unknownHistory,
                                 refreshedAt: now)
    }

    private mutating func remember(_ snapshot: SharedUsageDirectorySnapshot, since day: String, in store: URL) throws {
        let stamps = snapshot.readState.stamps.filter { $0.key.utcDay.value >= day }
        guard stamps != observed else { return }
        observed = stamps
        try persist(in: store)
    }

    private func persist(in store: URL) throws {
        try LocalStore.save(self, to: Self.stateFile(in: store, folderID: folderID))
    }

    private func directory(in folder: URL) throws -> SharedUsageDirectory {
        try .join(inApprovedFolder: folder, installationID: installationID, expectedNamespaceID: namespaceID)
    }

    private static func adding(_ left: Int64, _ right: Int64) throws -> Int64 {
        let (sum, overflow) = left.addingReportingOverflow(right)
        guard !overflow else { throw SharedUsageError.counterOverflow }
        return sum
    }
}
