#if os(macOS)
import Foundation
import XCTest
@testable import MonitorCore

final class CopilotQuotaTests: XCTestCase {
    func testParseEntitlementsWithoutGuessingPlanOrDuration() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let quota = try CopilotQuota.parse(Data(#"""
            {"status":"ok","snapshots":{
                "premium_interactions":{"entitlementRequests":100,"remainingPercentage":62.5,"resetDate":"2027-02-01T00:00:00.000Z"},
                "completions":{"entitlementRequests":-1,"remainingPercentage":100},
                "chat":{"entitlementRequests":25,"remainingPercentage":0},
                "invalid_percent":{"entitlementRequests":50,"remainingPercentage":120},
                "invalid key":{"entitlementRequests":50,"remainingPercentage":100}
            }}
            """#.utf8), now: now)
        XCTAssertNil(quota.plan)
        XCTAssertEqual(quota.fetchedAt, now)
        XCTAssertEqual(quota.buckets.map(\.id), ["chat", "completions", "premium_interactions"])
        XCTAssertEqual(quota.buckets[0].windows.first?.remaining, 0)
        XCTAssertTrue(quota.buckets[1].windows.isEmpty)
        let premium = try XCTUnwrap(quota.buckets[2].windows.first)
        XCTAssertEqual(premium.remaining, 62.5, accuracy: 0.001)
        XCTAssertEqual(premium.reset, ISO8601DateFormatter().date(from: "2027-02-01T00:00:00Z"))
        XCTAssertNil(premium.windowDurationMins)
    }

    func testRefusesMissingOrMalformedQuota() throws {
        let failures: [(String, CopilotQuotaError)] = [
            (#"{"status":"unsupported"}"#, .unsupportedSDK),
            (#"{"status":"timedOut"}"#, .timedOut),
            (#"{"status":"failed"}"#, .queryFailed),
            (#"{"status":"ok"}"#, .invalidResponse),
            (#"{"status":"ok","snapshots":[]}"#, .invalidResponse),
            (#"{"status":"ok","snapshots":{"chat":{}}}"#, .invalidResponse)
        ]
        for (reply, expected) in failures {
            XCTAssertThrowsError(try CopilotQuota.parse(Data(reply.utf8))) { error in
                XCTAssertEqual(error as? CopilotQuotaError, expected)
            }
        }
        XCTAssertThrowsError(try CopilotQuota(configuration: .init(
            nodePath: "node", sdkPath: "/missing/sdk", cliPath: "/usr/bin/false"
        )).readQuota()) { error in
            XCTAssertEqual(error as? CopilotQuotaError, .prerequisitesMissing)
        }
    }

    func testValidEmptyBucketMapReportsNoQuotaAvailable() {
        XCTAssertThrowsError(try CopilotQuota.parse(Data(#"{"status":"ok","snapshots":{}}"#.utf8))) { error in
            XCTAssertEqual(error as? CopilotQuotaError, .noQuotaAvailable)
        }
    }

    func testNodeAdapterUsesOnlyAccountQuotaWithStdIOAndTelemetryDisabled() async throws {
        let manager = FileManager.default
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let candidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node"] + path.split(separator: ":")
            .filter { $0.hasPrefix("/") }.map { String($0) + "/node" }
        guard let node = candidates.first(where: manager.isExecutableFile(atPath:)) else {
            throw XCTSkip("Node.js is unavailable for exercising the optional SDK adapter")
        }
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try LocalStore.ensurePrivateDirectory(directory)
        defer { try? manager.removeItem(at: directory) }
        let dist = directory.appendingPathComponent("dist", isDirectory: true)
        try LocalStore.ensurePrivateDirectory(dist)
        let manifest = directory.appendingPathComponent("package.json")
        let entry = dist.appendingPathComponent("index.cjs")

        let fixture = #"""
            const assert = require("node:assert/strict");
            exports.RuntimeConnection = {
                forSpawnedStdio(options) {
                    assert.equal(options.path, "/usr/bin/false");
                    assert(options.args.includes("--disable-client-telemetry"));
                    assert.equal(options.workingDirectory, process.cwd());
                    assert.equal(process.env.COPILOT_AUTO_UPDATE, "false");
                    assert.equal(process.env.COPILOT_TELEMETRY_DISABLED, "true");
                    return { kind: "spawned-stdio" };
                }
            };
            exports.CopilotClient = class {
                constructor(options) {
                    assert.equal(options.runtime.kind, "spawned-stdio");
                    assert.equal(options.github.useLoggedInUser, true);
                    this.rpc = { account: { getQuota(args) {
                        assert.deepEqual(args, {});
                        return {
                            userId: "synthetic-account",
                            quotaSnapshots: { chat: {
                                entitlementRequests: 50, remainingPercentage: 70,
                                email: "synthetic@example.invalid"
                            }}
                        };
                    } } };
                }
                async start() {}
                async forceStop() {}
            };
            """#
        try fixture.write(to: entry, atomically: true, encoding: .utf8)
        try #"{"name":"@microsoft/copilot-sdk","repository":{"url":"git+https://github.com/github/copilot-agent-runtime.git"},"exports":{"require":"./dist/index.cjs"}}"#
            .write(to: manifest, atomically: true, encoding: .utf8)
        let provider = CopilotQuota(configuration: .init(nodePath: node, sdkPath: directory.path, cliPath: "/usr/bin/false"))
        let quota = try await provider.readQuotaCancellable()
        XCTAssertEqual(quota.buckets.map(\.id), ["chat"])
        XCTAssertEqual(quota.buckets.first?.windows.first?.remaining, 70)

        try #"{"name":"@microsoft/copilot-sdk","repository":{"url":"https://example.invalid/copilot-sdk"},"exports":{"require":"./dist/index.cjs"}}"#
            .write(to: manifest, atomically: true, encoding: .utf8)
        do {
            _ = try await provider.readQuotaCancellable()
            XCTFail("Expected the wrong package repository to be rejected")
        } catch {
            XCTAssertEqual(error as? CopilotQuotaError, .unsupportedSDK)
        }
    }
}
#endif
