#if os(macOS)
import CoreServices
import Foundation
import XCTest
@testable import MonitorCore

final class RolloutWatchTests: XCTestCase {
    func testDetectsNestedWritesAndRootReplacement() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = base.appendingPathComponent("sessions")
        let nested = sessions.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let watch = try XCTUnwrap(RolloutWatch(directories: [sessions]))
        let first = watch.checkpoint
        XCTAssertFalse(first.rootChanged)
        XCTAssertTrue(first.requiresFullScan)
        watch.acknowledge(first, fullScan: true)
        let file = nested.appendingPathComponent("rollout-test.jsonl")
        try Data("initial\n".utf8).write(to: file)
        let relative = "sessions/nested/rollout-test.jsonl"
        try await waitForChange { watch.checkpoint.relativePaths.contains(relative) }
        XCTAssertFalse(watch.checkpoint.rootChanged)
        let applied = watch.checkpoint
        watch.acknowledge(applied, fullScan: applied.requiresFullScan)

        let beforeAppend = watch.checkpoint
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("append\n".utf8))
        try handle.close()
        try await waitForChange { watch.checkpoint != beforeAppend && watch.checkpoint.relativePaths.contains(relative) }
        watch.acknowledge(applied, fullScan: applied.requiresFullScan)
        XCTAssertTrue(watch.checkpoint.relativePaths.contains(relative))
        XCTAssertFalse(watch.checkpoint.rootChanged)

        try FileManager.default.moveItem(at: sessions, to: base.appendingPathComponent("moved"))
        try await waitForChange { watch.checkpoint.rootChanged }
        watch.acknowledge(watch.checkpoint, fullScan: true)
        XCTAssertTrue(watch.checkpoint.rootChanged)
        XCTAssertTrue(watch.checkpoint.requiresFullScan)
    }

    func testRefusesMissingOrSymlinkedDirectories() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base)
        XCTAssertNil(RolloutWatch(directories: [link]))
        XCTAssertNil(RolloutWatch(directories: [base.appendingPathComponent("missing")]))
    }

    private func withActivity(_ body: (RolloutWatch.Activity, RolloutWatch.WatchedDirectory) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let watched = try XCTUnwrap(RolloutWatch.WatchedDirectory(url: sessions))
        try body(RolloutWatch.Activity(directories: [watched]), watched)
    }

    func testOnlySuccessfulCapturesCanAcknowledgeFileGenerations() throws {
        try withActivity { activity, watched in
            let a = "rollout-a.jsonl"
            let b = "rollout-b.jsonl"
            let file = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            let startup = activity.checkpoint()
            activity.acknowledge(startup, fullScan: false)
            XCTAssertTrue(activity.checkpoint().requiresFullScan)

            activity.record(path: watched.canonicalPath + "/" + a, flags: file)
            activity.acknowledge(startup, fullScan: true)
            let first = activity.checkpoint()
            XCTAssertFalse(first.requiresFullScan)
            XCTAssertEqual(first.relativePaths, ["sessions/" + a])

            activity.record(path: watched.givenPath + "/" + a, flags: file)
            activity.record(path: watched.givenPath + "/" + b, flags: file)
            activity.acknowledge(first, fullScan: false)
            let second = activity.checkpoint()
            XCTAssertEqual(second.relativePaths, ["sessions/" + a, "sessions/" + b])
            activity.record(path: watched.canonicalPath + "/notes.jsonl", flags: file)
            XCTAssertEqual(activity.checkpoint(), second)
            activity.acknowledge(second, fullScan: false)
            XCTAssertTrue(activity.checkpoint().relativePaths.isEmpty)
        }
    }

    func testDropsAndDirectoryChangesSurviveOlderAcknowledgment() throws {
        try withActivity { activity, watched in
            activity.acknowledge(activity.checkpoint(), fullScan: true)
            let clean = activity.checkpoint()
            activity.record(path: watched.canonicalPath + "/new-day",
                            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir))
            activity.acknowledge(clean, fullScan: true)
            let folder = activity.checkpoint()
            XCTAssertTrue(folder.requiresFullScan)

            activity.record(path: nil, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped))
            activity.acknowledge(folder, fullScan: true)
            let dropped = activity.checkpoint()
            XCTAssertTrue(dropped.requiresFullScan)
            activity.acknowledge(dropped, fullScan: false)
            XCTAssertTrue(activity.checkpoint().requiresFullScan)

            let replacement = RolloutWatch.Activity(directories: [watched])
            replacement.acknowledge(dropped, fullScan: true)
            XCTAssertTrue(replacement.checkpoint().requiresFullScan)
            activity.acknowledge(dropped, fullScan: true)
            XCTAssertFalse(activity.checkpoint().requiresFullScan)
        }
    }

    func testOverflowRequiresFullScanAndKeepsNewerChangesPending() throws {
        try withActivity { activity, watched in
            activity.acknowledge(activity.checkpoint(), fullScan: true)
            let file = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            for i in 0...LocalStore.maximumRolloutDeltaPaths {
                activity.record(path: watched.canonicalPath + "/rollout-\(i).jsonl", flags: file)
            }
            let overflow = activity.checkpoint()
            XCTAssertTrue(overflow.requiresFullScan)
            XCTAssertLessThanOrEqual(overflow.relativePaths.count, LocalStore.maximumRolloutDeltaPaths)
            activity.record(path: watched.canonicalPath + "/rollout-during-full.jsonl", flags: file)
            activity.acknowledge(overflow, fullScan: true)
            XCTAssertFalse(activity.checkpoint().requiresFullScan)
            XCTAssertEqual(activity.checkpoint().relativePaths, ["sessions/rollout-during-full.jsonl"])
        }
    }

    func testRootScopeIgnoresOtherEntriesAndRecognizesCollectionChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let watched = try XCTUnwrap(RolloutWatch.WatchedDirectory(url: root))
        let activity = RolloutWatch.Activity(directories: [watched], containsCollections: true)
        activity.acknowledge(activity.checkpoint(), fullScan: true)
        let clean = activity.checkpoint()
        let folder = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        let changedFolder = folder | FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        let createdFolder = folder | FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)

        activity.record(path: watched.canonicalPath, flags: changedFolder)
        activity.record(path: watched.canonicalPath + "/logs", flags: createdFolder)
        activity.record(path: watched.canonicalPath + "/others/sessions/nested", flags: createdFolder)
        activity.record(path: watched.canonicalPath + "/sessions", flags: changedFolder)
        activity.record(path: watched.canonicalPath + "/notes/rollout-noise.jsonl",
                        flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile))
        XCTAssertEqual(activity.checkpoint(), clean)

        activity.record(path: watched.canonicalPath + "/archived_sessions", flags: createdFolder)
        XCTAssertTrue(activity.checkpoint().requiresFullScan)
        XCTAssertFalse(activity.checkpoint().rootChanged)
        activity.acknowledge(activity.checkpoint(), fullScan: true)
        activity.record(path: watched.canonicalPath + "/archived_sessions/rollout-added.jsonl",
                        flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile))
        XCTAssertEqual(activity.checkpoint().relativePaths, ["archived_sessions/rollout-added.jsonl"])
        XCTAssertFalse(activity.checkpoint().requiresFullScan)

        activity.record(path: watched.canonicalPath + "/notes", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped))
        XCTAssertTrue(activity.checkpoint().requiresFullScan)
    }

    func testProductionWatchWithMissingArchiveDiscoversItAndIgnoresNoise() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = root.appendingPathComponent("sessions")
        let archive = root.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        let watch = try XCTUnwrap(RolloutWatch(codexRoot: root))
        watch.acknowledge(watch.checkpoint, fullScan: true)

        let active = "sessions/rollout-active.jsonl"
        try Data("synthetic\n".utf8).write(to: root.appendingPathComponent(active))
        try await waitForChange { watch.checkpoint.relativePaths.contains(active) }
        watch.acknowledge(watch.checkpoint, fullScan: watch.checkpoint.requiresFullScan)

        let beforeNoise = watch.checkpoint
        let unrelated = root.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try Data("ignored\n".utf8).write(to: unrelated.appendingPathComponent("rollout-ignored.jsonl"))
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(watch.checkpoint, beforeNoise)

        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
        try await waitForChange { watch.checkpoint.requiresFullScan }
        XCTAssertFalse(watch.checkpoint.rootChanged)
        watch.acknowledge(watch.checkpoint, fullScan: true)

        let archived = "archived_sessions/rollout-now-visible.jsonl"
        try Data("synthetic\n".utf8).write(to: root.appendingPathComponent(archived))
        try await waitForChange { watch.checkpoint.relativePaths.contains(archived) }
        XCTAssertFalse(watch.checkpoint.rootChanged)
    }

    private func waitForChange(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
#endif
