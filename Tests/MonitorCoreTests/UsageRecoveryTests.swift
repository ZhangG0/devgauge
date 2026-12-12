import XCTest
@testable import MonitorCore

final class UsageRecoveryTests: XCTestCase {
    private func withDirectory(_ test: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try test(dir)
    }

    private func log(_ id: String, input: Int) -> Data {
        Data(("""
        {"type":"session_meta","payload":{"id":"\(id)"}}
        {"timestamp":"2026-12-11T23:59:59Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input),"output_tokens":1},"last_token_usage":{"input_tokens":\(input),"output_tokens":1}}}}
        """ + "\n").utf8)
    }

    func testSameNameNewSessionAndReturn() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-test.jsonl")
            var ledger = Ledger()
            for id in ["A", "B", "A", "B"] {
                try log(id, input: 9).write(to: file)
                try ledger.ingest(file)
            }
            XCTAssertEqual(ledger.summary().total, 20)
            XCTAssertEqual(ledger.conflicts, 0)
        }
    }

    func testAmbiguousTruncationAndEqualLengthRewrite() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-test.jsonl")
            var ledger = Ledger()
            for input in [100, 2, 200, 100] {
                try log("A", input: input).write(to: file)
                try ledger.ingest(file)
                XCTAssertEqual(ledger.summary().total, 101)
                XCTAssertEqual(ledger.conflicts, input == 100 ? 0 : 1)
            }
        }
    }

    func testRecoverWithoutReplayingAndKeepUTCWindow() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-test.jsonl")
            try log("private-id", input: 12).write(to: file)
            let location = dir.appendingPathComponent("usage.json")
            _ = try LocalStore.updateLedger(at: location) { try $0.ingest(file) }
            try Data("broken".utf8).write(to: location)
            let result = try LocalStore.updateLedger(at: location) { try $0.ingest(file) }
            XCTAssertTrue(result.restored)
            XCTAssertEqual(result.all.total, 13)
            XCTAssertFalse(try String(contentsOf: location).contains("private-id"))
            let ledger = try XCTUnwrap(LocalStore.load(Ledger.self, from: location))
            let now = try Date.ISO8601FormatStyle().parse("2026-12-12T00:00:00Z")
            let summary = UsageSummary(ledger, now: now)
            XCTAssertEqual(summary.daily.count, 30)
            XCTAssertEqual(Array(summary.daily.suffix(2)), [13, 0])
            XCTAssertEqual(summary.week.total, 13)
            XCTAssertEqual(summary.today.total, 0)
        }
    }

    func testDoNotOverwriteUnreadableLedgerOrUnsupportedVersion() throws {
        try withDirectory { dir in
            let location = dir.appendingPathComponent("usage.json")
            var future = Ledger()
            future.version = 3
            for bytes in [Data("broken".utf8), try JSONEncoder().encode(future), Data(#"{"version":3}"#.utf8)] {
                try bytes.write(to: location)
                XCTAssertThrowsError(try LocalStore.updateLedger(at: location) { _ in XCTFail() })
                XCTAssertEqual(try Data(contentsOf: location), bytes)
            }
        }
    }

    private func token(total: Int, last: Int, at second: Int = 0) -> String {
        #"{"timestamp":"2026-12-12T00:00:\#(String(format: "%02d", second))Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total),"output_tokens":0},"last_token_usage":{"input_tokens":\#(last),"output_tokens":0}}}}"# + "\n"
    }

    func testRenamedCopyUsesExistingCheckpointAndCanAppendAfterRestart() throws {
        try withDirectory { dir in
            let original = dir.appendingPathComponent("rollout-original.jsonl")
            let copy = dir.appendingPathComponent("rollout-renamed.jsonl")
            let bytes = log("shared-session-id", input: 9)
            try bytes.write(to: original)
            try bytes.write(to: copy)
            let location = dir.appendingPathComponent("usage.json")
            _ = try LocalStore.updateLedger(at: location) { try $0.ingest(original) }
            _ = try LocalStore.updateLedger(at: location) { try $0.ingest(copy) }
            let appended = token(total: 12, last: 3).replacingOccurrences(of: #""input_tokens":12,"output_tokens":0"#, with: #""input_tokens":12,"output_tokens":1"#)
            try (bytes + Data(appended.utf8)).write(to: copy)
            let result = try LocalStore.updateLedger(at: location) { try $0.ingest(copy) }
            XCTAssertEqual(result.all.total, 13)
            XCTAssertEqual(result.skippedRecords, 0)
            XCTAssertFalse(try String(contentsOf: location).contains("shared-session-id"))
        }
    }


    func testRevertGenerationUsesItsOwnCheckpointButRenamedCopyDoesNot() throws {
        try withDirectory { dir in
            let original = dir.appendingPathComponent("rollout-start.jsonl")
            let revert = dir.appendingPathComponent("rollout-revert.jsonl")
            let copy = dir.appendingPathComponent("rollout-revert-copy.jsonl")
            let first = #"{"type":"session_meta","payload":{"id":"thread","timestamp":"2026-12-11T23:58:00Z"}}"# + "\n"
            let second = #"{"type":"session_meta","payload":{"id":"thread","timestamp":"2026-12-11T23:59:00Z"}}"# + "\n"
            try Data((first + token(total: 9, last: 9)).utf8).write(to: original)
            let newer = Data((second + token(total: 6, last: 6)).utf8)
            try newer.write(to: revert)
            try newer.write(to: copy)
            var ledger = Ledger()
            try ledger.ingest(original)
            try ledger.ingest(revert)
            try ledger.ingest(copy)
            XCTAssertEqual(ledger.summary().total, 15)
            XCTAssertEqual(ledger.conflicts, 0)
        }
    }


    func testStreamingFilterHandlesSplitHeadersAndOversizedRecords() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-streamed.jsonl")
            let canonical = #"{"timestamp":"2026-12-12T00:00:00Z","type":"response_item","payload":{"text":""#
            let end = #""}}"# + "\n"
            // Start the next record with only eight bytes left in the first read block.
            let padding = String(repeating: "a", count: 65_536 - 8 - canonical.utf8.count - end.utf8.count)
            let event = #"{"timestamp":"2026-12-12T00:00:00Z","type":"event_msg","payload":{"type":"agent_message","text":""#
            let body = String(repeating: "b", count: 1_100_000)
            let unclassified = #"{"type":"synthetic_event","payload":{"text":""#
            let escapedMetric = token(total: 15, last: 6, at: 2)
                .replacingOccurrences(of: "token_count", with: #"token\u005fcount"#)
            let bytes = canonical + padding + end + event + body + end + unclassified + body + end
                + token(total: 9, last: 9, at: 1) + escapedMetric
            try Data(bytes.utf8).write(to: file)
            var ledger = Ledger()
            try ledger.ingest(file)
            XCTAssertEqual(ledger.summary().total, 15)
            XCTAssertEqual(ledger.skippedRecords, 1)
            try ledger.ingest(file)
            XCTAssertEqual(ledger.summary().total, 15)
            XCTAssertEqual(ledger.skippedRecords, 1)
        }
    }

    func testCounterReplayAndCompactionCannotLowerHighWaterMark() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-counter.jsonl")
            let records = token(total: 10, last: 10, at: 1)
                + token(total: 20, last: 10, at: 2)
                + #"{"timestamp":"2026-12-12T00:00:03Z","type":"compacted","payload":{"message":"synthetic ignored"}}"# + "\n"
                + token(total: 10, last: 10, at: 1)
                + token(total: 20, last: 10, at: 2)
                + token(total: 4, last: 4, at: 4)
                + token(total: 25, last: 5, at: 5)
            try Data(records.utf8).write(to: file)
            var ledger = Ledger()
            try ledger.ingest(file)
            XCTAssertEqual(ledger.summary().total, 25)
            XCTAssertEqual(ledger.skippedRecords, 2)
        }
    }

    func testTurnIDGuardsAgainstReplayedTerminalEvents() {
        var ledger = Ledger()
        var cursor = Cursor()
        func apply(_ event: String, turn: String) {
            let row = #"{"timestamp":"2026-12-12T00:00:00Z","type":"event_msg","payload":{"type":"\#(event)","turn_id":"\#(turn)","status":"completed"}}"#
            ledger.apply(Data(row.utf8), cursor: &cursor)
        }
        apply("task_started", turn: "one")
        apply("task_complete", turn: "one")
        apply("task_started", turn: "one")
        apply("task_started", turn: "two")
        apply("task_complete", turn: "one")
        XCTAssertTrue(cursor.turnOpen)
        apply("task_started", turn: "three")
        apply("task_complete", turn: "three")
        XCTAssertEqual(ledger.summary().completed, 2)
        XCTAssertEqual(ledger.summary().unknown, 1)
    }

    func testMigrationRepairsOlderBackupAndKeepsLegacyUTC() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-migration.jsonl")
            try Data(token(total: 10, last: 10).utf8).write(to: file)
            var legacy = Ledger()
            var cursor = Cursor()
            legacy.apply(Data(token(total: 6, last: 6).dropLast().utf8), cursor: &cursor)
            let location = dir.appendingPathComponent("usage.json")
            let backup = dir.appendingPathComponent("usage-backup.json")
            try LocalStore.save(legacy, to: location)
            try LocalStore.save(legacy, to: backup)

            let migrated = try LocalStore.updateLedger(at: location) { try $0.ingest(file) }
            XCTAssertEqual(migrated.all.total, 16)
            let current = try XCTUnwrap(LocalStore.load(Ledger.self, from: location))
            XCTAssertEqual(current.version, 2)
            let analysis = UsageAnalysis(current)
            XCTAssertEqual(analysis.days.values.map(\.total).reduce(0, +), 16)
            XCTAssertEqual(analysis.localDays.values.map(\.total).reduce(0, +), 10)
            XCTAssertTrue(analysis.hasLegacyUTCTotals)
            XCTAssertNotNil(analysis.localTimeZoneID)

            // A crash between backup and primary writes leaves the newer revision in the backup.
            try LocalStore.save(legacy, to: location)
            let recovered = try LocalStore.updateLedger(at: location) { try $0.ingest(file) }
            XCTAssertTrue(recovered.restored)
            XCTAssertEqual(recovered.all.total, 16)
            XCTAssertEqual(try Data(contentsOf: location), try Data(contentsOf: backup))

            // An idle import repairs a stale backup once, then touches neither file.
            try LocalStore.save(legacy, to: backup)
            _ = try LocalStore.updateLedger(at: location) { try $0.ingest(file) }
            let primaryStamp = try LocalStore.stamp(at: location)
            let backupStamp = try LocalStore.stamp(at: backup)
            _ = try LocalStore.updateLedger(at: location) { try $0.ingest(file) }
            XCTAssertEqual(try LocalStore.stamp(at: location), primaryStamp)
            XCTAssertEqual(try LocalStore.stamp(at: backup), backupStamp)
        }
    }

    func testClearRemovesBothLedgerCopiesAndLeavesRolloutAvailable() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-clear.jsonl")
            let bytes = log("synthetic", input: 9)
            try bytes.write(to: file)
            let location = dir.appendingPathComponent("usage.json")
            let backup = dir.appendingPathComponent("usage-backup.json")
            _ = try LocalStore.updateLedger(at: location) { try $0.ingest(file) }

            try LocalStore.clearUsage(in: dir)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(try LocalStore.load(Ledger.self, from: location)?.summary(), Usage())
            XCTAssertEqual(try LocalStore.load(Ledger.self, from: backup)?.summary(), Usage())

            try Data("damaged".utf8).write(to: location)
            let restored = try LocalStore.updateLedger(at: location) { _ in }
            XCTAssertTrue(restored.restored)
            XCTAssertEqual(restored.all, Usage())
        }
    }
}
