import SQLite3
import XCTest
@testable import MonitorCore

final class UsageReceiptExportTests: XCTestCase {
    private let day = "2026-12-12"
    private let nextDay = "2026-12-13"

    private func inTemporaryStore<T>(_ action: (URL) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try action(folder)
    }

    private func amounts(_ input: Int64, output: Int64 = 0, cached: Int64 = 0, reasoning: Int64 = 0) -> Usage {
        var value = Usage()
        value.input = input
        value.output = output
        value.cached = cached
        value.reasoning = reasoning
        return value
    }

    private func key(_ number: Int) -> String {
        var unique = Int64(number).bigEndian
        let prefix = withUnsafeBytes(of: &unique) { Data($0) }
        return (prefix + Data(repeating: 0x31, count: 24)).base64EncodedString()
    }

    private func row(_ day: String?, _ credited: Usage?) -> NativeReceiptRow {
        NativeReceiptRow(digest: Data(repeating: 0x89, count: 32), utcDay: day, credited: credited)
    }

    private func payload(revision: UInt64, totals: [String: Usage], count: Int) throws -> Data {
        let encoder = JSONEncoder()
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(Ledger())) as? [String: Any])
        value["version"] = 4
        value["revision"] = revision
        value["nativeStart"] = 0
        value["databaseReceiptCount"] = count
        value["days"] = try JSONSerialization.jsonObject(with: encoder.encode(totals))
        value["rolloutKeys"] = ["/Private/synthetic/rollout.jsonl": "synthetic-private-owner"]
        return try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
    }

    @discardableResult
    private func makeDatabase(_ url: URL, revision: UInt64 = 1, totals: [String: Usage],
                              rows: [String: NativeReceiptRow]) throws -> ReceiptDatabase {
        let database = try ReceiptDatabase(url: url, create: true)
        try database.begin()
        try database.insert(rows)
        try database.writeState(revision: revision, payload: payload(revision: revision, totals: totals, count: rows.count))
        try database.commit()
        return database
    }

    func testReturnsExactCreditedIdentityAndUnknownLegacyRemainderWithoutPaths() throws {
        try inTemporaryStore { folder in
            var recorded = amounts(13, output: 5, cached: 3, reasoning: 1)
            recorded.completed = 99
            let credited = amounts(5, output: 5, cached: 3, reasoning: 1)
            _ = try makeDatabase(folder.appendingPathComponent("usage.sqlite"), revision: 7,
                                 totals: [day: recorded, nextDay: amounts(100)], rows: [
                                    key(2): row(day, credited),
                                    key(4): row(day, nil),
                                    key(5): row(nil, nil),
                                    key(6): row("2026-12-11", amounts(10))
                                 ])
            let export = try XCTUnwrap(LocalStore.exportUsageReceipts(in: folder, from: day, through: nextDay))
            XCTAssertEqual(export.revision, 7)
            XCTAssertEqual(export.days.map(\.utcDay), [day, nextDay])
            XCTAssertEqual(export.days.map(\.coverage), [.uncoveredHistory, .uncoveredHistory])
            XCTAssertEqual(export.days[0].ledgerAmounts, .init(input: 13, output: 5, cached: 3, reasoning: 1))
            XCTAssertEqual(export.days[0].exportedAmounts, .init(input: 5, output: 5, cached: 3, reasoning: 1))
            XCTAssertEqual(export.days[0].receipts.map(\.utcDay), [day])
            XCTAssertEqual(export.days[0].receipts.map(\.id), [try XCTUnwrap(Data(base64Encoded: key(2)))])
            XCTAssertTrue(export.days[1].receipts.isEmpty)

            let bytes = try JSONEncoder().encode(export)
            let output = String(decoding: bytes, as: UTF8.self)
            for privateValue in ["synthetic-private-owner", "rollout", "completed", key(4), key(5), key(6)] {
                XCTAssertFalse(output.contains(privateValue))
            }
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let dayRows = try XCTUnwrap(wire["days"] as? [[String: Any]])
            let receipts = try XCTUnwrap(dayRows.first?["receipts"] as? [[String: Any]])
            let details = try XCTUnwrap(receipts.first?["amounts"] as? [String: Any])
            XCTAssertEqual(Set(wire.keys), ["revision", "days"])
            XCTAssertEqual(Set(try XCTUnwrap(receipts.first).keys), ["id", "utcDay", "amounts"])
            XCTAssertEqual(Set(details.keys), ["input", "output", "cached", "reasoning"])
        }
    }

    func testPerDayLimitIsIndependentAndCoverageRemainsConservative() throws {
        try inTemporaryStore { folder in
            _ = try makeDatabase(folder.appendingPathComponent("usage.sqlite"),
                                 totals: [day: amounts(3), nextDay: amounts(9)], rows: [
                                    key(1): row(day, amounts(1)), key(2): row(day, amounts(2)),
                                    key(3): row(nextDay, amounts(9))
                                 ])
            let limited = try XCTUnwrap(LocalStore.exportUsageReceipts(in: folder, from: day, through: nextDay,
                                                                        maximumReceiptsPerDay: 1))
            XCTAssertEqual(limited.days.map(\.coverage), [.receiptLimit, .complete])
            XCTAssertEqual(limited.days.map { $0.receipts.count }, [1, 1])
            XCTAssertLessThan(limited.days[0].exportedAmounts.input, 3)
            let complete = try XCTUnwrap(LocalStore.exportUsageReceipts(in: folder, from: day, through: nextDay))
            XCTAssertEqual(complete.days.map(\.coverage), [.complete, .complete])
            XCTAssertEqual(complete.days[0].exportedAmounts.input, 3)
        }
    }

    func testSelectsNewerReplicaWithoutWritingFilesOrRepairingOlderReplica() throws {
        try inTemporaryStore { folder in
            let primary = folder.appendingPathComponent("usage.sqlite")
            let mirror = folder.appendingPathComponent("usage-backup.sqlite")
            _ = try makeDatabase(primary, revision: 1, totals: [day: amounts(3)], rows: [key(1): row(day, amounts(3))])
            _ = try makeDatabase(mirror, revision: 2, totals: [day: amounts(10)], rows: [
                key(1): row(day, amounts(3)), key(2): row(day, amounts(7))
            ])
            let files = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
            let before = try [Data(contentsOf: primary), Data(contentsOf: mirror)]
            let export = try XCTUnwrap(LocalStore.exportUsageReceipts(in: folder, from: day, through: day))
            XCTAssertEqual(export.revision, 2)
            XCTAssertEqual(export.days.first?.coverage, .complete)
            XCTAssertEqual(export.days.first?.ledgerAmounts.input, 10)
            XCTAssertEqual(export.days.first?.receipts.count, 2)
            XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)), files)
            XCTAssertEqual(try [Data(contentsOf: primary), Data(contentsOf: mirror)], before)
        }
    }

    func testRoundTripsUTCDateAndRefusesUnboundedRanges() throws {
        try inTemporaryStore { folder in
            for (first, last) in [("2026-02-30", day), ("2026-12-01' --", day), (nextDay, day),
                                  ("2026-01-01", day)] {
                XCTAssertThrowsError(try LocalStore.exportUsageReceipts(in: folder, from: first, through: last)) {
                    XCTAssertEqual($0 as? UsageReceiptExportError, .invalidUTCRange)
                }
            }
            XCTAssertThrowsError(try LocalStore.exportUsageReceipts(in: folder, from: day, through: day,
                                                                     maximumReceiptsPerDay: 4_097)) {
                XCTAssertEqual($0 as? UsageReceiptExportError, .invalidReceiptLimit)
            }
            let nonlocal = try XCTUnwrap(URL(string: "https://example.invalid/usage"))
            XCTAssertThrowsError(try LocalStore.exportUsageReceipts(in: nonlocal, from: day, through: day)) {
                XCTAssertEqual($0 as? UsageReceiptExportError, .unavailableDatabase)
            }
            XCTAssertNil(try LocalStore.exportUsageReceipts(in: folder, from: day, through: day))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    func testExcessNativeAmountsFailClosed() throws {
        try inTemporaryStore { folder in
            _ = try makeDatabase(folder.appendingPathComponent("usage.sqlite"),
                                 totals: [day: amounts(1)], rows: [key(1): row(day, amounts(3))])
            XCTAssertThrowsError(try LocalStore.exportUsageReceipts(in: folder, from: day, through: day)) {
                XCTAssertEqual($0 as? UsageReceiptExportError, .unavailableDatabase)
            }
        }
    }

    func testPinnedReaderDoesNotMixLedgerRevisionWithConcurrentWALCommit() throws {
        try inTemporaryStore { folder in
            let url = folder.appendingPathComponent("usage.sqlite")
            _ = try makeDatabase(url, totals: [day: amounts(3)], rows: [key(1): row(day, amounts(3))])
            try dropExportIndex(at: url)
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
            let control = try XCTUnwrap(handle)
            XCTAssertEqual(sqlite3_exec(control, """
                PRAGMA journal_mode=WAL;
                BEGIN IMMEDIATE;
                UPDATE usage_state SET payload=payload WHERE id=1;
                COMMIT
                """, nil, nil, nil), SQLITE_OK)
            defer { sqlite3_close(control) }

            let reader = try ReceiptDatabase(url: url, readOnlySnapshot: true)
            XCTAssertEqual(try reader.state().revision, 1)
            let writer = try ReceiptDatabase(url: url)
            try writer.installReceiptExportIndex()
            try writer.begin()
            try writer.insert([key(2): row(day, amounts(7))])
            try writer.writeState(revision: 2, payload: payload(revision: 2, totals: [day: amounts(10)], count: 2))
            try writer.commit()

            let oldRows = try reader.readExportRows(days: [day], maximumPerDay: 4)
            XCTAssertEqual(oldRows.receipts[day]?.map(\.amounts.input), [3])
            XCTAssertEqual(try reader.state().revision, 1)
            XCTAssertThrowsError(try reader.writeState(revision: 3, payload: Data([1])))
            let new = try XCTUnwrap(LocalStore.exportUsageReceipts(in: folder, from: day, through: day))
            XCTAssertEqual(new.revision, 2)
            XCTAssertEqual(new.days.first?.ledgerAmounts.input, 10)
            XCTAssertEqual(new.days.first?.receipts.map(\.amounts.input), [3, 7])
        }
    }

    private func sqlite<T>(_ url: URL, flags: Int32, _ action: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &pointer, flags, nil), SQLITE_OK)
        let database = try XCTUnwrap(pointer)
        defer { sqlite3_close(database) }
        return try action(database)
    }

    private func statement<T>(_ sql: String, on database: OpaquePointer,
                              _ action: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database, sql, -1, &pointer, nil), SQLITE_OK)
        let statement = try XCTUnwrap(pointer)
        defer { sqlite3_finalize(statement) }
        return try action(statement)
    }

    private func integer(_ sql: String, at url: URL) throws -> Int32 {
        try sqlite(url, flags: SQLITE_OPEN_READONLY) { database in
            try statement(sql, on: database) {
                XCTAssertEqual(sqlite3_step($0), SQLITE_ROW)
                return sqlite3_column_int($0, 0)
            }
        }
    }

    private func dropExportIndex(at url: URL) throws {
        try sqlite(url, flags: SQLITE_OPEN_READWRITE) {
            XCTAssertEqual(sqlite3_exec($0, "DROP INDEX native_receipts_credited_day_key", nil, nil, nil), SQLITE_OK)
        }
    }

    func testExistingV1IsReadOnlyUntilWriterAddsIndexWithoutChangingLedger() throws {
        try inTemporaryStore { folder in
            let replicas = ["usage.sqlite", "usage-backup.sqlite"].map { folder.appendingPathComponent($0) }
            for url in replicas {
                _ = try makeDatabase(url, revision: 7, totals: [day: amounts(3)], rows: [key(1): row(day, amounts(3))])
                try dropExportIndex(at: url)
            }
            let hasIndex = """
                SELECT count(*) FROM sqlite_schema WHERE name='native_receipts_credited_day_key'
                """
            XCTAssertEqual(try replicas.map { try integer(hasIndex, at: $0) }, [0, 0])
            let original = try replicas.map { url in try ReceiptDatabase(url: url, readOnlySnapshot: true).state() }
            let beforeBytes = try replicas.map { try Data(contentsOf: $0) }
            let before = try XCTUnwrap(LocalStore.exportUsageReceipts(in: folder, from: day, through: day))
            XCTAssertEqual(try replicas.map { try Data(contentsOf: $0) }, beforeBytes)
            XCTAssertEqual(before.days.first?.coverage, .complete)

            XCTAssertEqual(try LocalStore.updateUsageDatabase(in: folder) { _, _ in }.all.total, 3)
            XCTAssertEqual(try replicas.map { try integer(hasIndex, at: $0) }, [1, 1])
            XCTAssertEqual(try replicas.map { try integer("PRAGMA user_version", at: $0) }, [1, 1])
            let schemaAfterFirstRefresh = try replicas.map { try integer("PRAGMA schema_version", at: $0) }
            XCTAssertEqual(try LocalStore.updateUsageDatabase(in: folder) { _, _ in }.all.total, 3)
            XCTAssertEqual(try replicas.map { try integer("PRAGMA schema_version", at: $0) }, schemaAfterFirstRefresh)

            for (index, url) in replicas.enumerated() {
                let current = try ReceiptDatabase(url: url, readOnlySnapshot: true).state()
                XCTAssertEqual(current.revision, original[index].revision)
                XCTAssertEqual(current.payload, original[index].payload)
                XCTAssertEqual(current.receiptCount, original[index].receiptCount)
            }
            XCTAssertEqual(try LocalStore.exportUsageReceipts(in: folder, from: day, through: day), before)
        }
    }

    func testIndexedExportUsesDaySeekAndCapsDenseDayUnderTightScanBudget() throws {
        try inTemporaryStore { folder in
            let url = folder.appendingPathComponent("usage.sqlite")
            let rows = Dictionary(uniqueKeysWithValues: (1...2_000).map { (key($0), row(day, amounts(1))) })
            _ = try makeDatabase(url, totals: [day: amounts(2_000)], rows: rows)

            try sqlite(url, flags: SQLITE_OPEN_READONLY) { database in
                try statement("EXPLAIN QUERY PLAN " + ReceiptDatabase.indexedReceiptExportQuery, on: database) {
                    XCTAssertEqual(sqlite3_step($0), SQLITE_ROW)
                    let plan = String(cString: try XCTUnwrap(sqlite3_column_text($0, 3)))
                    XCTAssertTrue(plan.contains("SEARCH native_receipts"), plan)
                    XCTAssertTrue(plan.contains("native_receipts_credited_day_key"), plan)
                    XCTAssertTrue(plan.contains("utc_day=?"), plan)
                    XCTAssertEqual(sqlite3_step($0), SQLITE_DONE)
                }
            }

            let reader = try ReceiptDatabase(url: url, readOnlySnapshot: true)
            let slices = try reader.readExportRows(days: [day, nextDay], maximumPerDay: 1, scanIntervals: 1)
            XCTAssertFalse(slices.scanLimited)
            XCTAssertEqual(slices.receipts[day]?.count, 1)
            XCTAssertNil(slices.receipts[nextDay])
            XCTAssertEqual(slices.limitedDays, [day])
        }
    }

    func testFutureSchemaIsNotRewrittenByExporterOrWriter() throws {
        try inTemporaryStore { folder in
            let url = folder.appendingPathComponent("usage.sqlite")
            _ = try makeDatabase(url, totals: [day: amounts(3)], rows: [key(1): row(day, amounts(3))])
            try dropExportIndex(at: url)
            try sqlite(url, flags: SQLITE_OPEN_READWRITE) {
                XCTAssertEqual(sqlite3_exec($0, "PRAGMA user_version=2", nil, nil, nil), SQLITE_OK)
            }
            let before = try Data(contentsOf: url)
            XCTAssertThrowsError(try LocalStore.exportUsageReceipts(in: folder, from: day, through: day)) {
                XCTAssertEqual($0 as? UsageReceiptExportError, .unsupportedDatabase)
            }
            XCTAssertThrowsError(try LocalStore.updateUsageDatabase(in: folder) { _, _ in })
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }

    func testLegacyScanBudgetSignalsIncompleteEvenWhenWindowContainsNoRows() throws {
        try inTemporaryStore { folder in
            let url = folder.appendingPathComponent("usage.sqlite")
            let rows = Dictionary(uniqueKeysWithValues: (1...2_000).map { (key($0), row(day, amounts(1))) })
            _ = try makeDatabase(url, totals: [day: amounts(2_000)], rows: rows)
            try dropExportIndex(at: url)
            let database = try ReceiptDatabase(url: url, readOnlySnapshot: true)
            let limited = try database.readExportRows(days: [nextDay], maximumPerDay: 1, scanIntervals: 1)
            XCTAssertTrue(limited.scanLimited)
            XCTAssertTrue(limited.receipts.isEmpty)
            let finished = try database.readExportRows(days: [nextDay], maximumPerDay: 1)
            XCTAssertFalse(finished.scanLimited)
        }
    }
    func testSharingRequiresFolderConsentAndDeduplicatesTwoStores() throws {
        try inTemporaryStore { folder in
            let a = folder.appendingPathComponent("mac-a", isDirectory: true)
            let b = folder.appendingPathComponent("mac-b", isDirectory: true)
            let shared = folder.appendingPathComponent("group", isDirectory: true)
            let other = folder.appendingPathComponent("other", isDirectory: true)
            for directory in [a, b, shared, other] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            let copied = amounts(10, output: 3, cached: 5, reasoning: 1)
            _ = try makeDatabase(a.appendingPathComponent("usage.sqlite"), revision: 4,
                                 totals: [day: amounts(25, output: 4, cached: 7, reasoning: 1)],
                                 rows: [key(11): row(day, copied), key(12): row(day, amounts(7, output: 1, cached: 2))])
            _ = try makeDatabase(b.appendingPathComponent("usage.sqlite"), revision: 7,
                                 totals: [day: amounts(30, output: 5, cached: 9, reasoning: 1)],
                                 rows: [key(11): row(day, copied), key(13): row(day, amounts(20, output: 2, cached: 4))])

            let now = try Date.ISO8601FormatStyle().parse(day + "T10:00:00Z")
            XCTAssertNil(try SharedUsageSync.synchronize(folder: shared, store: a, at: now))
            XCTAssertNil(try SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: shared))
            let consent = try SharedUsageSync.enable(folder: shared, store: a, expectedNamespaceID: nil)
            let groupID = try XCTUnwrap(SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: shared))
            XCTAssertNil(try SharedUsageSync.synchronize(folder: shared, store: b, at: now))
            XCTAssertNil(try SharedUsageSync.synchronize(folder: other, store: a, at: now))
            XCTAssertThrowsError(try SharedUsageSync.enable(folder: shared, store: b,
                                                           expectedNamespaceID: Data(repeating: 0, count: 32)))
            let joined = try SharedUsageSync.enable(folder: shared, store: b, expectedNamespaceID: groupID)
            XCTAssertEqual(consent.fingerprint, joined.fingerprint)

            XCTAssertEqual(try SharedUsageSync.synchronize(folder: shared, store: a, at: now)?.today, 21)
            let total = try XCTUnwrap(SharedUsageSync.synchronize(folder: shared, store: b, at: now))
            XCTAssertEqual([total.today, total.week, total.month], [43, 43, 43])
            XCTAssertTrue(total.hasIncompleteCoverage)

            let wire = shared.appendingPathComponent(SharedUsageDirectory.folderName)
            func files() throws -> [String: Data] {
                let urls = try FileManager.default.contentsOfDirectory(at: wire, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix("shard-") }
                return try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
            }
            let published = try files()
            XCTAssertEqual(published.count, 2)
            _ = try SharedUsageSync.synchronize(folder: shared, store: b, at: now)
            XCTAssertEqual(try files(), published)
            for bytes in published.values {
                let payload = String(decoding: bytes, as: UTF8.self)
                for number in [11, 12, 13] {
                    XCTAssertFalse(payload.contains(key(number)))
                }
            }

            let moved = folder.appendingPathComponent("offline", isDirectory: true)
            try FileManager.default.moveItem(at: shared, to: moved)
            XCTAssertThrowsError(try SharedUsageSync.disable(folder: shared, store: a))
            XCTAssertTrue(try XCTUnwrap(SharedUsageSync.load(folder: shared, store: a)).removalPending)
            try FileManager.default.moveItem(at: moved, to: shared)
            XCTAssertNil(try SharedUsageSync.synchronize(folder: shared, store: a, at: now))
            XCTAssertEqual(try files(), published)
            try SharedUsageSync.disable(folder: shared, store: a)
            XCTAssertNil(try SharedUsageSync.load(folder: shared, store: a))
            XCTAssertEqual(try files().count, 1)
            XCTAssertEqual(try SharedUsageSync.synchronize(folder: shared, store: b, at: now)?.month, 35)
        }
    }

    func testImportedRolloutCopiesKeepDeviceTotalsAndShareOneVerifiedRequest() throws {
        try inTemporaryStore { folder in
            let miniStore = folder.appendingPathComponent("mini-store", isDirectory: true)
            let notebookStore = folder.appendingPathComponent("notebook-store", isDirectory: true)
            let miniLogs = folder.appendingPathComponent("mini-logs", isDirectory: true)
            let notebookLogs = folder.appendingPathComponent("notebook-logs", isDirectory: true)
            let shared = folder.appendingPathComponent("shared", isDirectory: true)
            for directory in [miniStore, notebookStore, shared] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            for root in [miniLogs, notebookLogs] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
            }
            let fence = Date().addingTimeInterval(-60)
            let born = fence.addingTimeInterval(1)
            let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            let created = format.format(born.addingTimeInterval(1))
            let recorded = format.format(born.addingTimeInterval(2))
            let now = born.addingTimeInterval(3)
            let millis = String(format: "%012llx", UInt64(born.timeIntervalSince1970 * 1_000))
            let copied = "sessions/rollout-copied.jsonl"
            let local = "sessions/rollout-local.jsonl"
            let replay = "sessions/rollout-replay.jsonl"
            let legacy = "sessions/rollout-unattributed.jsonl"
            let privatePath = "/Private/fixture-project"
            let privatePrompt = "synthetic private prompt"

            func rollout(owner: String, response: String, input: Int, output: Int) -> String {
                let thread = "\(millis.prefix(8))-\(millis.suffix(4))-7000-8000-\(owner)"
                let header = #"{"type":"session_meta","payload":{"id":"\#(thread)","timestamp":"\#(created)","cwd":"\#(privatePath)"}}"#
                let message = #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(privatePrompt)"}]}}"#
                let receipt = #"{"type":"token_usage_record","timestamp":"\#(recorded)","payload":{"thread_id":"\#(thread)","response_id":"\#(response)","usage":{"input_tokens":\#(input),"output_tokens":\#(output)}}}"#
                return [header, message, receipt, ""].joined(separator: "\n")
            }
            let sharedRollout = rollout(owner: "000000000001", response: "fixture-copied-request", input: 10, output: 3)
            try Data(sharedRollout.utf8).write(to: miniLogs.appendingPathComponent(copied))
            try Data(sharedRollout.utf8).write(to: notebookLogs.appendingPathComponent(copied))
            try Data(rollout(owner: "000000000002", response: "fixture-mini-request", input: 7, output: 1).utf8)
                .write(to: miniLogs.appendingPathComponent(local))
            try Data(rollout(owner: "000000000003", response: "fixture-notebook-request", input: 20, output: 2).utf8)
                .write(to: notebookLogs.appendingPathComponent(local))

            func importRollouts(_ paths: [String], from root: URL, into store: URL) throws -> UsageSummary {
                try LocalStore.updateUsageDatabase(in: store, now: fence) { ledger, batch in
                    let result = try LocalStore.importChangedUsage(root: root, relativePaths: paths, ledger: &ledger,
                                                                   receiptBatch: batch)
                    XCTAssertEqual(result, RolloutDeltaResult())
                }
            }
            XCTAssertEqual(try importRollouts([copied, local], from: miniLogs, into: miniStore).all.total, 21)
            XCTAssertEqual(try importRollouts([copied, local], from: notebookLogs, into: notebookStore).all.total, 35)
            XCTAssertNil(try SharedUsageSync.synchronize(folder: shared, store: miniStore, at: now))
            _ = try SharedUsageSync.enable(folder: shared, store: miniStore, expectedNamespaceID: nil)
            let namespace = try XCTUnwrap(SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: shared))
            _ = try SharedUsageSync.enable(folder: shared, store: notebookStore, expectedNamespaceID: namespace)
            XCTAssertEqual(try SharedUsageSync.synchronize(folder: shared, store: miniStore, at: now)?.today, 21)
            let group = try XCTUnwrap(SharedUsageSync.synchronize(folder: shared, store: notebookStore, at: now))
            XCTAssertEqual([group.today, group.week, group.month], [43, 43, 43])
            XCTAssertFalse(group.hasIncompleteCoverage)

            let wire = shared.appendingPathComponent(SharedUsageDirectory.folderName)
            func shards() throws -> [String: Data] {
                let files = try FileManager.default.contentsOfDirectory(at: wire, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix("shard-") }
                return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
            }
            let published = try shards()
            XCTAssertEqual(published.count, 2)
            for bytes in published.values {
                let json = String(decoding: bytes, as: UTF8.self)
                for marker in ["fixture-copied-request", "fixture-mini-request", "fixture-notebook-request",
                               millis.prefix(8).description + "-" + millis.suffix(4).description,
                               privatePath, privatePrompt, "quota"] {
                    XCTAssertFalse(json.contains(marker), "Shared receipt includes local data: \(marker)")
                }
            }
            try Data(sharedRollout.utf8).write(to: miniLogs.appendingPathComponent(replay))
            XCTAssertEqual(try importRollouts([replay], from: miniLogs, into: miniStore).all.total, 21)
            XCTAssertEqual(try SharedUsageSync.synchronize(folder: shared, store: miniStore, at: now)?.today, 43)
            XCTAssertEqual(try shards(), published)

            let unattributed = #"{"timestamp":"\#(recorded)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5,"output_tokens":0},"last_token_usage":{"input_tokens":5,"output_tokens":0}}}}"# + "\n"
            try Data(unattributed.utf8).write(to: notebookLogs.appendingPathComponent(legacy))
            XCTAssertEqual(try importRollouts([legacy], from: notebookLogs, into: notebookStore).all.total, 40)
            let partial = try XCTUnwrap(SharedUsageSync.synchronize(folder: shared, store: notebookStore, at: now))
            XCTAssertEqual(partial.today, 43)
            XCTAssertTrue(partial.hasIncompleteCoverage)

            try SharedUsageSync.disable(folder: shared, store: notebookStore)
            XCTAssertEqual(try shards().count, 1)
            XCTAssertEqual(try SharedUsageSync.synchronize(folder: shared, store: miniStore, at: now)?.today, 21)
        }
    }
}
