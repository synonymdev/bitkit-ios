@testable import Bitkit
import BitkitCore
import XCTest

/// The USDT send and receive amount screens continue only with what these accept.
final class UsdtAmountInputTests: XCTestCase {
    func testOnlyAmountsAboveZeroCanContinue() {
        for value in ["0", "0.", "0.00", "0.000000", "", ".", "1.0000001", "1.2.3", "abc"] {
            XCTAssertNil(UsdtAmountInput.atomic(value, decimalSeparator: "."), value)
            XCTAssertNil(UsdtAmountInput.normalized(value, decimalSeparator: "."), value)
        }
    }

    func testAmountsNormalizeToTheirCanonicalValue() {
        for (value, atomic, canonical): (String, UInt64, String) in [
            ("1.", 1_000_000, "1"), ("01.50", 1_500_000, "1.5"), ("0.000001", 1, "0.000001"), ("150.50", 150_500_000, "150.5"),
        ] {
            XCTAssertEqual(UsdtAmountInput.atomic(value, decimalSeparator: "."), atomic, value)
            XCTAssertEqual(UsdtAmountInput.normalized(value, decimalSeparator: "."), canonical, value)
        }
    }

    func testLocaleDecimalSeparatorIsAccepted() throws {
        XCTAssertEqual(UsdtAmountInput.atomic("1,5", decimalSeparator: ","), 1_500_000)
        XCTAssertEqual(UsdtAmountInput.atomic("1.5", decimalSeparator: ","), 1_500_000)
        XCTAssertEqual(UsdtAmountInput.normalized("01,50", decimalSeparator: ","), "1.5")
        XCTAssertEqual(try UsdtAmountInput.parse("2,25", decimalSeparator: ","), 2_250_000)
        XCTAssertNil(UsdtAmountInput.atomic("0,00", decimalSeparator: ","))
    }

    func testParseKeepsZeroAndThrowsOnInvalidAmounts() throws {
        XCTAssertEqual(try UsdtAmountInput.parse("0", decimalSeparator: "."), 0)
        XCTAssertThrowsError(try UsdtAmountInput.parse("1.2.3", decimalSeparator: "."))
    }
}
