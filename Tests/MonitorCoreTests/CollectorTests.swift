#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import MonitorCore

final class CollectorTests: XCTestCase {
    func testCancellableWorkerReadsLargeInputWithoutBlocking() async throws {
        let input = Data(repeating: 123, count: 128 * 1024)
        let output = try await ProcessRunner.runCancellable("/bin/cat", [], timeout: 5, input: input)
        XCTAssertEqual(input, output)
    }

    func testTrafficUses64BitDeltasAndSkipsNewOrResetInterfaces() throws {
        var sampler = TrafficSampler()
        let fourGiB = UInt64(1) << 32
        func counts(_ index: UInt16, _ received: UInt64, _ sent: UInt64) -> TrafficSampler.Counters {
            TrafficSampler.Counters(index: index, received: received, sent: sent)
        }
        XCTAssertNil(sampler.sample(counters: [
            "en0": counts(1, fourGiB - 100, 1_000), "en1": counts(2, 1_000, 1_000)
        ], time: 1))

        let normal = try XCTUnwrap(sampler.sample(counters: [
            "en0": counts(1, fourGiB + 300, 1_200),
            "en1": counts(2, 50, 50), // Reset on the same interface.
            "en2": counts(3, fourGiB, fourGiB) // New interface.
        ], time: 3))
        XCTAssertEqual(normal.downloadBytesPerSecond, 200)
        XCTAssertEqual(normal.uploadBytesPerSecond, 100)

        XCTAssertNil(sampler.sample(counters: ["en2": counts(4, 600, 600)], time: 4))
        XCTAssertNil(sampler.sample(counters: [:], time: 5)) // Disconnect.
        XCTAssertNil(sampler.sample(counters: ["en2": counts(4, 1_000, 1_000)], time: 6))
        let restored = try XCTUnwrap(sampler.sample(counters: ["en2": counts(4, 1_100, 1_200)], time: 7))
        XCTAssertEqual(restored.downloadBytesPerSecond, 100)
        XCTAssertEqual(restored.uploadBytesPerSecond, 200)
    }

    func testTrafficRebasesReconnectedLinkWithoutLosingOtherInterfaceTraffic() throws {
        var sampler = TrafficSampler()
        XCTAssertNil(sampler.sample(counters: [
            "en0": .init(index: 1, received: 5_000, sent: 2_000, linkChange: 100),
            "en1": .init(index: 2, received: 1_000, sent: 500, linkChange: 90)
        ], time: 1))

        // The reconnected interface kept its name, index and increasing byte counters.
        let reconnected = try XCTUnwrap(sampler.sample(counters: [
            "en0": .init(index: 1, received: 50_000, sent: 20_000, linkChange: 101),
            "en1": .init(index: 2, received: 1_200, sent: 550, linkChange: 90)
        ], time: 2))
        XCTAssertEqual(reconnected.downloadBytesPerSecond, 200)
        XCTAssertEqual(reconnected.uploadBytesPerSecond, 50)

        let stable = try XCTUnwrap(sampler.sample(counters: [
            "en0": .init(index: 1, received: 50_800, sent: 20_600, linkChange: 101),
            "en1": .init(index: 2, received: 1_400, sent: 650, linkChange: 90)
        ], time: 4))
        XCTAssertEqual(stable.downloadBytesPerSecond, 500)
        XCTAssertEqual(stable.uploadBytesPerSecond, 350)
    }

    func testNetworkReturnsPartialResultsAndRetriesTransientProbes() async throws {
        var latencyAttempts = 0
        var downloadAttempts: [Int] = []
        let result = try await NetworkBenchmark.run { upload, size in
            if upload { throw URLError(.notConnectedToInternet) }
            if size == 0 {
                latencyAttempts += 1
                if latencyAttempts == 2 { throw URLError(.timedOut) }
                let elapsed = Double(latencyAttempts) / 1000
                return .init(bytes: size, elapsed: elapsed, transfer: elapsed, acknowledged: nil)
            }
            downloadAttempts.append(size)
            if size == 8_000_000 { throw URLError(.badServerResponse) }
            return .init(bytes: size, elapsed: 0.5, transfer: 0.5, acknowledged: nil)
        }

        XCTAssertEqual(latencyAttempts, 5)
        XCTAssertEqual(downloadAttempts, [250_000, 1_000_000, 4_000_000, 8_000_000])
        XCTAssertEqual(try XCTUnwrap(result.idleMs), 4, accuracy: 0.001)
        XCTAssertEqual(result.downloadMbps, 64)
        XCTAssertNil(result.uploadMbps)
        XCTAssertEqual(result.issues, [
            .init(phase: .download, reason: .invalidResponse),
            .init(phase: .upload, reason: .offline)
        ])
    }

    func testNetworkCancellationAvoidsFurtherProbes() async {
        var calls = 0
        do {
            _ = try await NetworkBenchmark.run { _, _ in
                calls += 1
                throw CancellationError()
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
            XCTAssertEqual(calls, 1)
        }
    }

    func testNetworkTotalFailureHasPhaseReasons() async {
        do {
            _ = try await NetworkBenchmark.run { _, _ in throw URLError(.notConnectedToInternet) }
            XCTFail("Expected failure")
        } catch let error as NetworkBenchmarkError {
            XCTAssertEqual(error, .noMeasurements([
                .init(phase: .idleLatency, reason: .offline),
                .init(phase: .download, reason: .offline),
                .init(phase: .upload, reason: .offline)
            ]))
        } catch {
            XCTFail("Unexpected failure: \(error)")
        }
    }

    func testNetworkDecodesHistoryWithoutIssues() throws {
        let result = try JSONDecoder().decode(NetworkResult.self, from: Data(#"{"date":0,"idleMs":10}"#.utf8))
        XCTAssertEqual(result.idleMs, 10)
        XCTAssertNil(result.issues)
        XCTAssertNil(result.downloadQuality)
        XCTAssertNil(result.uploadQuality)
    }

    func testCancellingWorkerStopsItsPrivateProcessGroup() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let worker = Task {
            try await ProcessRunner.runCancellable(
                "/bin/sh", ["-c", #"/bin/sleep 30 & child=$!; echo "$$ $child" > "$1"; wait"#,
                            "test", pidFile.path], timeout: 60
            )
        }
        defer { worker.cancel() }

        let deadline = ContinuousClock.now + .seconds(5)
        var pids: [Int32] = []
        while pids.count != 2 && ContinuousClock.now < deadline {
            pids = (try? String(contentsOf: pidFile, encoding: .utf8))?
                .split(whereSeparator: \.isWhitespace).compactMap { Int32($0) } ?? []
            if pids.count != 2 { try await Task.sleep(for: .milliseconds(20)) }
        }

        let workerPID = try XCTUnwrap(pids.first)
        let descendantPID = try XCTUnwrap(pids.dropFirst().first)
        XCTAssertEqual(getpgid(descendantPID), workerPID)
        worker.cancel()
        do {
            _ = try await worker.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(kill(workerPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)

        let reaped = ContinuousClock.now + .seconds(3)
        while kill(descendantPID, 0) == 0 && ContinuousClock.now < reaped {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(kill(descendantPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testProcessOutputAndTimeout() throws {
        XCTAssertEqual(try ProcessRunner.run("/bin/echo", ["hello"], timeout: 2), Data("hello\n".utf8))
        let start = ContinuousClock.now
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sleep", ["5"], timeout: 0.2)) { error in
            XCTAssertEqual(error as? CollectorError, .timedOut)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertThrowsError(try ProcessRunner.run("/usr/bin/yes", [], timeout: 2)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadTooLarge)
        }
    }
}
#endif
