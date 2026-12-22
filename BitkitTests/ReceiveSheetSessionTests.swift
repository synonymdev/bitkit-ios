@testable import Bitkit
import XCTest

@MainActor
final class ReceiveSheetSessionTests: XCTestCase {
    func testReceiveSheetItemGetsFreshIdentityPerPresentation() {
        let sheets = SheetViewModel()

        sheets.showSheet(.receive)
        let firstID = sheets.receiveSheetItem?.id

        sheets.hideSheet(reason: "test")
        sheets.showSheet(.receive)
        let secondID = sheets.receiveSheetItem?.id

        XCTAssertNotNil(firstID)
        XCTAssertNotNil(secondID)
        XCTAssertNotEqual(firstID, secondID)
    }

    func testPaykitAndUsdtRoutesDoNotRequireInvoiceRefresh() {
        let draft = PaykitPaymentRequestDraft(
            amount: PaykitAmount(asset: .btc, atomic: 1000),
            note: "Lunch",
            expiresAt: Date(timeIntervalSince1970: 86400)
        )
        let target = PaykitPaymentRequestTarget(publicKey: "pubkycontact")
        let sent = PaykitSentRequest(
            id: UUID(), payer: target.publicKey, sats: 1000, note: "Lunch", createdAt: Date(), expiresAt: draft.expiresAt, invoice: nil,
            address: nil
        )
        let routes: [ReceiveRoute] = [
            .usdt,
            .requestOrPay(publicKey: target.publicKey),
            .paymentRequestRecipient(draft),
            .paymentRequestAmount(draft, target),
            .paymentRequestDetails(draft, target),
            .paymentRequestSent(sent),
        ]

        for route in routes {
            XCTAssertFalse(route.requiresInvoiceRefresh, "\(route)")
        }
    }

    func testReceiveRoutesRequireInvoiceRefresh() {
        let routes: [ReceiveRoute] = [
            .qr(tab: nil),
            .qr(tab: .spending),
            .qr(tab: .hardware),
            .edit(tab: .spending, onchainOnly: false),
            .edit(tab: .hardware, onchainOnly: true),
            .tag,
        ]

        for route in routes {
            XCTAssertTrue(route.requiresInvoiceRefresh, "\(route)")
        }
    }
}
