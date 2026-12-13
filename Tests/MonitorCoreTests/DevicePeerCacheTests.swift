import Foundation
import XCTest
@testable import MonitorCore

final class DevicePeerCacheTests: XCTestCase {
    func testUnavailableFolderAndOlderCloudCopiesReadAsLastKnown() {
        let folder = FileManager.default.temporaryDirectory
        let own = UUID()
        let peer = UUID()
        let now = Date()
        func snapshot(_ id: UUID, _ offset: TimeInterval) -> DeviceSnapshot {
            DeviceSnapshot(id: id, date: now.addingTimeInterval(offset), usage: nil, hardware: nil,
                           traffic: nil, codexCollection: .ready)
        }

        var cache = DevicePeerCache(folder: folder)
        let initial = cache.reconcile([snapshot(own, 0), snapshot(peer, -10)], ownID: own, at: now)
        XCTAssertEqual(initial.map(\.id), [own, peer])
        XCTAssertEqual(initial.map(\.lastKnown), [false, false])

        let disconnected = cache.reconcile(nil, ownID: own, at: now)
        XCTAssertEqual(disconnected.map(\.id), [peer])
        XCTAssertTrue(disconnected[0].lastKnown)

        let outOfOrder = cache.reconcile([snapshot(peer, -30)], ownID: own, at: now)
        XCTAssertEqual(outOfOrder[0].snapshot.date, now.addingTimeInterval(-10))
        XCTAssertTrue(outOfOrder[0].lastKnown)
        let recovered = cache.reconcile([snapshot(peer, -5)], ownID: own, at: now)
        XCTAssertFalse(recovered[0].lastKnown)
        XCTAssertEqual(recovered[0].snapshot.codexCollection, .ready)
    }

    func testCacheSurvivesRestartAndDoesNotBleedIntoAnotherFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("group-one")
        let other = root.appendingPathComponent("group-two")
        let file = root.appendingPathComponent("local-cache.json")
        let own = UUID()
        let peer = DeviceSnapshot(id: UUID(), usage: nil, hardware: nil, traffic: nil)
        var cache = DevicePeerCache(folder: folder)
        _ = cache.reconcile([peer], ownID: own)
        try LocalStore.save(cache, to: file)

        var restored = try DevicePeerCache.load(for: folder, at: file)
        XCTAssertEqual(restored.reconcile([], ownID: own).map(\.id), [peer.id])
        restored.remove(peer.id)
        XCTAssertTrue(restored.reconcile(nil, ownID: own).isEmpty)

        var unrelated = try DevicePeerCache.load(for: other, at: file)
        XCTAssertTrue(unrelated.reconcile(nil, ownID: own).isEmpty)
        try DevicePeerCache.clear(at: file)
        var cleared = try DevicePeerCache.load(for: folder, at: file)
        XCTAssertTrue(cleared.reconcile(nil, ownID: own).isEmpty)
    }

    func testOldSnapshotsRemainVisibleWhilePresentAndExpireWhenMissing() {
        let now = Date()
        let folder = FileManager.default.temporaryDirectory
        let old = DeviceSnapshot(id: UUID(), date: now.addingTimeInterval(-8 * 86_400),
                                 usage: nil, hardware: nil, traffic: nil)
        let own = UUID()
        var cache = DevicePeerCache(folder: folder)

        XCTAssertEqual(cache.reconcile([old], ownID: own, at: now).first?.snapshot.status(at: now), .offline)
        XCTAssertTrue(cache.reconcile([], ownID: own, at: now).isEmpty)
    }
}
