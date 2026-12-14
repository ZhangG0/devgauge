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

    func testLocalTodayRollsOverAtShanghaiMidnightWithoutChangingUTCTotals() throws {
        try withDirectory { dir in
            var ledger = try JSONDecoder().decode(
                Ledger.self,
                from: Data(#"{"version":1,"cursors":{},"days":{},"skippedRecords":0,"localTimeZoneID":"Asia/Shanghai"}"#.utf8)
            )
            let file = dir.appendingPathComponent("rollout-midnight.jsonl")
            let before = "2026-12-12T15:59:59Z"
            let midnight = "2026-12-12T16:00:00Z"
            let format = Date.ISO8601FormatStyle()
            let beforeDate = try format.parse(before)
            let midnightDate = try format.parse(midnight)
            let previous = token(total: 10, last: 10).replacingOccurrences(of: "2026-12-12T00:00:00Z", with: before)
            let next = token(total: 16, last: 6).replacingOccurrences(of: "2026-12-12T00:00:00Z", with: midnight)

            try Data(previous.utf8).write(to: file)
            try ledger.ingest(file)
            let snapshot = UsageSummary(ledger, now: beforeDate)
            let transported = try JSONDecoder().decode(UsageSummary.self, from: JSONEncoder().encode(snapshot))
            XCTAssertEqual(transported.localTokenTotal(on: beforeDate), 10)
            XCTAssertEqual(transported.localTokenTotal(on: midnightDate), 0)

            try Data((previous + next).utf8).write(to: file)
            try ledger.ingest(file)
            let refreshed = UsageSummary(ledger, now: midnightDate)
            XCTAssertEqual(refreshed.localTokenTotal(on: beforeDate), 10)
            XCTAssertEqual(refreshed.localTokenTotal(on: midnightDate), 6)
            XCTAssertEqual(refreshed.today.total, 16)
        }
    }

    func testDoNotOverwriteUnreadableLedgerOrUnsupportedVersion() throws {
        try withDirectory { dir in
            let location = dir.appendingPathComponent("usage.json")
            var future = Ledger()
            future.version = 4
            for bytes in [Data("broken".utf8), try JSONEncoder().encode(future), Data(#"{"version":4}"#.utf8)] {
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
            XCTAssertEqual(current.version, 3)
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

    private func instant(_ second: Int) throws -> Date {
        try Date.ISO8601FormatStyle().parse(String(format: "2026-12-12T00:00:%02dZ", second))
    }

    private func owner(born second: Int, suffix: String = "000000000001") throws -> String {
        let millis = UInt64(try instant(second).timeIntervalSince1970 * 1_000)
        let time = String(format: "%012llx", millis)
        return "\(time.prefix(8))-\(time.suffix(4))-7000-8000-\(suffix)"
    }

    private func metadata(_ id: String, at second: Int, forkedFrom: String? = nil) -> String {
        let formatter = String(format: "%02d", second)
        let fork = forkedFrom.map { #","forked_from_id":"\#($0)""# } ?? ""
        return #"{"type":"session_meta","payload":{"id":"\#(id)","timestamp":"2026-12-12T00:00:\#(formatter)Z"\#(fork)}}"# + "\n"
    }

    private func receipt(_ owner: String, named response: String, input: Int, at second: Int) -> String {
        #"{"timestamp":"2026-12-12T00:00:\#(String(format: "%02d", second))Z","type":"token_usage_record","payload":{"thread_id":"\#(owner)","response_id":"\#(response)","usage":{"input_tokens":\#(input),"output_tokens":0}}}"# + "\n"
    }

    private func write(_ text: String, to file: URL) throws {
        try Data(text.utf8).write(to: file)
    }

    private func ingest(_ files: [URL], into ledgerFile: URL, cutover: Int = 5) throws -> UsageSummary {
        let seen = try instant(55)
        return try LocalStore.updateLedger(at: ledgerFile, now: instant(cutover)) { ledger in
            for file in files { try ledger.ingest(file, seenAt: seen) }
        }
    }

    func testNativeFirstCountsExactlyOnceAndNeverCountsCompactionCheckpoint() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-native.jsonl")
            let copy = dir.appendingPathComponent("rollout-native-copy.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            let id = try owner(born: 6)
            let first = receipt(id, named: "resp-synthetic-one", input: 9, at: 8)
            let nested = receipt(id, named: "resp-nested-checkpoint", input: 100, at: 10)
                .trimmingCharacters(in: .newlines)
            let checkpoint = #"{"timestamp":"2026-12-12T00:00:10Z","type":"compacted","payload":{"latest_token_usage_record":\#(nested)}}"# + "\n"
            let rows = metadata(id, at: 7) + first + token(total: 9, last: 9, at: 9)
                + token(total: 9, last: 9, at: 9) + checkpoint
            try write(rows, to: file)
            XCTAssertEqual(try ingest([file], into: ledger).all.total, 9)
            try write(rows, to: copy)
            let after = try ingest([copy, file], into: ledger)
            XCTAssertEqual(after.all.total, 9)
            XCTAssertEqual(after.conflicts, 0)
            XCTAssertNil(after.nativeIssues)
            let persisted = try String(contentsOf: ledger)
            XCTAssertFalse(persisted.contains("resp-synthetic-one"))
            XCTAssertFalse(persisted.contains(id))
        }
    }

    func testEligibleLegacyThreadAdoptsAnAppendedNativeReceiptAfterRestart() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-mixed.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            let id = try owner(born: 6)
            let prior = metadata(id, at: 7) + token(total: 10, last: 10, at: 8)
            try write(prior, to: file)
            XCTAssertEqual(try ingest([file], into: ledger).all.total, 10)
            try write(prior + receipt(id, named: "resp-native-first", input: 7, at: 10)
                + token(total: 17, last: 7, at: 11), to: file)
            let after = try ingest([file], into: ledger)
            XCTAssertEqual(after.all.total, 17)
            XCTAssertNil(after.nativeIssues)
        }
    }

    func testReverseOverlapConflictsAndRevertReceiptsStayDeduplicated() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-overlap.jsonl")
            let revert = dir.appendingPathComponent("rollout-reverted.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            let id = try owner(born: 6)
            let duplicate = receipt(id, named: "resp-overlap", input: 10, at: 9)
            let second = receipt(id, named: "resp-native-two", input: 7, at: 12)
            let mismatch = receipt(id, named: "resp-native-two", input: 30, at: 14)
            try write(metadata(id, at: 7) + token(total: 10, last: 10, at: 8) + duplicate + duplicate
                + second + token(total: 17, last: 7, at: 13) + mismatch, to: file)
            let first = try ingest([file], into: ledger)
            XCTAssertEqual(first.all.total, 17)
            XCTAssertEqual(first.nativeIssues?.ambiguousTransitions, 1)
            XCTAssertEqual(first.nativeIssues?.responseConflicts, 1)
            XCTAssertEqual(first.nativeIssues?.unpairedLegacySamples, 0)

            try write(metadata(id, at: 20)
                + receipt(id, named: "resp-native-two", input: 7, at: 21)
                + receipt(id, named: "resp-native-three", input: 4, at: 22), to: revert)
            try Data("damaged".utf8).write(to: ledger)
            let after = try ingest([revert, file], into: ledger)
            XCTAssertTrue(after.restored)
            XCTAssertEqual(after.all.total, 21)
            XCTAssertEqual(after.nativeIssues?.responseConflicts, 1)
            XCTAssertEqual(after.nativeIssues?.ambiguousTransitions, 1)
            XCTAssertEqual(try Data(contentsOf: ledger), try Data(contentsOf: dir.appendingPathComponent("usage-backup.json")))
        }
    }

    func testNewForkOnlyCountsOwnReceiptsAndSkipsForeignAndInheritedHistory() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-fork.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            let parent = try owner(born: 1)
            let child = try owner(born: 6, suffix: "000000000002")
            try write(metadata(child, at: 7, forkedFrom: parent) + metadata(parent, at: 2)
                + receipt(parent, named: "resp-parent", input: 8, at: 8)
                + token(total: 8, last: 8, at: 9)
                + receipt(child, named: "resp-child", input: 4, at: 10)
                + token(total: 12, last: 4, at: 11), to: file)
            let result = try ingest([file], into: ledger)
            XCTAssertEqual(result.all.total, 4)
            XCTAssertNil(result.nativeIssues)
        }
    }

    func testV2CursorKeepsLegacyModeAndLateRevertCannotCrossFence() throws {
        try withDirectory { dir in
            let active = dir.appendingPathComponent("rollout-v2-active.jsonl")
            let revert = dir.appendingPathComponent("rollout-old-owner-revert.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            let old = try owner(born: 6)
            let prior = metadata(old, at: 7) + token(total: 9, last: 9, at: 8)
            let partial = token(total: 11, last: 2, at: 9)
            try write(prior + partial.dropLast(), to: active)
            var v2 = Ledger()
            v2.version = 2
            try v2.ingest(active, seenAt: instant(55))
            XCTAssertEqual(v2.summary().total, 9)
            try LocalStore.save(v2, to: ledger)

            try write(prior + partial + receipt(old, named: "resp-v2-ignored", input: 90, at: 10)
                + token(total: 14, last: 3, at: 11), to: active)
            let oldOwner = try owner(born: 1, suffix: "000000000002")
            try write(metadata(oldOwner, at: 18) + receipt(oldOwner, named: "resp-reverted", input: 90, at: 19)
                + token(total: 5, last: 5, at: 20), to: revert)
            let result = try ingest([active, revert], into: ledger)
            XCTAssertEqual(result.all.total, 19)
            XCTAssertNil(result.nativeIssues)
            XCTAssertEqual(try LocalStore.load(Ledger.self, from: ledger)?.version, 3)
        }
    }

    func testNativeTotalsSurviveLegacyResetAndFlagMalformedUnmatchedRecords() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-reset.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            let id = try owner(born: 6)
            let malformed = receipt(id, named: "", input: 70, at: 14)
            try write(metadata(id, at: 7) + receipt(id, named: "resp-before", input: 12, at: 8)
                + token(total: 12, last: 12, at: 9) + token(total: 1, last: 1, at: 10)
                + receipt(id, named: "resp-after", input: 8, at: 11)
                + token(total: 9, last: 8, at: 12) + malformed, to: file)
            let result = try ingest([file], into: ledger)
            XCTAssertEqual(result.all.total, 20)
            XCTAssertEqual(result.nativeIssues?.unpairedLegacySamples, 1)
            XCTAssertEqual(result.nativeIssues?.malformedReceipts, 1)
        }
    }

    func testCompetingLegacyGenerationsRemainLegacyAcrossRestarts() throws {
        try withDirectory { dir in
            let original = dir.appendingPathComponent("rollout-candidate.jsonl")
            let other = dir.appendingPathComponent("rollout-competing.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            let id = try owner(born: 6)
            let before = metadata(id, at: 7) + token(total: 10, last: 10, at: 8)
            try write(before, to: original)
            try write(metadata(id, at: 12) + token(total: 4, last: 4, at: 13), to: other)
            XCTAssertEqual(try ingest([original, other], into: ledger).all.total, 14)
            try write(before + receipt(id, named: "resp-cannot-adopt", input: 75, at: 17)
                + token(total: 12, last: 2, at: 18), to: original)
            let after = try ingest([original], into: ledger)
            XCTAssertEqual(after.all.total, 16)
            XCTAssertNil(after.nativeIssues)
        }
    }

    func testNativeCapacityRetainsAllPriorFingerprintsAndFlagsNewReceipts() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("rollout-capacity.jsonl")
            let ledger = dir.appendingPathComponent("usage.json")
            _ = try ingest([], into: ledger)
            let persisted = try Data(contentsOf: ledger)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
            let digest = Data(repeating: 1, count: 32).base64EncodedString()
            let fingerprints = Dictionary(uniqueKeysWithValues: (0..<65_536).map { index in
                let bytes = withUnsafeBytes(of: UInt32(index).bigEndian) { Data($0) }
                return ((bytes + Data(repeating: 0, count: 28)).base64EncodedString(), digest)
            })
            json["nativeReceipts"] = fingerprints
            let fixture = try JSONSerialization.data(withJSONObject: json)
            try fixture.write(to: ledger)
            try fixture.write(to: dir.appendingPathComponent("usage-backup.json"))
            let id = try owner(born: 6)
            try write(metadata(id, at: 7) + receipt(id, named: "resp-limit", input: 7, at: 8)
                + token(total: 7, last: 7, at: 9), to: file)
            let result = try ingest([file], into: ledger)
            XCTAssertEqual(result.all.total, 7)
            XCTAssertEqual(result.nativeIssues?.capacityLimited, 1)
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ledger)) as? [String: Any])
            XCTAssertEqual(saved["nativeReceipts"] as? [String: String], fingerprints)
            XCTAssertEqual(try ingest([file], into: ledger).nativeIssues?.capacityLimited, 1)
        }
    }
}
