@testable import Bitkit
import XCTest

/// The paired step says funds were found only when the wallet has a balance.
final class HwPairedViewTests: XCTestCase {
    func testPairedCopyClaimsFundsOnlyWithABalance() {
        XCTAssertEqual(HwPairedView.textKey(isPassphraseWallet: false, balanceSats: 1), "hardware__paired_text")
        XCTAssertEqual(HwPairedView.textKey(isPassphraseWallet: false, balanceSats: 0), "hardware__paired_text_empty")
    }

    func testPassphrasePairedCopyClaimsFundsOnlyWithABalance() {
        XCTAssertEqual(HwPairedView.textKey(isPassphraseWallet: true, balanceSats: 1), "hardware__passphrase_paired_text")
        XCTAssertEqual(HwPairedView.textKey(isPassphraseWallet: true, balanceSats: 0), "hardware__passphrase_paired_text_empty")
    }

    func testABalanceNotReportedYetIsBeingCheckedRatherThanEmpty() {
        XCTAssertEqual(
            HwPairedView.textKey(isPassphraseWallet: false, balanceSats: 0, isBalanceLoaded: false),
            "hardware__paired_text_loading"
        )
        XCTAssertEqual(
            HwPairedView.textKey(isPassphraseWallet: true, balanceSats: 0, isBalanceLoaded: false),
            "hardware__passphrase_paired_text_loading"
        )
    }

    func testPassphraseHeadingClaimsFundsOnlyWithABalance() {
        XCTAssertEqual(HwPairedView.passphraseHeaderKey(balanceSats: 1), "hardware__passphrase_paired_header")
        XCTAssertEqual(HwPairedView.passphraseHeaderKey(balanceSats: 0), "hardware__passphrase_paired_header_empty")
    }

    func testEveryPairedKeyIsTranslated() {
        for key in [
            "hardware__paired_text",
            "hardware__paired_text_empty",
            "hardware__passphrase_paired_text",
            "hardware__passphrase_paired_text_empty",
            "hardware__paired_text_loading",
            "hardware__passphrase_paired_text_loading",
            "hardware__passphrase_paired_header",
            "hardware__passphrase_paired_header_empty",
        ] {
            XCTAssertNotEqual(t(key), key, key)
        }
    }
}
