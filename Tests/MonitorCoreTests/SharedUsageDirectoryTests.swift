import Foundation
import XCTest
@testable import MonitorCore

final class SharedUsageDirectoryTests: XCTestCase {
    func testOverlapAcrossDevicesAndDaysAndUnchangedBytes() throws {
        let root = try folder()
        let firstID = UUID()
        let first = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: firstID)
        let second = try SharedUsageDirectory.join(inApprovedFolder: root, installationID: UUID(),
                                                   expectedNamespaceID: first.group.namespaceID)
        let day = try SharedUsageDay("2026-12-12")
        let next = try SharedUsageDay("2026-12-13")
        let one = try receipt(1, day, first)
        let copied = try receipt(2, day, first)
        let three = try receipt(3, day, second)
        let later = try receipt(4, next, first)

        XCTAssertEqual(try second.write(utcDay: day, revision: 7, receipts: [copied, three], coverage: .unknownHistory), .replaced)
        XCTAssertEqual(try first.write(utcDay: next, revision: 1, receipts: [later], coverage: .receiptsOnly), .replaced)
        XCTAssertEqual(try first.write(utcDay: day, revision: 2, receipts: [one, copied], coverage: .receiptsOnly), .replaced)
        let snapshot = try first.read()
        let original = shardURL(root, firstID, day)
        let originalBytes = try Data(contentsOf: original)
        let originalDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: original.path)
        XCTAssertEqual(try first.write(utcDay: day, revision: 2, receipts: [copied, one, copied], coverage: .receiptsOnly), .unchanged)
        XCTAssertEqual(try first.write(utcDay: day, revision: 45, receipts: [copied, one], coverage: .receiptsOnly), .unchanged)
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        let date = try FileManager.default.attributesOfItem(atPath: original.path)[.modificationDate] as? Date
        XCTAssertEqual(date, originalDate)
        let firstShard = SharedUsageShardID(installationID: firstID, utcDay: day)
        XCTAssertEqual(try first.read().stamps[firstShard]?.revision, 2)
        XCTAssertEqual(snapshot.stamps.count, 3)
        XCTAssertEqual(snapshot.reconciliation.acceptedReceiptCount, 4)
        XCTAssertEqual(snapshot.reconciliation.verifiedTotalsByDay[day]?.total, 18)
        XCTAssertEqual(snapshot.reconciliation.verifiedTotalsByDay[next]?.total, 6)
        XCTAssertEqual(snapshot.reconciliation.coverage, .unknownHistory)
        XCTAssertFalse(String(decoding: originalBytes, as: UTF8.self).contains(Data(repeating: 1, count: 32).base64EncodedString()))
        XCTAssertEqual(try first.write(utcDay: day, revision: 45, receipts: [one, copied], coverage: .unknownHistory), .replaced)
        XCTAssertEqual(try first.read().stamps[firstShard]?.revision, 45)
    }

    func testOlderAndForkedRevisionsFailAgainstObservedStamps() throws {
        let root = try folder()
        let id = UUID()
        let transport = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: id)
        let day = try SharedUsageDay("2026-12-12")
        let one = try receipt(1, day, transport)
        let two = try receipt(2, day, transport)
        try transport.write(utcDay: day, revision: 1, receipts: [one], coverage: .receiptsOnly)
        let url = shardURL(root, id, day)
        let older = try Data(contentsOf: url)
        try transport.write(utcDay: day, revision: 2, receipts: [one, two], coverage: .receiptsOnly)
        let current = try transport.read()
        let newer = try Data(contentsOf: url)

        XCTAssertThrowsError(try transport.write(utcDay: day, revision: 1, receipts: [one], coverage: .receiptsOnly)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .staleRevision)
        }
        XCTAssertThrowsError(try transport.write(utcDay: day, revision: 2, receipts: [two], coverage: .receiptsOnly)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .conflictingRevision)
        }
        try older.write(to: url)
        XCTAssertThrowsError(try transport.read(previous: current.stamps)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .staleRevision)
        }
        try transport.write(utcDay: day, revision: 2, receipts: [two], coverage: .receiptsOnly)
        XCTAssertThrowsError(try transport.read(previous: current.stamps)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .conflictingRevision)
        }
        try newer.write(to: url)
        XCTAssertEqual(try transport.read(previous: current.stamps).reconciliation, current.reconciliation)
    }

    func testExclusiveManifestAndCloudConflictNeverMixNamespaces() throws {
        let root = try folder()
        let otherRoot = try folder()
        let id = UUID()
        let first = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: id)
        let other = try SharedUsageDirectory.create(inApprovedFolder: otherRoot, installationID: id)
        let manifest = storage(root).appendingPathComponent("namespace.json")
        let original = try Data(contentsOf: manifest)
        let mode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: manifest.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue, 0o600)
        XCTAssertNotEqual(first.group.namespaceID, other.group.namespaceID)
        XCTAssertThrowsError(try SharedUsageDirectory.create(inApprovedFolder: root, installationID: UUID())) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .alreadyConfigured)
        }
        XCTAssertEqual(try Data(contentsOf: manifest), original)
        XCTAssertThrowsError(try SharedUsageDirectory.join(inApprovedFolder: root, installationID: id,
                                                           expectedNamespaceID: other.group.namespaceID)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceMismatch)
        }
        let conflict = storage(root).appendingPathComponent("namespace (iCloud conflict).json")
        let donor = storage(otherRoot).appendingPathComponent("namespace.json")
        try FileManager.default.copyItem(at: donor, to: conflict)
        XCTAssertThrowsError(try first.read()) { XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceConflict) }
        XCTAssertThrowsError(try first.removeLocalShards()) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceConflict)
        }
        XCTAssertEqual(try Data(contentsOf: manifest), original)
    }

    func testDiscoveryDoesNotCreateOrJoinAndApprovalPinsTheObservedNamespace() throws {
        let root = try folder()
        XCTAssertNil(try SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage(root).path))
        let transport = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: UUID())
        let manifest = storage(root).appendingPathComponent("namespace.json")
        let original = try Data(contentsOf: manifest)
        let contents = try FileManager.default.contentsOfDirectory(atPath: storage(root).path)
        let approved = try XCTUnwrap(try SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: root))
        XCTAssertEqual(approved, transport.group.namespaceID)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage(root).path), contents)
        XCTAssertEqual(try Data(contentsOf: manifest), original)

        let otherRoot = try folder()
        let other = try SharedUsageDirectory.create(inApprovedFolder: otherRoot, installationID: UUID())
        let otherManifest = storage(otherRoot).appendingPathComponent("namespace.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: otherManifest)
        XCTAssertThrowsError(try SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: root))
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.copyItem(at: otherManifest, to: manifest)
        XCTAssertEqual(try SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: root), other.group.namespaceID)
        XCTAssertThrowsError(try SharedUsageDirectory.join(inApprovedFolder: root, installationID: UUID(),
                                                           expectedNamespaceID: approved)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceMismatch)
        }
        XCTAssertThrowsError(try transport.removeLocalShards()) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceMismatch)
        }
        XCTAssertEqual(try Data(contentsOf: manifest), try Data(contentsOf: otherManifest))
    }

    func testForeignShardTamperedBodyAndOversizedFilesFailClosed() throws {
        let root = try folder()
        let otherRoot = try folder()
        let id = UUID()
        let first = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: id)
        let other = try SharedUsageDirectory.create(inApprovedFolder: otherRoot, installationID: id)
        let day = try SharedUsageDay("2026-12-12")
        let own = try receipt(1, day, first)
        let foreign = try receipt(1, day, other)
        let target = shardURL(root, id, day)
        try other.write(utcDay: day, revision: 1, receipts: [foreign], coverage: .receiptsOnly)
        try FileManager.default.copyItem(at: shardURL(otherRoot, id, day), to: target)
        XCTAssertThrowsError(try first.read()) { XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceMismatch) }
        XCTAssertThrowsError(try first.write(utcDay: day, revision: 2, receipts: [own], coverage: .receiptsOnly)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceMismatch)
        }
        try FileManager.default.removeItem(at: target)
        try first.write(utcDay: day, revision: 1, receipts: [own], coverage: .receiptsOnly)
        var envelope = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])
        var body = try XCTUnwrap(envelope["body"] as? [String: Any])
        body["coverage"] = "unknownHistory"
        envelope["body"] = body
        try JSONSerialization.data(withJSONObject: envelope).write(to: target)
        XCTAssertThrowsError(try first.read()) { XCTAssertEqual($0 as? SharedUsageDirectoryError, .invalidShard) }
        try Data(repeating: 0, count: SharedUsageDirectory.maxShardBytes + 1).write(to: target)
        XCTAssertThrowsError(try first.read()) { XCTAssertEqual($0 as? SharedUsageDirectoryError, .limitExceeded) }
        XCTAssertThrowsError(try first.write(utcDay: day, revision: 2,
            receipts: Array(repeating: own, count: SharedUsageDirectory.maxReceiptsPerShard + 1), coverage: .receiptsOnly)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .limitExceeded)
        }
    }

    func testCleanupOnlyRemovesAuthenticatedOwnedShardsAndMarksMissingCoverage() throws {
        let root = try folder()
        let id = UUID()
        let peerID = UUID()
        let own = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: id)
        let peer = try SharedUsageDirectory.join(inApprovedFolder: root, installationID: peerID,
                                                 expectedNamespaceID: own.group.namespaceID)
        let day = try SharedUsageDay("2026-12-12")
        let secondDay = try SharedUsageDay("2026-12-13")
        let a = try receipt(1, day, own)
        let b = try receipt(2, secondDay, own)
        let c = try receipt(3, day, peer)
        try own.write(utcDay: day, revision: 1, receipts: [a], coverage: .receiptsOnly)
        try own.write(utcDay: secondDay, revision: 1, receipts: [b], coverage: .receiptsOnly)
        try peer.write(utcDay: day, revision: 1, receipts: [c], coverage: .receiptsOnly)
        let expected = try own.read()
        let peerPath = shardURL(root, peerID, day)
        let peerBytes = try Data(contentsOf: peerPath)
        let manifest = storage(root).appendingPathComponent("namespace.json")
        let manifestBytes = try Data(contentsOf: manifest)

        XCTAssertEqual(try own.removeLocalShards(), 2)
        XCTAssertEqual(try own.removeLocalShards(), 0)
        XCTAssertEqual(try Data(contentsOf: peerPath), peerBytes)
        XCTAssertEqual(try Data(contentsOf: manifest), manifestBytes)
        let after = try peer.read(previous: expected.stamps)
        XCTAssertEqual(after.reconciliation.verifiedTotalsByDay[day]?.total, 6)
        XCTAssertEqual(after.reconciliation.coverage, .unknownHistory)

        let symlink = shardURL(root, id, day)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: peerPath)
        XCTAssertThrowsError(try own.removeLocalShards())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: symlink.path), peerPath.path)
        XCTAssertEqual(try Data(contentsOf: peerPath), peerBytes)
    }

    func testTotalByteBudgetPreventsPublishingBeyondReadableDirectorySize() throws {
        let root = try folder()
        let local = UUID()
        let transport = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: local)
        let day = try SharedUsageDay("2026-12-12")
        let row = try receipt(1, day, transport)
        try transport.write(utcDay: day, revision: 1, receipts: [row], coverage: .receiptsOnly)
        let count = SharedUsageDirectory.maxTotalShardBytes / SharedUsageDirectory.maxShardBytes
        for _ in 0..<count {
            let path = shardURL(root, UUID(), day)
            XCTAssertTrue(FileManager.default.createFile(atPath: path.path, contents: Data(),
                                                         attributes: [.posixPermissions: 0o600]))
            let file = try FileHandle(forWritingTo: path)
            try file.truncate(atOffset: UInt64(SharedUsageDirectory.maxShardBytes))
            try file.close()
        }
        XCTAssertThrowsError(try transport.write(utcDay: day, revision: 1, receipts: [row], coverage: .receiptsOnly)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .limitExceeded)
        }
        let next = try SharedUsageDay("2026-12-13")
        let later = try receipt(2, next, transport)
        XCTAssertThrowsError(try transport.write(utcDay: next, revision: 1, receipts: [later], coverage: .receiptsOnly)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .limitExceeded)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: shardURL(root, local, day).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shardURL(root, local, next).path))
    }

    func testScopedOwnerAndCutoffExpireOnlyLocalDaysAndCarryReplayState() throws {
        let root = try folder()
        let local = UUID()
        let owner = try SharedUsageDirectory.create(inApprovedFolder: root, installation: .local(local))
        let otherRoot = try folder()
        let other = try SharedUsageDirectory.create(inApprovedFolder: otherRoot, installation: .local(local))
        let peer = try SharedUsageDirectory.join(inApprovedFolder: root, installation: .local(UUID()),
                                                 expectedNamespaceID: owner.group.namespaceID)
        let reopened = try SharedUsageDirectory.join(inApprovedFolder: root, installation: .local(local),
                                                     expectedNamespaceID: owner.group.namespaceID)
        XCTAssertNotEqual(owner.groupInstallationID, local)
        XCTAssertNotEqual(owner.groupInstallationID, other.groupInstallationID)
        XCTAssertNotEqual(owner.groupInstallationID, peer.groupInstallationID)
        XCTAssertEqual(owner.groupInstallationID, reopened.groupInstallationID)

        let older = try SharedUsageDay("2026-12-11")
        let cutoff = try SharedUsageDay("2026-12-12")
        let first = try receipt(1, older, owner)
        let second = try receipt(2, older, owner)
        let oldShard = shardURL(root, owner.groupInstallationID, older)
        try owner.write(utcDay: older, revision: 1, receipts: [first], coverage: .receiptsOnly)
        let replay = try Data(contentsOf: oldShard)
        XCTAssertFalse(String(decoding: replay, as: UTF8.self).contains(local.uuidString))
        try owner.write(utcDay: older, revision: 2, receipts: [first, second], coverage: .receiptsOnly)
        try owner.write(utcDay: cutoff, revision: 3, receipts: [receipt(3, cutoff, owner)], coverage: .receiptsOnly)
        try peer.write(utcDay: older, revision: 1, receipts: [receipt(4, older, peer)], coverage: .receiptsOnly)
        let previous = try owner.read().readState
        let restored = try JSONDecoder().decode(SharedUsageDirectoryReadState.self, from: JSONEncoder().encode(previous))
        XCTAssertEqual(restored, previous)
        XCTAssertThrowsError(try other.read(previousState: restored)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .namespaceMismatch)
        }
        XCTAssertEqual(try reopened.expireLocalShards(policy: .disabled), 0)
        XCTAssertEqual(try reopened.expireLocalShards(policy: .removeLocalBefore(cutoff)), 1)
        XCTAssertEqual(try reopened.expireLocalShards(policy: .removeLocalBefore(cutoff)), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldShard.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shardURL(root, peer.groupInstallationID, older).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shardURL(root, owner.groupInstallationID, cutoff).path))
        let gap = try owner.read(previousState: restored)
        XCTAssertEqual(gap.stamps.count, 2)
        XCTAssertEqual(gap.readState.stamps.count, 3)
        XCTAssertEqual(gap.reconciliation.coverage, .unknownHistory)
        XCTAssertTrue(FileManager.default.createFile(atPath: oldShard.path, contents: replay,
                                                     attributes: [.posixPermissions: 0o600]))
        XCTAssertThrowsError(try owner.read(previousState: gap.readState)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .staleRevision)
        }
    }

    func testPersistedStampBudgetAndMalformedStampsFailExplicitly() throws {
        let root = try folder()
        let owner = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: UUID())
        let day = try SharedUsageDay("2026-12-12")
        try owner.write(utcDay: day, revision: 1, receipts: [receipt(1, day, owner)], coverage: .receiptsOnly)
        let stamp = try XCTUnwrap(try owner.read().stamps.values.first)
        let filled = Dictionary(uniqueKeysWithValues: (0..<SharedUsageDirectory.maxShards).map { _ in
            (SharedUsageShardID(installationID: UUID(), utcDay: day), stamp)
        })
        XCTAssertThrowsError(try owner.read(previous: filled)) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .limitExceeded)
        }
        let invalid = SharedUsageShardStamp(revision: 0, tag: Data())
        let unrelated = SharedUsageShardID(installationID: UUID(), utcDay: day)
        XCTAssertThrowsError(try owner.read(previous: [unrelated: invalid])) {
            XCTAssertEqual($0 as? SharedUsageDirectoryError, .invalidReadState)
        }
    }

    func testFullReceiptCapFitsOneSharedDay() throws {
        let root = try folder()
        let owner = try SharedUsageDirectory.create(inApprovedFolder: root, installationID: UUID())
        let day = try SharedUsageDay("2026-12-12")
        let counts = try SharedUsageCounters(input: 4, cached: 2, output: 2, reasoning: 1)
        let rows = try (0..<SharedUsageDirectory.maxReceiptsPerShard).map { value in
            var digest = Data(repeating: 0, count: 32)
            digest[0] = UInt8(value / 256)
            digest[1] = UInt8(value % 256)
            return try owner.group.receipt(sourceDigest: digest, utcDay: day, counters: counts)
        }
        try owner.write(utcDay: day, revision: 1, receipts: rows, coverage: .receiptsOnly)
        let snapshot = try owner.read()
        XCTAssertEqual(snapshot.reconciliation.acceptedReceiptCount, 2_048)
        XCTAssertEqual(snapshot.reconciliation.verifiedTotalsByDay[day]?.total, 12_288)
    }

    private func folder() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: base) }
        return base
    }

    private func receipt(_ id: UInt8, _ day: SharedUsageDay, _ directory: SharedUsageDirectory) throws -> SharedUsageReceipt {
        let counts = try SharedUsageCounters(input: 4, cached: 2, output: 2, reasoning: 1)
        return try directory.group.receipt(sourceDigest: Data(repeating: id, count: 32), utcDay: day, counters: counts)
    }

    private func storage(_ root: URL) -> URL {
        root.appendingPathComponent(SharedUsageDirectory.folderName, isDirectory: true)
    }

    private func shardURL(_ root: URL, _ installation: UUID, _ day: SharedUsageDay) -> URL {
        storage(root).appendingPathComponent("shard-\(installation.uuidString)-\(day.value).json")
    }
}
