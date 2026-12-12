import XCTest
@testable import MonitorCore

final class OverviewTests: XCTestCase {
    func testQuotaUsesCodexBucketAndDoesNotInventMissingLimits() throws {
        let windows = try CodexQuota.parse([
            "rateLimits": ["primary": ["usedPercent": 0]],
            "rateLimitsByLimitId": ["codex": [
                "primary": ["usedPercent": 28, "windowDurationMins": 300, "resetsAt": 1_800_000_000],
                "secondary": ["usedPercent": 100, "windowDurationMins": 10080]
            ]]
        ])
        XCTAssertEqual(windows.map(\.remaining), [72, 0])
        XCTAssertEqual(windows.first?.reset?.timeIntervalSince1970, 1_800_000_000)
        XCTAssertNil(windows.last?.reset)
        XCTAssertThrowsError(try CodexQuota.parse(["rateLimits": ["primary": NSNull()]]))
        XCTAssertThrowsError(try CodexQuota.parse(["rateLimits": ["primary": ["usedPercent": -2]]]))
    }

    func testTwoMachinesAndOutdatedSnapshots() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = try Date.ISO8601FormatStyle().parse("2026-12-12T00:01:00Z")
        var ledger = Ledger(), cursor = Cursor()
        let event = #"{"timestamp":"2026-12-12T00:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":8,"output_tokens":2},"last_token_usage":{"input_tokens":8,"output_tokens":2}}}}"#
        ledger.apply(Data(event.utf8), cursor: &cursor)
        func device(_ offset: Double) -> DeviceSnapshot {
            DeviceSnapshot(id: UUID(), date: now.addingTimeInterval(offset), usage: UsageSummary(ledger, now: now), hardware: nil, traffic: nil)
        }
        let a = device(0), b = device(-5)
        _ = try a.exchange(in: dir)
        _ = try a.exchange(in: dir)
        let results = try b.exchange(in: dir)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(DeviceSnapshot.todayTotal(results + [device(-90), device(120)], at: now), 20)
        XCTAssertNil(DeviceSnapshot.todayTotal(results, at: now.addingTimeInterval(601)))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["id", "date", "today", "week"])
    }

    func testSyncRejectsSymlinkDestination() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try fm.createSymbolicLink(at: dir.appendingPathComponent("MacMonitor-Devices"), withDestinationURL: dir)
        let snapshot = DeviceSnapshot(id: UUID(), usage: nil, hardware: nil, traffic: nil)
        XCTAssertThrowsError(try snapshot.exchange(in: dir))
    }
}
