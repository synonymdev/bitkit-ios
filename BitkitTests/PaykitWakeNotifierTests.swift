@testable import Bitkit
import Paykit
import XCTest

final class PaykitWakeNotifierTests: XCTestCase {
    private let identity = "identity"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "PaykitWakeNotifierTests")
        defaults.removePersistentDomain(forName: "PaykitWakeNotifierTests")
    }

    private func request(_ hash: UInt8, status: OneTimeRequestStatus = .open) -> PaykitIncomingRequest {
        PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 9, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([3]),
                amount: Amount(asset: PaykitBitcoin.asset, value: "0.000015"), paymentReference: "Coffee", label: nil,
                proposalExpiresAtMs: nil, status: status, held: nil, manualOnly: false, divergent: false, receipt: nil
            ),
            payee: "payee"
        )
    }

    private func notifier(_ incoming: [PaykitIncomingRequest]?, shown: Set<RequestId> = []) -> PaykitWakeNotifier {
        var notifier = PaykitWakeNotifier(openForWake: { incoming }, shown: { _ in shown })
        notifier.defaults = defaults
        return notifier
    }

    func testOnlyPayableRequestsNeitherShownNorNotifiedAreNew() {
        let open = request(1), shown = request(2), notified = request(3), paid = request(4, status: .paid)

        let fresh = PaykitWakeNotifier.fresh(
            [open, shown, notified, paid], shown: [shown.id], notified: [PaykitWakeNotifier.key(notified.id)]
        )

        XCTAssertEqual(fresh.map(\.id), [open.id])
    }

    func testARequestIsNotifiedOnceAcrossWakes() async {
        let first = await notifier([request(1)]).newRequests(identity: identity)
        let second = await notifier([request(1), request(2)]).newRequests(identity: identity)

        XCTAssertEqual(first.map(\.id), [request(1).id])
        XCTAssertEqual(second.map(\.id), [request(2).id])
    }

    func testAWakeThatCannotOpenTheWalletNotifiesNothingAndKeepsTheList() async {
        _ = await notifier([request(1)]).newRequests(identity: identity)

        let closed = await notifier(nil).newRequests(identity: identity)
        let again = await notifier([request(1)]).newRequests(identity: identity)

        XCTAssertTrue(closed.isEmpty)
        XCTAssertTrue(again.isEmpty, "A wake that read nothing forgets no notified request")
    }

    @MainActor
    func testTheRelayRetryWaitFollowsTheRelayWithinTheCap() {
        XCTAssertEqual(PaykitPushRegistration.relayRetryDelay(retryAfterMs: nil), .seconds(30))
        XCTAssertEqual(PaykitPushRegistration.relayRetryDelay(retryAfterMs: 5000), .seconds(5))
        XCTAssertEqual(PaykitPushRegistration.relayRetryDelay(retryAfterMs: 5_000_000), .seconds(3600))
    }
}
