@testable import Bitkit
import LDKNode
import XCTest

final class PaymentFailureMessageTests: XCTestCase {
    func testPaymentFailureReasonsMapToSendFailureMessages() {
        XCTAssertEqual(
            AppError(paymentFailureReason: .recipientRejected).localizedDescription,
            t("wallet__payment_recipient_rejected")
        )
        XCTAssertEqual(
            AppError(paymentFailureReason: .retriesExhausted).localizedDescription,
            t("wallet__payment_retries_exhausted")
        )
        XCTAssertEqual(
            AppError(paymentFailureReason: .routeNotFound).localizedDescription,
            t("wallet__payment_route_not_found")
        )
        XCTAssertEqual(
            AppError(paymentFailureReason: .paymentExpired).localizedDescription,
            t("wallet__payment_expired")
        )
    }

    func testUnmappedAndAbsentPaymentFailureReasonsFallBackToTheGenericMessage() {
        XCTAssertEqual(
            AppError(paymentFailureReason: .unexpectedError).localizedDescription,
            t("wallet__payment_failed_description")
        )
        XCTAssertEqual(
            AppError(paymentFailureReason: nil).localizedDescription,
            t("wallet__payment_failed_description")
        )
    }
}
