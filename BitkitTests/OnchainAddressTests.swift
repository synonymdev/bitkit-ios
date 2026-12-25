@testable import Bitkit
import XCTest

final class OnchainAddressTests: XCTestCase {
    func testTheCaseOfASegwitAddressSaysNothing() {
        for address in ["bc1qtest", "tb1ptest", "bcrt1qtest"] {
            XCTAssertTrue(Bitkit.OnchainAddress.isSame(address, address.uppercased()), address)
            XCTAssertFalse(Bitkit.OnchainAddress.isSame(address, address + "q"), address)
        }
    }

    func testTheCaseOfAnOlderAddressCounts() {
        for address in ["mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn", "2MzQwSSnBHWHqSAqtTVQ6v47XtaisrJa1Vc", "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] {
            XCTAssertTrue(Bitkit.OnchainAddress.isSame(address, address))
            XCTAssertFalse(Bitkit.OnchainAddress.isSame(address, address.lowercased()), address)
        }
    }
}
