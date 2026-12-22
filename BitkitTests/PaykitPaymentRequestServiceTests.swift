@testable import Bitkit
import XCTest

final class PaykitPaymentRequestServiceTests: XCTestCase {
    func testRecipientEmptyStateWaitsForFinishedDiscovery() {
        func state(_ query: String, _ status: PaykitPaymentRequestTargetsStatus, hasTargets: Bool = false) -> PaykitRecipientEmptyState? {
            PaykitRecipientEmptyState(hasRecipients: false, hasEligibleTargets: hasTargets, query: query, status: status)
        }
        XCTAssertNil(PaykitRecipientEmptyState(hasRecipients: true, hasEligibleTargets: true, query: "", status: .loading))
        XCTAssertNil(PaykitRecipientEmptyState(hasRecipients: true, hasEligibleTargets: true, query: "", status: .failed))
        XCTAssertEqual(state("", .loading), .loading)
        XCTAssertEqual(state("bob", .loading), .loading)
        XCTAssertEqual(state("", .failed), .failed)
        XCTAssertEqual(state("bob", .failed), .failed)
        XCTAssertEqual(state("bob", .failed, hasTargets: true), .noMatch)
        XCTAssertEqual(state("", .failed, hasTargets: true), .failed)
        XCTAssertEqual(state(" ", .loaded), .unavailable)
        XCTAssertEqual(state("bob", .loaded), .noMatch)
    }

    @MainActor
    func testRecipientsAreTheSavedContactsAndTheirStatusFollowsTheContactsLoad() {
        let manager = ContactsManager()
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .loading)
        XCTAssertEqual(manager.paymentRequestTargets, [])

        manager.loadErrorMessage = "failed"
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .failed)

        let publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.contacts = [PubkyContact(publicKey: publicKey, profile: .placeholder(publicKey: publicKey))]
        manager.hasLoaded = true
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .loaded)
        XCTAssertEqual(manager.paymentRequestTargets, [PaykitPaymentRequestTarget(publicKey: publicKey)])
        XCTAssertEqual(manager.paymentRequestTarget(publicKey: String(publicKey.dropFirst("pubky".count)))?.publicKey, publicKey)
    }

    func testAcceptedEndpointsAreTheOnesTheWalletCanBePaidAt() {
        let onchain = PaykitBitcoin.onchainIdentifiers()
        XCTAssertEqual(
            PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(canReceiveLightning: true, isUsdtEnabled: true),
            [PaykitBitcoin.lightningBolt11] + onchain + [PaykitUsdt.identifier]
        )
        XCTAssertEqual(
            PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(canReceiveLightning: false, isUsdtEnabled: false), onchain
        )
    }

    func testEachPaymentOptionNamesItsOwnEndpoints() {
        let available = PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(canReceiveLightning: true, isUsdtEnabled: true)
        XCTAssertEqual(PaykitPaymentOption.savings.endpoints(in: available), PaykitBitcoin.onchainIdentifiers())
        XCTAssertEqual(PaykitPaymentOption.spending.endpoints(in: available), [PaykitBitcoin.lightningBolt11])
        XCTAssertEqual(PaykitPaymentOption.usdt.endpoints(in: available), [PaykitUsdt.identifier])
    }
}
