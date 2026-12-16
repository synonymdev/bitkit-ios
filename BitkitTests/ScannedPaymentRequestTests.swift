@testable import Bitkit
import BitkitCore
import XCTest

final class ScannedPaymentRequestTests: XCTestCase {
    private let invoice = PosNfcFixtures.squareInvoice

    func testSquareRequestIsKept() {
        XCTAssertEqual(invoice.count, 447)
        XCTAssertEqual(ScannedPaymentRequest.normalized(PosNfcFixtures.squareUri), PosNfcFixtures.squareUri)
        XCTAssertEqual(ScannedPaymentRequest.normalized(" LIGHTNING:LNTBS1P\n"), "LIGHTNING:LNTBS1P")
    }

    func testBip321RequestWithoutAddressBecomesItsLightningRequest() {
        XCTAssertEqual(ScannedPaymentRequest.normalized(PosNfcFixtures.bip321Uri), "lightning:\(invoice)")
        XCTAssertEqual(ScannedPaymentRequest.normalized("BITCOIN:?LIGHTNING=\(invoice)"), "lightning:\(invoice)")
        XCTAssertEqual(
            ScannedPaymentRequest.normalized("bitcoin:?amount=0.0000799&lightning=\(invoice)&creq=x"),
            "lightning:\(invoice)"
        )
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?lno=lno1qgsq"), "lightning:lno1qgsq")
    }

    func testRequestWithRequiredParameterIsKept() {
        let required = "bitcoin:?lightning=\(invoice)&req-pop=callback%3a"
        XCTAssertEqual(ScannedPaymentRequest.normalized(required), required)
        let uppercase = "BITCOIN:?REQ-FOO=bar&LIGHTNING=\(invoice)"
        XCTAssertEqual(ScannedPaymentRequest.normalized(uppercase), uppercase)
        for empty in ["bitcoin:?lightning=\(invoice)&req-foo=", "bitcoin:?lightning=\(invoice)&req-foo"] {
            XCTAssertEqual(ScannedPaymentRequest.normalized(empty), empty)
        }
    }

    func testRequestWithARepeatedParameterIsKept() {
        for repeated in [
            "bitcoin:?amount=0.01&AMOUNT=0.02&lightning=\(invoice)",
            "bitcoin:?lightning=\(invoice)&amount=0.0000799&amount=0.0000799",
            // Valid BIP 321, but which invoice to pay is not chosen here.
            "bitcoin:?lightning=\(invoice)&lightning=\(invoice)",
            "bitcoin:?amount=&amount=0.02&lightning=\(invoice)",
            "bitcoin:?label=a&lightning=\(invoice)&Label=a",
            "bitcoin:?message=a&message=b&lightning=\(invoice)",
            "bitcoin:?pop=a%3a&pop=b%3a&lightning=\(invoice)",
        ] {
            XCTAssertEqual(ScannedPaymentRequest.normalized(repeated), repeated)
        }
    }

    func testRequestRepeatingAnOptionalExtensionIsUnwrapped() {
        XCTAssertEqual(
            ScannedPaymentRequest.normalized("bitcoin:?x-shop=a&lightning=\(invoice)&X-SHOP=b&amount=0.0000799"),
            "lightning:\(invoice)"
        )
    }

    func testRepeatedOffersBesideOneInvoiceAreSkipped() {
        let offers = "lno=lno1qgsqvgnwgcg35z6ee2h3yczraddm72xrfua9uve2rlrm9deu7xyfzr&LNO=lno1pqps7sjqpgt"
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?\(offers)&lightning=\(invoice)"), "lightning:\(invoice)")
        XCTAssertTrue(ScannerManager.isNearbyPaymentRequest(ScannedPaymentRequest.normalized("bitcoin:?lightning=\(invoice)&\(offers)")))
        // Offers alone are still refused over Bluetooth.
        XCTAssertFalse(ScannerManager.isNearbyPaymentRequest(ScannedPaymentRequest.normalized("bitcoin:?\(offers)")))
    }

    func testScannerRejectsARepeatedParameter() async {
        await assertScannerRejects("bitcoin:?amount=0.01&AMOUNT=0.02&lightning=\(invoice)")
    }

    func testRequestWithAnEmptyAmountIsKept() {
        for empty in ["bitcoin:?amount=&lightning=\(invoice)", "bitcoin:?lightning=\(invoice)&amount"] {
            XCTAssertEqual(ScannedPaymentRequest.normalized(empty), empty)
        }
    }

    func testRequestWhoseAmountTheInvoiceDoesNotStateIsKept() {
        XCTAssertEqual(
            ScannedPaymentRequest.normalized("bitcoin:?amount=0.000799&lightning=\(invoice)"),
            "bitcoin:?amount=0.000799&lightning=\(invoice)"
        )
        XCTAssertEqual(
            ScannedPaymentRequest.normalized("bitcoin:?amount=0.00007990&lightning=\(invoice)"),
            "lightning:\(invoice)"
        )
        let amountless = "lnbcrt1pjqwerty"
        XCTAssertEqual(
            ScannedPaymentRequest.normalized("bitcoin:?amount=0.0001&lightning=\(amountless)"),
            "bitcoin:?amount=0.0001&lightning=\(amountless)"
        )
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?lightning=\(amountless)"), "lightning:\(amountless)")
        XCTAssertEqual(
            ScannedPaymentRequest.normalized("bitcoin:?amount=0.0025&lightning=lnbcrt2500u1pjq"),
            "lightning:lnbcrt2500u1pjq"
        )
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?amount=x&lightning=\(invoice)"), "bitcoin:?amount=x&lightning=\(invoice)")
    }

    func testRequestWithAMalformedAmountIsKept() {
        for amount in ["0.0000799BTC", "0.0000799,50", "0.0000799.0", "-0.0000799", ".", "0x1"] {
            let request = "bitcoin:?amount=\(amount)&lightning=\(invoice)"
            XCTAssertEqual(ScannedPaymentRequest.normalized(request), request, amount)
        }
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?amount=.0000799&lightning=\(invoice)"), "lightning:\(invoice)")
    }

    func testScannerRejectsAnAmountTheInvoiceDoesNotState() async {
        await assertScannerRejects("bitcoin:?amount=0.000799&lightning=\(invoice)")
    }

    func testScannerRefusesAddresslessRequestsItCannotRewrite() {
        for request in [
            "bitcoin:?amount=0.000799&lightning=\(invoice)",
            "bitcoin:?amount=0.0000799BTC&lightning=\(invoice)",
            "bitcoin:?amount=0.0001&lightning=lnbcrt1pjqwerty",
            "bitcoin:?lightning=\(invoice)&lightning=\(invoice)",
            "lightning:bitcoin:?amount=0.000799&lightning=\(invoice)",
        ] {
            XCTAssertTrue(ScannedPaymentRequest.isRefused(request), request)
        }
        for request in ["bitcoin:?amount=0.00007990&lightning=\(invoice)", "bitcoin:?lightning=\(invoice)", "lightning:\(invoice)"] {
            XCTAssertFalse(ScannedPaymentRequest.isRefused(request), request)
        }
    }

    private func assertScannerRejects(_ request: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let decoded = try await ScanPaymentOperations.decodeScanned(ScannedPaymentRequest.normalized(request))
            XCTFail("Decoded \(decoded)", file: file, line: line)
        } catch {}
    }

    func testOtherBitcoinRequestsAreKept() {
        let unified = "bitcoin:bc1qtest?lightning=lnbc1"
        XCTAssertEqual(ScannedPaymentRequest.normalized(unified), unified)
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?amount=0.001"), "bitcoin:?amount=0.001")
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?lightning="), "bitcoin:?lightning=")
    }

    func testRequiredParameterIsFoundBehindALightningScheme() {
        let request = "bitcoin:bcrt1qtest?amount=0.001&req-pop=callback%3a"
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter(request))
        // The scanner strips `lightning:` before decoding, so the wrapped request is checked as a Bitcoin one.
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("lightning:\(request)"))
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("LIGHTNING:\(request)"))
        for wrapped in ["bitkit://\(request)", "bitkit://lightning:\(request)", "lightning:lightning:\(request)", "lnurl:lightning:\(request)"] {
            XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter(wrapped), wrapped)
        }
        XCTAssertFalse(ScannedPaymentRequest.hasRequiredParameter("lightning:bitcoin:bcrt1qtest?amount=0.001"))
        XCTAssertFalse(ScannedPaymentRequest.hasRequiredParameter("bitkit://bitcoin:bcrt1qtest?amount=0.001"))
        XCTAssertFalse(ScannedPaymentRequest.hasRequiredParameter("https://pay.example.com/lnurlp?req-x=1"))
    }

    func testRequiredParameterIsFoundBehindAnInnerBitkitScheme() {
        // The decoder deletes every `bitkit://` in a deep link, which can turn a key into `req-`.
        let address = "bitkit://bitcoin:bcrt1qtest?amount=0.001"
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("\(address)&bitkit://req-pop=callback"))
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("\(address)&rebitkit://q-pop=callback"))
        // The decoder deletes only lowercase `bitkit://`, so a mixed-case one stays part of an optional key.
        XCTAssertFalse(ScannedPaymentRequest.hasRequiredParameter("bitkit://bitkit://bitcoin:bcrt1qtest?REBITKIT://Q-POP=callback"))
        XCTAssertFalse(ScannedPaymentRequest.hasRequiredParameter("\(address)&reBitkit://q-x=1"))
        // The decoder deletes them again while the text starts with `bitkit://`, so a nested one is removed too.
        let required = "bitcoin:bcrt1qtest?amount=0.001&req-pop=x"
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("bitkit://bitbitkit://kit://\(required)"))
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("bitkit://lightning:bitbitkit://kit://\(required)"))
        // Once the text starts with `bitcoin:` the decoder deletes nothing more, so this key is not `req-`.
        let payable = "bitcoin:bcrt1qtest?amount=0.001&bitbitkit://kit://req-pop=x"
        XCTAssertFalse(ScannedPaymentRequest.hasRequiredParameter(payable))
        XCTAssertFalse(ScannedPaymentRequest.hasRequiredParameter("bitkit://\(payable)"))
    }

    /// A combining mark right after `?` or `&` joins the delimiter into a larger `Character`; bitkit-core still splits
    /// on it.
    func testDelimiterFollowedByACombiningMarkStillSplitsTheQuery() {
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("bitcoin:bcrt1qtest?\u{301}&req-pop=x"))
        XCTAssertTrue(ScannedPaymentRequest.hasRequiredParameter("bitcoin:bcrt1qtest?amount=0.001&\u{301}&req-pop=x"))
        XCTAssertEqual(ScannedPaymentRequest.normalized("bitcoin:?lightning=\(invoice)&\u{301}"), "lightning:\(invoice)")
    }
}
