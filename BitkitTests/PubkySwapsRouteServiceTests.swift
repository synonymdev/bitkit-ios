@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class PubkySwapsRouteServiceTests: XCTestCase {
    private let provider = "pubky" + String(repeating: "a", count: 52)
    private let contact = String(repeating: "b", count: 52)

    func testCandidatesPutConfiguredProvidersFirstAndAskEachKeyOnce() {
        let providerContact = String(provider.dropFirst("pubky".count))
        XCTAssertEqual(
            PubkySwapsRouteService.candidates(contacts: [contact, providerContact, contact], providers: [provider]),
            [provider, contact]
        )
    }

    /// Which payments a listed swap is checked against. A failed row alone gives none, and the hashes that an earlier version
    /// kept of the node's sends have no amount.
    func testTheSentPaymentsAreSparksAndThePaidOrPendingRows() {
        let hashes = (1 ... 6).map { String(repeating: String($0), count: 64) }
        func spark(_ index: Int, _ status: LDKNode.PaymentStatus) -> Bitkit.ChannelFreeRailPayment {
            .init(paymentHash: hashes[index], direction: .outbound, status: status, preimage: nil, amountSats: 700)
        }
        let rows = [
            StoredLightningPaymentsTests.row(id: hashes[0], status: .succeeded),
            StoredLightningPaymentsTests.row(id: hashes[1], status: .pending),
            StoredLightningPaymentsTests.row(id: hashes[2], status: .failed),
            StoredLightningPaymentsTests.row(id: hashes[4], status: .pending),
            StoredLightningPaymentsTests.row(id: "a USDT send", status: .succeeded),
        ]

        let sent = PubkySwapsRouteService.sentPayments(spark: [spark(3, .succeeded), spark(4, .failed), spark(5, .pending)], stored: rows)

        XCTAssertEqual(sent.map(\.paymentHashHex), [hashes[0], hashes[1], hashes[3], hashes[5]])
        XCTAssertEqual(sent.map(\.settled), [true, false, true, false])
        XCTAssertEqual(sent.map(\.amountSat), [1000, 1000, 700, 700])
    }
}
