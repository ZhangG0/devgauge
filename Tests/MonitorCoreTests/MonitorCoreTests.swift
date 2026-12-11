import XCTest
@testable import MonitorCore
final class MonitorCoreTests: XCTestCase {
    func testIncrementalAndRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("rollout-test.jsonl")
        func token(_ input: Int, _ output: Int, _ lastInput: Int, _ lastOutput: Int) -> String {
            """
            {"timestamp":"2026-01-01T12:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input),"output_tokens":\(output)},"last_token_usage":{"input_tokens":\(lastInput),"output_tokens":\(lastOutput)}}}}
            """ + "\n"
        }
        let a = token(10, 5, 10, 5), b = token(17, 8, 7, 3)
        try Data((a + a + String(b.dropLast())).utf8).write(to: file)
        var ledger = Ledger(); try ledger.ingest(file); XCTAssertEqual(ledger.summary().total, 15)
        let state = dir.appendingPathComponent("usage.json"); try LocalStore.save(ledger, to: state)
        ledger = try XCTUnwrap(LocalStore.load(Ledger.self, from: state))
        let h = try FileHandle(forWritingTo: file); try h.seekToEnd(); try h.write(contentsOf: Data("\n".utf8)); try h.close()
        try ledger.ingest(file); try ledger.ingest(file); XCTAssertEqual(ledger.summary().total, 25)
        let archive = dir.appendingPathComponent("archive"); try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let moved = archive.appendingPathComponent(file.lastPathComponent); try FileManager.default.moveItem(at: file, to: moved); try ledger.ingest(moved); XCTAssertEqual(ledger.summary().total, 25)
    }
    func testNetworkUnitsAndRetention() throws {
        let now = Date(); let data = Data("{\"dl_throughput\":100000000,\"ul_throughput\":20000000,\"base_rtt\":15}".utf8)
        let current = try NetworkResult(data: data, date: now), expired = try NetworkResult(data: data, date: now.addingTimeInterval(-8*86400))
        XCTAssertEqual(current.downloadMbps, 100); XCTAssertEqual(current.uploadMbps, 20); XCTAssertEqual(current.idleMs, 15); XCTAssertEqual(NetworkResult.retained([current,expired], now: now).count, 1)
    }
    func testNoInventedSuccessAndFork() throws {
        var ledger = Ledger(), cursor = Cursor()
        let start = "{\"timestamp\":\"2026-01-01T12:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}"
        let end = start.replacingOccurrences(of: "task_started", with: "task_complete")
        ledger.apply(Data(start.utf8), cursor: &cursor); ledger.apply(Data(end.utf8), cursor: &cursor)
        XCTAssertNil(ledger.summary().completionRate); XCTAssertEqual(ledger.summary().unknown, 1)
        ledger.apply(Data("{\"type\":\"session_meta\",\"payload\":{\"forked_from_id\":\"synthetic\"}}".utf8), cursor: &cursor)
        XCTAssertTrue(cursor.forked)
    }
    func testLegacyTurnOutcomesAndCompactRecordFilter() {
        var ledger = Ledger()
        var cursor = Cursor()
        func event(_ payload: String) {
            ledger.apply(Data(#"{"timestamp":"2026-01-01T23:58:06.123Z","type":"event_msg","payload":"#.utf8) + Data(payload.utf8) + Data("}".utf8), cursor: &cursor)
        }
        event(#"{"type":"task_started"}"#)
        event(#"{"type":"agent_message","message":"synthetic ignored"}"#)
        event(#"{"type":"task_complete","last_agent_message":"synthetic final answer"}"#)
        event(#"{"type":"task_started"}"#)
        event(#"{"type":"error","will_retry":false}"#)
        event(#"{"type":"turn_aborted"}"#)
        let result = ledger.summary()
        XCTAssertEqual(result.completed, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.completionRate, 0.5)
    }

    func testFailedNetworkTransferIsNotZeroMbps() throws {
        let data = Data(#"{"dl_throughput":12000000,"ul_throughput":0,"base_rtt":23.5,"status_code":"413"}"#.utf8)
        let result = try NetworkResult(data: data)
        XCTAssertEqual(result.downloadMbps, 12)
        XCTAssertNil(result.uploadMbps)
        XCTAssertEqual(result.idleMs, 23.5)
    }

}
