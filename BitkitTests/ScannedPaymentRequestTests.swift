@testable import Bitkit
import BitkitCore
import XCTest

final class ScannedPaymentRequestTests: XCTestCase {
    private let invoice = PosNfcFixtures.squareInvoice

    /// Manual entry does not wait for the on-chain fee rate for these.
    func testInputsOnlyLightningCanPayAreToldBeforeDecoding() {
        for input in [invoice, invoice.uppercased(), "LNURL1DP68GURN8GHJ7", "alice@example.com"] {
            XCTAssertTrue(ScannedPaymentRequest.isPaidByLightningOnly(input), input)
        }
        for input in [
            "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk",
            "bitcoin:bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk?lightning=\(invoice)",
            "bitcoin:?lightning=\(invoice)",
            "https://example.com/?lightning=lnurl1dp68gurn8ghj7",
        ] {
            XCTAssertFalse(ScannedPaymentRequest.isPaidByLightningOnly(input), input)
        }
    }

    func testAddresslessRequestsAreLeftToTheDecoder() {
        for request in [
            PosNfcFixtures.bip321Uri,
            "BITCOIN:?LIGHTNING=\(invoice)",
            "bitcoin:?amount=0.000799&lightning=\(invoice)",
            "bitcoin:?lightning=\(invoice)&lightning=\(invoice)",
            "lightning:bitcoin:?amount=0.000799&lightning=\(invoice)",
        ] {
            XCTAssertFalse(ScannedPaymentRequest.isRefused(request), request)
        }
    }

    func testDecoderPaysAnAddresslessRequestItsInvoiceStates() async throws {
        for request in [PosNfcFixtures.bip321Uri, "bitcoin:?amount=0.0000799&lightning=\(invoice)&creq=x"] {
            guard case let .lightning(decoded) = try await ScanPaymentOperations.decodeScanned(request) else {
                return XCTFail("Not decoded as Lightning: \(request)")
            }
            XCTAssertEqual(decoded.amountSatoshis, 7990, request)
        }
    }

    func testDecoderRejectsAnAddresslessRequestItsInvoiceDoesNotState() async {
        for request in [
            "bitcoin:?amount=0.000799&lightning=\(invoice)",
            "bitcoin:?amount=0.0000799BTC&lightning=\(invoice)",
            "bitcoin:?amount=0.01&AMOUNT=0.02&lightning=\(invoice)",
            "bitcoin:?lightning=\(invoice)&req-pop=callback%3a",
        ] {
            do {
                let decoded = try await ScanPaymentOperations.decodeScanned(request)
                XCTFail("Decoded \(decoded) from \(request)")
            } catch {}
        }
    }

    func testAddresslessRequestWithoutAnInvoiceIsFound() {
        for request in [
            "bitcoin:?lightning=lnurl1dp68gurn8ghj7",
            "BITCOIN:?LIGHTNING=LNURL1DP68GURN8GHJ7&lightning=\(invoice)",
            "bitcoin:?lno=lno1qgsq",
            "bitcoin:?amount=0.001",
            "bitcoin:?lightning=",
            "lightning:bitcoin:?lightning=alice@example.com",
        ] {
            XCTAssertTrue(ScannedPaymentRequest.isAddresslessWithoutInvoice(request), request)
        }
        for request in [
            PosNfcFixtures.bip321Uri,
            "bitcoin:?lightning=&lightning=\(invoice)",
            "bitcoin:?lightning=\(invoice)&lightning=lnurl1dp68gurn8ghj7",
            "bitcoin:?lno=lno1qgsq&LIGHTNING=\(invoice.uppercased())",
            "bitcoin:bcrt1qtest?lightning=lnurl1dp68gurn8ghj7",
            "bitcoin:?bcrt=bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk&lightning=lnurl1dp68gurn8ghj7",
            "lightning:\(invoice)",
        ] {
            XCTAssertFalse(ScannedPaymentRequest.isAddresslessWithoutInvoice(request), request)
        }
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
        XCTAssertFalse(ScannedPaymentRequest.isAddresslessWithoutInvoice("bitcoin:?\u{301}&lightning=\(invoice)"))
    }
}
