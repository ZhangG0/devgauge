import Foundation
import XCTest
@testable import MonitorCore

final class RolloutDeltaTests: XCTestCase {
    private let active = "sessions/2026/12/12/rollout-example.jsonl"
    private let archive = "archived_sessions/rollout-example.jsonl"

    private func withRoot(_ run: (URL, URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = folder.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try run(root, folder)
    }

    private func write(_ text: String, at path: String, in root: URL) throws -> URL {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
        return file
    }

    private func metadata(_ id: String, second: Int = 0) -> String {
        let time = String(format: "2026-12-12T00:00:%02dZ", second)
        return #"{"timestamp":"\#(time)","type":"session_meta","payload":{"id":"\#(id)","timestamp":"\#(time)"}}"# + "\n"
    }

    private func token(total: Int, last: Int, second: Int) -> String {
        let time = String(format: "2026-12-12T00:00:%02dZ", second)
        return #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total),"output_tokens":0},"last_token_usage":{"input_tokens":\#(last),"output_tokens":0}}}}"# + "\n"
    }

    func testDeltaMatchesFullAfterAppendAndReplacement() throws {
        try withRoot { root, _ in
            let before = metadata("thread-a") + token(total: 11, last: 11, second: 1)
            _ = try write(before, at: active, in: root)
            var full = Ledger()
            XCTAssertEqual(try LocalStore.importUsage(root: root, ledger: &full), 0)
            var delta = full
            XCTAssertEqual(full.summary().total, 11)

            let after = before + token(total: 18, last: 7, second: 2)
            _ = try write(after, at: active, in: root)
            let result = try LocalStore.importChangedUsage(root: root, relativePaths: [active, active], ledger: &delta)
            XCTAssertEqual(result, RolloutDeltaResult())
            XCTAssertEqual(try LocalStore.importUsage(root: root, ledger: &full), 0)
            XCTAssertEqual(delta, full)
            XCTAssertEqual(delta.summary().total, 18)

            let replacement = metadata("thread-b", second: 3) + token(total: 9, last: 9, second: 4)
            _ = try write(replacement, at: active, in: root)
            try LocalStore.importChangedUsage(root: root, relativePaths: [active], ledger: &delta)
            XCTAssertEqual(try LocalStore.importUsage(root: root, ledger: &full), 0)
            XCTAssertEqual(delta, full)
            XCTAssertEqual(delta.summary().total, 27)
            XCTAssertEqual(delta.conflicts, 0)
        }
    }

    func testMissingMoveSourceKeepsStateAndFullScanFindsUnreportedDestination() throws {
        try withRoot { root, _ in
            let before = metadata("thread-move") + token(total: 6, last: 6, second: 1)
            let original = try write(before, at: active, in: root)
            var ledger = Ledger()
            try LocalStore.importChangedUsage(root: root, relativePaths: [active], ledger: &ledger)
            let saved = ledger
            let moved = root.appendingPathComponent(archive)
            try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: original, to: moved)
            _ = try write(before + token(total: 10, last: 4, second: 2), at: archive, in: root)

            let outcome = try LocalStore.importChangedUsage(root: root, relativePaths: [active], ledger: &ledger)
            XCTAssertEqual(outcome.missingPaths, 1)
            XCTAssertEqual(outcome.unreadableRollouts, 0)
            XCTAssertEqual(ledger, saved)

            var reconciled = ledger
            XCTAssertEqual(try LocalStore.importUsage(root: root, ledger: &reconciled), 0)
            XCTAssertEqual(reconciled.summary().total, 10)
            try LocalStore.importChangedUsage(root: root, relativePaths: [archive], ledger: &ledger)
            XCTAssertEqual(ledger, reconciled)
        }
    }

    func testRejectsTraversalSymlinkAncestorsAndNonRegularTargets() throws {
        try withRoot { root, folder in
            let sample = metadata("outside-codex") + token(total: 80, last: 80, second: 1)
            let external = try write(sample, at: "private/rollout-secret.jsonl", in: folder)
            let sessions = root.appendingPathComponent("sessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: sessions.appendingPathComponent("link"),
                                                       withDestinationURL: external.deletingLastPathComponent())
            try FileManager.default.createSymbolicLink(at: sessions.appendingPathComponent("rollout-symlink.jsonl"),
                                                       withDestinationURL: external)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("archived_sessions"),
                                                       withDestinationURL: external.deletingLastPathComponent())
            _ = try write(sample, at: "sessions/output.jsonl", in: root)
            let pretendsFile = sessions.appendingPathComponent("rollout-directory.jsonl")
            try FileManager.default.createDirectory(at: pretendsFile, withIntermediateDirectories: false)
            let fifo = sessions.appendingPathComponent("rollout-pipe.jsonl")
            XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
            let accepted = "sessions/rollout-allowed.jsonl"
            _ = try write(metadata("good") + token(total: 5, last: 5, second: 1), at: accepted, in: root)
            let rejected = [
                "../private/rollout-secret.jsonl", external.path, "sessions/../../private/rollout-secret.jsonl",
                "sessions/link/rollout-secret.jsonl", "archived_sessions/rollout-secret.jsonl",
                "sessions/rollout-symlink.jsonl", "sessions/output.jsonl",
                "sessions/rollout-directory.jsonl", "sessions/rollout-pipe.jsonl",
                "sessions//rollout-allowed.jsonl", "sessions/./rollout-allowed.jsonl",
                "sessions/build/../rollout-allowed.jsonl", "sessions/.hidden/rollout-allowed.jsonl",
                "sessions/rollout-allowed.jsonl\u{0}", "sessions\\rollout-allowed.jsonl",
            ]
            var ledger = Ledger()
            let result = try LocalStore.importChangedUsage(root: root, relativePaths: rejected + [accepted], ledger: &ledger)
            XCTAssertEqual(result.ignoredPaths, rejected.count)
            XCTAssertEqual(result.missingPaths, 0)
            XCTAssertEqual(result.unreadableRollouts, 0)
            XCTAssertEqual(ledger.summary().total, 5)
            XCTAssertEqual(ledger.skippedRecords, 0)

            let linkedRoot = folder.appendingPathComponent("codex-link")
            try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
            let previous = ledger
            XCTAssertThrowsError(try LocalStore.importChangedUsage(root: linkedRoot, relativePaths: [accepted], ledger: &ledger))
            XCTAssertEqual(ledger, previous)
        }
    }

    func testOversizedBatchRequestsFullScanWithoutPartialImport() throws {
        try withRoot { root, _ in
            _ = try write(metadata("burst") + token(total: 15, last: 15, second: 1), at: active, in: root)
            var ledger = Ledger()
            let result = try LocalStore.importChangedUsage(root: root, relativePaths: Array(repeating: active, count: LocalStore.maximumRolloutDeltaPaths + 1), ledger: &ledger)
            XCTAssertTrue(result.requiresFullScan)
            XCTAssertEqual(ledger, Ledger())
            XCTAssertEqual(try LocalStore.importUsage(root: root, ledger: &ledger), 0)
            XCTAssertEqual(ledger.summary().total, 15)
        }
    }

    func testDeltaUsesSQLiteReceiptBatchForV4AndDoesNotDoubleBookReplays() throws {
        try withRoot { root, folder in
            let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            let fence = Date().addingTimeInterval(-60)
            let born = fence.addingTimeInterval(1)
            let created = format.format(born.addingTimeInterval(1))
            let recorded = format.format(born.addingTimeInterval(2))
            let hex = String(format: "%012llx", UInt64(born.timeIntervalSince1970 * 1_000))
            let thread = "\(hex.prefix(8))-\(hex.suffix(4))-7000-8000-000000000001"
            let direct = #"{"timestamp":"\#(recorded)","type":"token_usage_record","payload":{"thread_id":"\#(thread)","response_id":"resp-delta-test","usage":{"input_tokens":4,"output_tokens":1}}}"# + "\n"
            let header = #"{"timestamp":"\#(created)","type":"session_meta","payload":{"id":"\#(thread)","timestamp":"\#(created)"}}"# + "\n"
            let before = header + direct
            _ = try write(before, at: active, in: root)
            func importEvents() throws -> UsageSummary {
                try LocalStore.updateUsageDatabase(in: folder, now: fence) { ledger, batch in
                    let outcome = try LocalStore.importChangedUsage(root: root, relativePaths: [active], ledger: &ledger,
                                                                    receiptBatch: batch)
                    XCTAssertEqual(outcome, RolloutDeltaResult())
                }
            }
            XCTAssertEqual(try importEvents().all.total, 5)
            _ = try write(before + direct, at: active, in: root)
            XCTAssertEqual(try importEvents().all.total, 5)
            let db = try ReceiptDatabase(url: folder.appendingPathComponent("usage.sqlite"))
            XCTAssertEqual(try db.state().receiptCount, 1)
        }
    }

    func testRuntimeDeltaRefreshCommitsUsageAndReportsIgnoredAndMissingPaths() throws {
        try withRoot { root, folder in
            _ = try write(metadata("runtime") + token(total: 9, last: 9, second: 1), at: active, in: root)
            let overflow = try LocalStore.refreshUsage(
                changedRollouts: Array(repeating: active, count: LocalStore.maximumRolloutDeltaPaths + 1),
                root: root, folder: folder)
            XCTAssertNil(overflow.summary)
            XCTAssertTrue(overflow.outcome.requiresFullScan)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("usage.sqlite").path))

            let result = try LocalStore.refreshUsage(changedRollouts: [active, archive, "../invalid"], root: root, folder: folder)
            XCTAssertEqual(result.summary?.all.total, 9)
            XCTAssertEqual(result.outcome.ignoredPaths, 1)
            XCTAssertEqual(result.outcome.missingPaths, 1)
            XCTAssertEqual(result.summary?.unreadableRollouts, 0)
            XCTAssertFalse(result.outcome.requiresFullScan)

            let encoded = try JSONEncoder().encode(result)
            let decoded = try JSONDecoder().decode(RolloutDeltaRefresh.self, from: encoded)
            XCTAssertEqual(decoded.summary?.all.total, 9)
            XCTAssertEqual(decoded.outcome, result.outcome)
            XCTAssertEqual(try LocalStore.refreshUsage(changedRollouts: [active], root: root, folder: folder).summary?.all.total, 9)
        }
    }
}
