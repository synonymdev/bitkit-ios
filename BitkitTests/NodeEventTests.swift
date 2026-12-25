@testable import Bitkit
import LDKNode
import XCTest

final class NodeEventTests: XCTestCase {
    func testPaymentEventsKeepTheirFields() {
        XCTAssertEqual(
            payment(.paymentReceived(paymentId: "id", paymentHash: "hash", amountMsat: 1234, customRecords: [])),
            .received(paymentId: "id", paymentHash: "hash", amountMsat: 1234)
        )
        XCTAssertEqual(
            payment(.paymentSuccessful(paymentId: "id", paymentHash: "hash", paymentPreimage: "preimage", feePaidMsat: 5)),
            .successful(paymentId: "id", paymentHash: "hash", paymentPreimage: "preimage", feePaidMsat: 5)
        )
        XCTAssertEqual(
            payment(.paymentFailed(paymentId: "id", paymentHash: nil, reason: nil)),
            .failed(paymentId: "id", paymentHash: nil, reason: nil)
        )
    }

    func testEveryFailureReasonKeepsItsName() {
        let reasons: [LDKNode.PaymentFailureReason] = [
            .recipientRejected, .userAbandoned, .retriesExhausted, .paymentExpired, .routeNotFound, .unexpectedError,
            .unknownRequiredFeatures, .invoiceRequestExpired, .invoiceRequestRejected, .blindedPathCreationFailed,
        ]
        for reason in reasons {
            guard case let .failed(_, _, mapped?) = payment(.paymentFailed(paymentId: "id", paymentHash: "hash", reason: reason)) else {
                XCTFail("No reason for \(reason)")
                continue
            }
            XCTAssertEqual("\(mapped)", "\(reason)")
        }
    }

    func testAnEventThatSettlesNoPaymentIsPassedOnAsItIs() {
        let events: [LDKNode.Event] = [
            .paymentClaimable(paymentId: "id", paymentHash: "hash", claimableAmountMsat: 1, claimDeadline: nil, customRecords: []),
            .onchainTransactionReplaced(txid: "txid", conflicts: ["conflict"]),
        ]
        for event in events {
            guard case let .ldk(passed) = Bitkit.NodeEvent(ldk: event) else {
                XCTFail("\(event) became a payment outcome")
                continue
            }
            XCTAssertEqual(passed, event)
        }
    }

    private func payment(_ event: LDKNode.Event) -> Bitkit.PaymentEvent? {
        guard case let .payment(payment) = Bitkit.NodeEvent(ldk: event) else { return nil }
        return payment
    }
}
