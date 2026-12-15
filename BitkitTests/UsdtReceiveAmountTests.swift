@testable import Bitkit
import BitkitCore
import XCTest

final class UsdtReceiveAmountTests: XCTestCase {
    func testOnlyAmountsAboveZeroCanContinue() {
        for value in ["0", "0.", "0.00", "0.000000", "", ".", "1.0000001", "1.2.3", "abc"] {
            XCTAssertNil(UsdtReceiveAmountView.atomicAmount(value, decimalSeparator: "."), value)
        }
    }

    func testAmountsNormalizeToTheirCanonicalValue() throws {
        for (value, atomic, canonical): (String, UInt64, String) in [
            ("1.", 1_000_000, "1"), ("01.50", 1_500_000, "1.5"), ("0.000001", 1, "0.000001"), ("150.50", 150_500_000, "150.5"),
        ] {
            let parsed = try XCTUnwrap(UsdtReceiveAmountView.atomicAmount(value, decimalSeparator: "."), value)
            XCTAssertEqual(parsed, atomic, value)
            XCTAssertEqual(usdtFormatAmount(amount: parsed), canonical, value)
        }
    }

    func testLocaleDecimalSeparatorIsAccepted() {
        XCTAssertEqual(UsdtReceiveAmountView.atomicAmount("1,5", decimalSeparator: ","), 1_500_000)
        XCTAssertEqual(UsdtReceiveAmountView.atomicAmount("1.5", decimalSeparator: ","), 1_500_000)
        XCTAssertNil(UsdtReceiveAmountView.atomicAmount("0,00", decimalSeparator: ","))
    }
}
