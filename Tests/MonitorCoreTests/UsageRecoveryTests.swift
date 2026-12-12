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
            future.version = 2
            for bytes in [Data("broken".utf8), try JSONEncoder().encode(future)] {
                try bytes.write(to: location)
                XCTAssertThrowsError(try LocalStore.updateLedger(at: location) { _ in XCTFail() })
                XCTAssertEqual(try Data(contentsOf: location), bytes)
            }
        }
    }
}
