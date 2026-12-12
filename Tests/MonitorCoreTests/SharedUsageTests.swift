import Foundation
import XCTest
@testable import MonitorCore

final class SharedUsageTests: XCTestCase {
    func testReceiptEncodingAndGroupTagsAreStable() throws {
        let group = try SharedUsageGroup(approvedNamespaceKey: Data(0..<32))
        let otherGroup = try SharedUsageGroup(approvedNamespaceKey: Data(32..<64))
        let digest = Data(32..<64)
        let day = try SharedUsageDay("2026-12-12")
        let counters = try SharedUsageCounters(input: 10, cached: 6, output: 7, reasoning: 2)
        let receipt = try group.receipt(sourceDigest: digest, utcDay: day, counters: counters)
        let otherReceipt = try otherGroup.receipt(sourceDigest: digest, utcDay: day, counters: counters)
        XCTAssertEqual(group.namespaceID.base64EncodedString(), "cwPNl6Xu61vYj2mouwEIGlhY3Mjyl7n17Ynvu751Vbk=")
        XCTAssertEqual(receipt.id.base64EncodedString(), "LxvK9xU4cv8WVKB341X9braZPibvlBo6FjnOC4e6eXo=")
        XCTAssertEqual(receipt.payloadTag.base64EncodedString(), "PJjMcyUBkIfXhCtGVaUGW0+Fsb3Pqbrp78X7rt8glY0=")
        XCTAssertNotEqual(receipt.id, otherReceipt.id)
        XCTAssertNotEqual(group.namespaceID, otherGroup.namespaceID)

        let data = try JSONEncoder().encode(receipt)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "utcDay", "counters", "payloadTag"])
        XCTAssertEqual(object["utcDay"] as? String, "2026-12-12")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(digest.base64EncodedString()))
        XCTAssertEqual(try JSONDecoder().decode(SharedUsageReceipt.self, from: data), receipt)
        XCTAssertThrowsError(try SharedUsageGroup(approvedNamespaceKey: Data([1]))) {
            XCTAssertEqual($0 as? SharedUsageError, .invalidNamespaceKey)
        }
        XCTAssertThrowsError(try group.receipt(sourceDigest: Data(), utcDay: day, counters: counters)) {
            XCTAssertEqual($0 as? SharedUsageError, .invalidSourceDigest)
        }
    }

    func testExactReceiptsCountOnceAcrossInputsAndDays() throws {
        let group = try SharedUsageGroup(approvedNamespaceKey: Data(0..<32))
        let firstDay = try SharedUsageDay("2026-12-12")
        let nextDay = try SharedUsageDay("2026-12-13")
        let counts = try SharedUsageCounters(input: 10, cached: 3, output: 4, reasoning: 2)
        let first = try receipt(1, firstDay, counts, group)
        let second = try receipt(2, firstDay, counts, group)
        let next = try receipt(3, nextDay, counts, group)
        let result = try group.reconcile([
            input(group, [first, first, next]),
            input(group, [first, second, next])
        ])
        XCTAssertEqual(result.acceptedReceiptCount, 3)
        XCTAssertEqual(result.rejectedReceiptCount, 0)
        XCTAssertTrue(result.quarantinedReceiptIDs.isEmpty)
        XCTAssertEqual(result.coverage, .receiptsOnly)
        XCTAssertEqual(result.verifiedTotalsByDay[firstDay], try SharedUsageCounters(input: 20, cached: 6, output: 8, reasoning: 4))
        XCTAssertEqual(result.verifiedTotalsByDay[nextDay], counts)
        XCTAssertEqual(result.verifiedTotalsByDay[firstDay]?.total, 28)
    }

    func testSignedDayAndCounterConflictsQuarantineAllCopiesInAnyOrder() throws {
        let group = try SharedUsageGroup(approvedNamespaceKey: Data(0..<32))
        let firstDay = try SharedUsageDay("2026-12-12")
        let nextDay = try SharedUsageDay("2026-12-13")
        let counts = try SharedUsageCounters(input: 10, cached: 3, output: 4, reasoning: 2)
        let different = try SharedUsageCounters(input: 10, cached: 4, output: 4, reasoning: 2)
        let first = try receipt(1, firstDay, counts, group)
        let movedDay = try receipt(1, nextDay, counts, group)
        let second = try receipt(2, firstDay, counts, group)
        let changedCounters = try receipt(2, firstDay, different, group)
        let unrelated = try receipt(3, nextDay, counts, group)
        let rows = [first, second, movedDay, changedCounters, first, unrelated]
        let result = try group.reconcile([input(group, rows)])
        let opposite = try group.reconcile([input(group, Array(rows.reversed()))])
        XCTAssertEqual(result, opposite)
        XCTAssertEqual(result.verifiedTotalsByDay, [nextDay: counts])
        XCTAssertEqual(result.acceptedReceiptCount, 1)
        XCTAssertEqual(result.quarantinedReceiptIDs, [first.id, second.id])
        XCTAssertEqual(result.coverage, .unknownHistory)
    }

    func testSeparatelyScopedInputsAndForgedPayloadsStayUnverified() throws {
        let group = try SharedUsageGroup(approvedNamespaceKey: Data(0..<32))
        let other = try SharedUsageGroup(approvedNamespaceKey: Data(32..<64))
        let day = try SharedUsageDay("2026-12-12")
        let counts = try SharedUsageCounters(input: 10, cached: 3, output: 4, reasoning: 2)
        let original = try receipt(1, day, counts, group)
        let foreign = try receipt(1, day, counts, other)
        XCTAssertThrowsError(try group.reconcile([input(group, [original]), input(other, [foreign])])) {
            XCTAssertEqual($0 as? SharedUsageError, .namespaceMismatch)
        }

        let encoded = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["counters"] = ["input": 12, "cached": 3, "output": 4, "reasoning": 2]
        let forged = try JSONDecoder().decode(SharedUsageReceipt.self, from: JSONSerialization.data(withJSONObject: object))
        let result = try group.reconcile([input(group, [forged, original, foreign])])
        XCTAssertEqual(result.acceptedReceiptCount, 1)
        XCTAssertEqual(result.rejectedReceiptCount, 2)
        XCTAssertTrue(result.quarantinedReceiptIDs.isEmpty)
        XCTAssertEqual(result.verifiedTotalsByDay, [day: counts])
        XCTAssertEqual(result.coverage, .unknownHistory)
    }

    func testUnknownHistoryAllowsOnlyVerifiedSubtotal() throws {
        let group = try SharedUsageGroup(approvedNamespaceKey: Data(0..<32))
        let day = try SharedUsageDay("2026-12-12")
        let counters = try SharedUsageCounters(input: 10, cached: 3, output: 4, reasoning: 2)
        let known = try receipt(1, day, counters, group)
        let result = try group.reconcile([
            input(group, [known]),
            input(group, [], coverage: .unknownHistory)
        ])
        XCTAssertEqual(result.coverage, .unknownHistory)
        XCTAssertEqual(result.verifiedTotalsByDay, [day: counters])
        XCTAssertEqual(try group.reconcile([]).coverage, .unknownHistory)
        XCTAssertTrue(try group.reconcile([input(group, [], coverage: .unknownHistory)]).verifiedTotalsByDay.isEmpty)
    }

    func testMalformedDaysCountersAndOverflowFailExplicitly() throws {
        for day in ["2025-02-29", "1900-02-29", "2026-12-32", "0000-01-01", "2026-12-12T00:00:00Z", "2026-1-01"] {
            XCTAssertThrowsError(try SharedUsageDay(day)) { XCTAssertEqual($0 as? SharedUsageError, .invalidDay) }
        }
        XCTAssertEqual(try SharedUsageDay("2000-02-29").value, "2000-02-29")
        XCTAssertThrowsError(try SharedUsageCounters(input: 1, cached: 2, output: 0, reasoning: 0)) {
            XCTAssertEqual($0 as? SharedUsageError, .invalidCounters)
        }
        let malformed = Data(#"{"input":1,"cached":0,"output":1,"reasoning":2}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(SharedUsageCounters.self, from: malformed))
        let group = try SharedUsageGroup(approvedNamespaceKey: Data(0..<32))
        let day = try SharedUsageDay("2026-12-12")
        let huge = try SharedUsageCounters(input: Int64.max, cached: 0, output: 0, reasoning: 0)
        let extra = try SharedUsageCounters(input: 0, cached: 0, output: 1, reasoning: 0)
        let rows = try [receipt(1, day, huge, group), receipt(2, day, extra, group)]
        XCTAssertThrowsError(try group.reconcile([input(group, rows)])) {
            XCTAssertEqual($0 as? SharedUsageError, .counterOverflow)
        }
    }

    private func receipt(_ seed: UInt8, _ day: SharedUsageDay, _ counters: SharedUsageCounters,
                         _ group: SharedUsageGroup) throws -> SharedUsageReceipt {
        try group.receipt(sourceDigest: Data(repeating: seed, count: 32), utcDay: day, counters: counters)
    }

    private func input(_ group: SharedUsageGroup, _ receipts: [SharedUsageReceipt],
                       coverage: SharedUsageCoverage = .receiptsOnly) -> SharedUsageInput {
        SharedUsageInput(namespaceID: group.namespaceID, receipts: receipts, coverage: coverage)
    }
}
