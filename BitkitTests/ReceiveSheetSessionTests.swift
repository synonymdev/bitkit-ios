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

    func testUsdtRouteDoesNotRequireInvoiceRefresh() {
        XCTAssertFalse(ReceiveRoute.usdt.requiresInvoiceRefresh)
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
