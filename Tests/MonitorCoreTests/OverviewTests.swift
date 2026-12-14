import XCTest
@testable import MonitorCore

final class OverviewTests: XCTestCase {
    func testAutomaticCodexTestWaitsForCooldownAndFreshQuota() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let hourAgo = now.addingTimeInterval(-3_600)
        let recent = now.addingTimeInterval(-3_599)
        func quota(used: Int = 50, fetched: Date, reset: Date) throws -> SubscriptionQuota {
            try CodexQuota.parse(["rateLimits": ["primary": [
                "usedPercent": used, "resetsAt": Int(reset.timeIntervalSince1970)
            ]]], now: fetched)
        }
        let future = now.addingTimeInterval(10_000)
        let fresh = try quota(fetched: now, reset: future)
        XCTAssertTrue(CodexBenchmark.shouldRunAutomatically(now: now, latestSample: hourAgo, lastAttempt: hourAgo, quota: fresh))
        XCTAssertEqual(CodexBenchmark.automaticDelay(now: now, latestSample: hourAgo, lastAttempt: recent), 1)
        XCTAssertEqual(CodexBenchmark.automaticDelay(now: now, latestSample: recent, lastAttempt: hourAgo), 1)
        XCTAssertEqual(CodexBenchmark.automaticDelay(now: now, latestSample: hourAgo, lastAttempt: hourAgo), 0)
        XCTAssertFalse(CodexBenchmark.shouldRunAutomatically(now: now, latestSample: recent, lastAttempt: nil, quota: fresh))
        XCTAssertFalse(CodexBenchmark.shouldRunAutomatically(now: now, latestSample: nil, lastAttempt: recent, quota: fresh))
        for blockedQuota in [
            nil,
            try quota(used: 90, fetched: now, reset: future),
            try quota(fetched: now, reset: now),
            try quota(fetched: now.addingTimeInterval(-61), reset: future)
        ] {
            XCTAssertFalse(CodexBenchmark.shouldRunAutomatically(now: now, latestSample: nil, lastAttempt: nil, quota: blockedQuota))
        }
    }

    func testHardwareStatusRequiresSustainedCPULoadAndUsesPressureAndFreeSpace() {
        var load = SustainedHardwareLoad()
        load.record(0.98, at: 0)
        load.record(0.60, at: 1)
        XCTAssertEqual(load.status, .normal)
        load.record(0.98, at: 2)
        load.record(0.91, at: 4)
        load.record(0.98, at: 7)
        XCTAssertEqual(load.status, .elevated)
        load.record(0.98, at: 12)
        XCTAssertEqual(load.status, .critical)
        load.record(nil, at: 13)
        XCTAssertEqual(load.status, .unavailable)
        XCTAssertEqual(HardwareStatus.memory(pressure: 0), .normal)
        XCTAssertEqual(HardwareStatus.memory(pressure: 2), .critical)
        XCTAssertEqual(HardwareStatus.disk(free: 0.10), .elevated)
        XCTAssertEqual(HardwareStatus.disk(free: 0.05), .critical)
    }

    func testQuotaUsesDynamicBucketsAndDoesNotInventMissingLimits() throws {
        let quota = try CodexQuota.parse([
            "rateLimits": ["primary": ["usedPercent": 0]],
            "rateLimitsByLimitId": ["codex": [
                "primary": ["usedPercent": 28, "windowDurationMins": 300, "resetsAt": 1_800_000_000],
                "secondary": ["usedPercent": 100, "windowDurationMins": 10080]
            ], "model-family": ["limitName": "Model family", "primary": ["usedPercent": 12.5]]]
        ], accountPlan: "pro")
        XCTAssertEqual(quota.plan, "pro")
        XCTAssertEqual(quota.buckets.map(\.id), ["codex", "model-family"])
        XCTAssertEqual(quota.buckets.last?.windows.first?.remaining, 87.5)
        let windows = try XCTUnwrap(quota.buckets.first?.windows)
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
        XCTAssertEqual(results.compactMap(\.today), [10, 10])
        XCTAssertEqual(a.status(at: now), .current)
        XCTAssertEqual(a.status(at: now.addingTimeInterval(601)), .stale)
        XCTAssertEqual(a.status(at: now.addingTimeInterval(1801)), .offline)
        XCTAssertEqual(device(120).status(at: now), .stale)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["id", "date", "today", "week"])
    }

    func testSharesOnlySelectedFieldsAndCanRemoveTheWriter() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = DeviceSnapshot(id: UUID(), usage: nil, hardware: nil, traffic: nil,
                               name: "Desk", deviceType: "Mac mini", month: 17, collecting: false)
        let b = DeviceSnapshot(id: UUID(), usage: nil, hardware: nil, traffic: nil)
        _ = try a.exchange(in: directory)
        XCTAssertEqual(try b.exchange(in: directory).first(where: { $0.id == a.id })?.displayName, "Desk")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "date", "name", "deviceType", "month", "collecting"])
        try DeviceSnapshot.removeSnapshot(of: a.id, in: directory)
        XCTAssertEqual(try b.exchange(in: directory).map(\.id), [b.id])
    }

    func testExchangeSelectsTheNewestValidCopyAndRemovesOnlyTheRequestedDevice() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }

        let now = Date()
        let writer = DeviceSnapshot(id: UUID(), date: now.addingTimeInterval(-60), usage: nil, hardware: nil,
                                    traffic: nil, name: "Original")
        let reader = DeviceSnapshot(id: UUID(), date: now, usage: nil, hardware: nil, traffic: nil)
        _ = try writer.exchange(in: directory)
        let base = directory.appendingPathComponent("MacMonitor-Devices")
        let newer = DeviceSnapshot(id: writer.id, date: now.addingTimeInterval(-30), usage: nil, hardware: nil,
                                   traffic: nil, name: "Renamed")
        let copy = base.appendingPathComponent(writer.id.uuidString + " (conflicted copy).json")
        try LocalStore.save(newer, to: copy)
        let future = DeviceSnapshot(id: writer.id, date: now.addingTimeInterval(10000), usage: nil, hardware: nil,
                                    traffic: nil, name: "Invalid future clock")
        try LocalStore.save(future, to: base.appendingPathComponent(writer.id.uuidString + " (future).json"))
        let unrelated = base.appendingPathComponent(writer.id.uuidString + " (unrelated).json")
        try LocalStore.save(reader, to: unrelated)

        let results = try reader.exchange(in: directory)
        XCTAssertEqual(results.map(\.id), [reader.id, writer.id])
        XCTAssertEqual(results.last?.displayName, "Renamed")
        try DeviceSnapshot.removeSnapshot(of: writer.id, in: directory)
        XCTAssertFalse(manager.fileExists(atPath: copy.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
        XCTAssertEqual(try reader.exchange(in: directory).map(\.id), [reader.id])
    }

    func testRemoveCannotDeleteADirectoryAtASnapshotName() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = UUID()
        let unrelated = directory.appendingPathComponent("MacMonitor-Devices").appendingPathComponent(id.uuidString + ".json")
        try manager.createDirectory(at: unrelated, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let marker = unrelated.appendingPathComponent("unrelated.txt")
        try Data("test".utf8).write(to: marker)
        XCTAssertThrowsError(try DeviceSnapshot.removeSnapshot(of: id, in: directory))
        XCTAssertTrue(manager.fileExists(atPath: marker.path))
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
