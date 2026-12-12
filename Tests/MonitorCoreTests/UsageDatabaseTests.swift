import SQLite3
import XCTest
@testable import MonitorCore

final class UsageDatabaseTests: XCTestCase {
    private func inTemporaryStore(_ action: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try action(folder)
    }

    private enum Interruption: Error { case cancelled }

    private func instant(_ second: Int) throws -> Date {
        try Date.ISO8601FormatStyle().parse(stamp(second))
    }

    private func stamp(_ second: Int) -> String {
        String(format: "2026-12-12T00:00:%02dZ", second)
    }

    private func thread(born second: Int) throws -> String {
        let milliseconds = UInt64(try instant(second).timeIntervalSince1970 * 1_000)
        let hex = String(format: "%012llx", milliseconds)
        return "\(hex.prefix(8))-\(hex.suffix(4))-7000-8000-000000000001"
    }

    private func header(_ id: String, at second: Int = 7) -> String {
        #"{"type":"session_meta","payload":{"id":"\#(id)","timestamp":"\#(stamp(second))"}}"# + "\n"
    }

    private func receipt(_ owner: String, _ response: String, _ input: Int, at second: Int = 8) -> String {
        #"{"timestamp":"\#(stamp(second))","type":"token_usage_record","payload":{"thread_id":"\#(owner)","response_id":"\#(response)","usage":{"input_tokens":\#(input),"output_tokens":1,"cached_input_tokens":0,"reasoning_output_tokens":0}}}"# + "\n"
    }

    private func cumulative(_ input: Int) -> String {
        #"{"timestamp":"2026-12-12T00:00:08Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(input),"output_tokens":0},"last_token_usage":{"input_tokens":\#(input),"output_tokens":0}}}}"# + "\n"
    }

    private func importFile(_ url: URL, in folder: URL) throws -> UsageSummary {
        let seen = try instant(55)
        return try LocalStore.updateUsageDatabase(in: folder, now: instant(5)) { ledger, batch in
            try ledger.ingest(url, seenAt: seen, receiptBatch: batch)
        }
    }

    private func sqlite<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let connection = try XCTUnwrap(pointer)
        defer { sqlite3_close(connection) }
        return try body(connection)
    }

    private func receiptStats(_ url: URL) throws -> (count: Int64, nativeCredits: Int64, input: Int64, day: String?) {
        try sqlite(url) { connection in
            var pointer: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(connection,
                "SELECT count(*), count(input), coalesce(sum(input),0), max(utc_day) FROM native_receipts",
                -1, &pointer, nil), SQLITE_OK)
            let statement = try XCTUnwrap(pointer)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1),
                    sqlite3_column_int64(statement, 2), sqlite3_column_text(statement, 3).map { String(cString: $0) })
        }
    }

    func testAbortedImportRollsBackReceiptsAndCheckpointsTogether() throws {
        try inTemporaryStore { folder in
            let file = folder.appendingPathComponent("rollout-aborted.jsonl")
            let owner = try thread(born: 6)
            try Data((header(owner) + receipt(owner, "resp-retry", 6)).utf8).write(to: file)
            XCTAssertThrowsError(try LocalStore.updateUsageDatabase(in: folder, now: instant(5)) { ledger, batch in
                try ledger.ingest(file, seenAt: instant(55), receiptBatch: batch)
                throw Interruption.cancelled
            })
            for name in ["usage.sqlite", "usage-backup.sqlite"] {
                XCTAssertEqual(try receiptStats(folder.appendingPathComponent(name)).count, 0)
            }
            XCTAssertEqual(try importFile(file, in: folder).all.total, 7)
            XCTAssertEqual(try importFile(file, in: folder).all.total, 7)
            for name in ["usage.sqlite", "usage-backup.sqlite"] {
                let stats = try receiptStats(folder.appendingPathComponent(name))
                XCTAssertEqual(stats.count, 1)
                XCTAssertEqual(stats.nativeCredits, 1)
                XCTAssertEqual(stats.input, 6)
                XCTAssertEqual(stats.day, "2026-12-12")
            }
        }
    }

    func testNewerMirrorRecoversReceiptsAndCursorWithoutReplay() throws {
        try inTemporaryStore { folder in
            let file = folder.appendingPathComponent("rollout-mirror.jsonl")
            let primary = folder.appendingPathComponent("usage.sqlite")
            let mirror = folder.appendingPathComponent("usage-backup.sqlite")
            let owner = try thread(born: 6)
            let prefix = header(owner) + receipt(owner, "resp-old", 3)
            try Data(prefix.utf8).write(to: file)
            XCTAssertEqual(try importFile(file, in: folder).all.total, 4)
            let oldPrimary = try Data(contentsOf: primary)
            try Data((prefix + receipt(owner, "resp-new", 4, at: 9)).utf8).write(to: file)
            XCTAssertEqual(try importFile(file, in: folder).all.total, 9)

            // Mirrors the durable state when the process stops after the mirror's COMMIT.
            try oldPrimary.write(to: primary, options: .atomic)
            let recoveredNewer = try importFile(file, in: folder)
            XCTAssertTrue(recoveredNewer.restored)
            XCTAssertEqual(recoveredNewer.all.total, 9)
            XCTAssertEqual(try receiptStats(primary).count, 2)
            XCTAssertEqual(try receiptStats(mirror).count, 2)

            try Data("invalid sqlite".utf8).write(to: primary)
            let recoveredCorrupt = try importFile(file, in: folder)
            XCTAssertTrue(recoveredCorrupt.restored)
            XCTAssertEqual(recoveredCorrupt.all.total, 9)
            XCTAssertEqual(try receiptStats(primary).count, 2)

            try FileManager.default.removeItem(at: primary)
            let recoveredMissing = try importFile(file, in: folder)
            XCTAssertTrue(recoveredMissing.restored)
            XCTAssertEqual(recoveredMissing.all.total, 9)
            XCTAssertEqual(try receiptStats(primary).count, 2)
            XCTAssertFalse(try importFile(file, in: folder).restored)
        }
    }

    func testSQLiteMigrationPreservesV2DaysAndDoesNotRewriteRollbackJSON() throws {
        try inTemporaryStore { folder in
            let file = folder.appendingPathComponent("rollout-old.jsonl")
            let primary = folder.appendingPathComponent("usage.json")
            let mirror = folder.appendingPathComponent("usage-backup.json")
            let id = try thread(born: 1)
            try Data((header(id) + cumulative(29)).utf8).write(to: file)
            var old = Ledger()
            old.version = 2
            try old.ingest(file)
            try LocalStore.save(old, to: primary)
            try LocalStore.save(old, to: mirror)
            let original = try Data(contentsOf: primary)
            let summary = try importFile(file, in: folder)
            XCTAssertEqual(summary.all, old.summary())
            XCTAssertEqual(try Data(contentsOf: primary), original)
            XCTAssertEqual(try Data(contentsOf: mirror), original)
            let database = try ReceiptDatabase(url: folder.appendingPathComponent("usage.sqlite"))
            let current = try JSONDecoder().decode(Ledger.self, from: database.state().payload)
            XCTAssertEqual(current.version, 4)
            XCTAssertEqual(current.days, old.days)
        }
    }

    func testV3FingerprintsMigrateWithoutInventingProvenance() throws {
        try inTemporaryStore { folder in
            let file = folder.appendingPathComponent("rollout-v3.jsonl")
            let json = folder.appendingPathComponent("usage.json")
            let id = try thread(born: 6)
            let first = receipt(id, "resp-v3", 11)
            let prefix = header(id) + first
            try Data(prefix.utf8).write(to: file)
            _ = try LocalStore.updateLedger(at: json, now: instant(5)) { ledger in
                try ledger.ingest(file, seenAt: instant(55))
            }

            try Data((prefix + first + receipt(id, "resp-v4", 6, at: 10)).utf8).write(to: file)
            XCTAssertEqual(try importFile(file, in: folder).all.total, 19)
            let stats = try receiptStats(folder.appendingPathComponent("usage.sqlite"))
            XCTAssertEqual(stats.count, 2)
            XCTAssertEqual(stats.nativeCredits, 1)
            XCTAssertEqual(stats.input, 6)
            XCTAssertEqual(stats.day, "2026-12-12")
        }
    }

    func testFutureSchemaIsNotReplacedWithOlderMirror() throws {
        try inTemporaryStore { folder in
            _ = try LocalStore.updateUsageDatabase(in: folder) { _, _ in }
            let primary = folder.appendingPathComponent("usage.sqlite")
            let mirror = folder.appendingPathComponent("usage-backup.sqlite")
            try sqlite(primary) { connection in
                XCTAssertEqual(sqlite3_exec(connection, "PRAGMA user_version=99", nil, nil, nil), SQLITE_OK)
            }
            let bytes = try Data(contentsOf: mirror)
            XCTAssertThrowsError(try LocalStore.updateUsageDatabase(in: folder) { _, _ in XCTFail() }) {
                guard case ReceiptDatabaseError.unsupportedSchema = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(try Data(contentsOf: mirror), bytes)
        }
    }

    func testMoreThanOldReceiptCeilingRemainExactlyAttributed() throws {
        try inTemporaryStore { folder in
            let count = 65_540
            let file = folder.appendingPathComponent("rollout-large.jsonl")
            let id = try thread(born: 6)
            var records = header(id)
            for i in 0..<count { records += receipt(id, "resp-volume-\(i)", 1) }
            records += receipt(id, "resp-volume-0", 1, at: 9)
            try Data(records.utf8).write(to: file)
            let summary = try importFile(file, in: folder)
            XCTAssertEqual(summary.all.input, Int64(count))
            XCTAssertEqual(summary.all.output, Int64(count))
            XCTAssertNil(summary.nativeIssues)
            XCTAssertEqual(try importFile(file, in: folder).all, summary.all)
            for name in ["usage.sqlite", "usage-backup.sqlite"] {
                let stats = try receiptStats(folder.appendingPathComponent(name))
                XCTAssertEqual(stats.count, Int64(count))
                XCTAssertEqual(stats.nativeCredits, Int64(count))
            }
        }
    }

    func testEstablishedStoreCannotFallBackToJSONAfterBothDatabasesDisappear() throws {
        try inTemporaryStore { folder in
            let oldURL = folder.appendingPathComponent("usage.json")
            var old = Ledger()
            old.version = 2
            try LocalStore.save(old, to: oldURL)
            let oldBytes = try Data(contentsOf: oldURL)
            let file = folder.appendingPathComponent("rollout-established.jsonl")
            let id = try thread(born: 6)
            try Data((header(id) + receipt(id, "resp-established", 10)).utf8).write(to: file)
            XCTAssertEqual(try importFile(file, in: folder).all.total, 11)
            let marker = folder.appendingPathComponent("usage.sqlite-established")
            XCTAssertFalse(try Data(contentsOf: marker).isEmpty)
            let permissions = try FileManager.default.attributesOfItem(atPath: marker.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o600)

            let databases = ["usage.sqlite", "usage-backup.sqlite"].map { folder.appendingPathComponent($0) }
            for database in databases { try FileManager.default.removeItem(at: database) }
            XCTAssertThrowsError(try importFile(file, in: folder)) {
                guard case ReceiptDatabaseError.damaged = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertTrue(databases.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
        }
    }

    func testReceiptLossRepairsOneReplicaAndFailsClosedWhenBothLoseRows() throws {
        try inTemporaryStore { folder in
            let file = folder.appendingPathComponent("rollout-receipts.jsonl")
            let id = try thread(born: 6)
            try Data((header(id) + receipt(id, "resp-lost-receipt", 20)).utf8).write(to: file)
            XCTAssertEqual(try importFile(file, in: folder).all.total, 21)
            let primary = folder.appendingPathComponent("usage.sqlite")
            let mirror = folder.appendingPathComponent("usage-backup.sqlite")
            func erase(_ url: URL) throws {
                try sqlite(url) { connection in
                    XCTAssertEqual(sqlite3_exec(connection, "DELETE FROM native_receipts", nil, nil, nil), SQLITE_OK)
                }
            }

            try erase(primary)
            XCTAssertEqual(try receiptStats(primary).count, 0)
            let repaired = try importFile(file, in: folder)
            XCTAssertTrue(repaired.restored)
            XCTAssertEqual(repaired.all.total, 21)
            XCTAssertEqual(try receiptStats(primary).count, 1)

            try erase(primary)
            try erase(mirror)
            XCTAssertThrowsError(try importFile(file, in: folder)) {
                guard case ReceiptDatabaseError.damaged = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(try receiptStats(primary).count, 0)
            XCTAssertEqual(try receiptStats(mirror).count, 0)
        }
    }
}
