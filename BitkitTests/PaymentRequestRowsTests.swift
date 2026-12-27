@testable import Bitkit
import Foundation
import XCTest

@MainActor
final class PaymentRequestRowsTests: XCTestCase {
    func testTheOpenRequestsAreBuiltBeforeTheHistory() {
        let open = entries(3, createdAt: .now)
        let ended = entries(10, createdAt: .now)

        let rows = PaymentRequestsView.Rows(active: open, history: ended, limit: 5)

        XCTAssertEqual(rows.active.map(\.id), open.map(\.id))
        XCTAssertEqual(rows.history.flatMap(\.requests).map(\.id), ended.prefix(2).map(\.id))
        XCTAssertTrue(rows.hasMore)
    }

    func testMoreOpenRequestsThanTheLimitLeaveNoHistory() {
        let open = entries(3, createdAt: .now)

        let rows = PaymentRequestsView.Rows(active: open, history: entries(1, createdAt: .now), limit: 2)

        XCTAssertEqual(rows.active.map(\.id), open.prefix(2).map(\.id))
        XCTAssertTrue(rows.history.isEmpty)
        XCTAssertTrue(rows.hasMore)
    }

    func testTheCutWithinASectionKeepsItsHeading() {
        let longAgo = Date(timeIntervalSince1970: 0)
        let ended = entries(2, createdAt: .now) + entries(3, createdAt: longAgo)

        let rows = PaymentRequestsView.Rows(active: [], history: ended, limit: 3)

        XCTAssertEqual(
            rows.history.map(\.title),
            [DateFormatterHelpers.getActivityGroupHeader(for: .now), DateFormatterHelpers.getActivityGroupHeader(for: longAgo)]
        )
        XCTAssertEqual(rows.history.map(\.requests.count), [2, 1])
        XCTAssertTrue(rows.hasMore)
    }

    func testAllRowsLeaveNothingToAskFor() {
        let rows = PaymentRequestsView.Rows(active: entries(2, createdAt: .now), history: entries(3, createdAt: .now), limit: 5)

        XCTAssertEqual(rows.active.count + rows.history.flatMap(\.requests).count, 5)
        XCTAssertFalse(rows.hasMore)
    }

    private func entries(_ count: Int, createdAt: Date) -> [PaymentRequestEntry] {
        (0 ..< count).map { _ in
            .sent(PaykitSentRequest(
                id: UUID(), payer: "pubkypayer", sats: 1, note: "", createdAt: createdAt, expiresAt: nil, invoice: nil, address: nil, status: .paid
            ))
        }
    }
}
