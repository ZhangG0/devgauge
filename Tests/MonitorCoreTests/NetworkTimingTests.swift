#if os(macOS)
import Foundation
import XCTest
@testable import MonitorCore

final class NetworkTimingTests: XCTestCase {
    func testGigabitEstimateUsesPayloadTimeAndCapsTransferBudget() async throws {
        var transferred = [false: 0, true: 0]
        let result = try await NetworkBenchmark.run { upload, size in
            transferred[upload, default: 0] += size
            guard size > 0 else {
                return .init(bytes: 0, elapsed: 0.31, transfer: 0.3, acknowledged: nil)
            }
            let bitsPerSecond = size == 4_000_000 ? 650_000_000.0 : 1_000_000_000.0
            let seconds = Double(size) * 8 / bitsPerSecond
            return .init(bytes: size, elapsed: seconds + 0.31, transfer: upload ? seconds / 2 : seconds,
                         acknowledged: upload ? seconds + 0.3 : nil)
        }

        XCTAssertEqual(try XCTUnwrap(result.downloadMbps), 1_000, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(result.uploadMbps), 1_000, accuracy: 0.01)
        XCTAssertEqual(result.idleMs, 300)
        XCTAssertEqual(result.downloadQuality, .adequateSample)
        XCTAssertEqual(result.uploadQuality, .adequateSample)
        XCTAssertEqual(transferred[false], 21_250_000)
        XCTAssertEqual(transferred[true], 21_250_000)
    }

    func testTenGigabitEstimateMarksSamplesLimitedByByteBudget() async throws {
        let result = try await NetworkBenchmark.run { _, size in
            let seconds = size == 0 ? 0.01 : Double(size) * 8 / 10_000_000_000
            return .init(bytes: size, elapsed: seconds + 0.01, transfer: seconds, acknowledged: nil)
        }

        XCTAssertEqual(try XCTUnwrap(result.downloadMbps), 10_000, accuracy: 0.01)
        XCTAssertEqual(result.downloadQuality, .shortSample)
        XCTAssertEqual(result.uploadQuality, .shortSample)
    }

    func testVariableSamplesUseRepresentativeRateAndRetainQuality() async throws {
        var largeDownloadProbes = 0
        let result = try await NetworkBenchmark.run { upload, size in
            if size == 0 {
                return .init(bytes: 0, elapsed: 0.01, transfer: 0.01, acknowledged: nil)
            }
            if upload {
                return .init(bytes: size, elapsed: 1.1, transfer: nil, acknowledged: nil)
            }
            let mbps: Double
            if size == 8_000_000 {
                largeDownloadProbes += 1
                mbps = largeDownloadProbes == 1 ? 1_000 : 1_800
            } else {
                mbps = 900
            }
            let seconds = Double(size) * 8 / (mbps * 1_000_000)
            return .init(bytes: size, elapsed: seconds + 0.01, transfer: seconds, acknowledged: nil)
        }

        XCTAssertEqual(try XCTUnwrap(result.downloadMbps), 1_000, accuracy: 0.01)
        XCTAssertEqual(result.downloadQuality, .variableSamples)
        XCTAssertEqual(result.uploadQuality, .elapsedTiming)

        let decoded = try JSONDecoder().decode(NetworkResult.self, from: JSONEncoder().encode(result))
        XCTAssertEqual(decoded.downloadQuality, .variableSamples)
        XCTAssertEqual(decoded.uploadQuality, .elapsedTiming)
    }

    func testWrongByteCountIsNotUsedForBandwidth() async throws {
        let result = try await NetworkBenchmark.run { upload, size in
            let received = !upload && size > 0 ? size - 1 : size
            return .init(bytes: received, elapsed: 1.25, transfer: 1.1, acknowledged: nil)
        }
        XCTAssertNil(result.downloadMbps)
        XCTAssertNil(result.downloadQuality)
        XCTAssertNotNil(result.uploadMbps)
        XCTAssertEqual(result.issues, [.init(phase: .download, reason: .invalidResponse)])
    }

    func testCancellingAnInFlightProbeCancelsNetworkBenchmark() async {
        let started = expectation(description: "A transfer is in flight")
        let task = Task {
            try await NetworkBenchmark.run { _, _ in
                started.fulfill()
                try await Task.sleep(for: .seconds(30))
                throw URLError(.badServerResponse)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected prompt cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
#endif
