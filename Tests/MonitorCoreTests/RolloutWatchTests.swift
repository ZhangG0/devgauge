#if os(macOS)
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
        let file = nested.appendingPathComponent("rollout-test.jsonl")
        try Data("initial\n".utf8).write(to: file)
        try await waitForChange { watch.checkpoint != first }
        XCTAssertFalse(watch.checkpoint.rootChanged)

        let beforeAppend = watch.checkpoint
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("append\n".utf8))
        try handle.close()
        try await waitForChange { watch.checkpoint != beforeAppend }
        XCTAssertFalse(watch.checkpoint.rootChanged)

        try FileManager.default.moveItem(at: sessions, to: base.appendingPathComponent("moved"))
        try await waitForChange { watch.checkpoint.rootChanged }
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

    private func waitForChange(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
#endif
