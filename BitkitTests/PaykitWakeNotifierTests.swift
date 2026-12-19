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

    private func wake(_ incoming: [PaykitIncomingRequest]?, delivering: Bool = true) async -> [RequestId] {
        let notifier = notifier(incoming)
        guard let (fresh, listed) = await notifier.newRequests(identity: identity) else { return [] }
        notifier.markNotified(delivering ? fresh : [], listed: listed, identity: identity)
        return fresh.map(\.id)
    }

    func testARequestIsNotifiedOnceAcrossWakes() async {
        let first = await wake([request(1)])
        let second = await wake([request(1), request(2)])

        XCTAssertEqual(first, [request(1).id])
        XCTAssertEqual(second, [request(2).id])
    }

    func testAWakeThatCannotOpenTheWalletNotifiesNothingAndKeepsTheList() async {
        _ = await wake([request(1)])

        let closed = await wake(nil)
        let again = await wake([request(1)])

        XCTAssertTrue(closed.isEmpty)
        XCTAssertTrue(again.isEmpty, "A wake that read nothing forgets no notified request")
    }

    func testARequestWhoseAlertWasNotHandedOverAlertsNextTime() async {
        _ = await wake([request(1)], delivering: false)

        let next = await wake([request(1)])

        XCTAssertEqual(next, [request(1).id])
    }

    func testSignOutAndWipeForgetTheNotifiedRequests() async {
        _ = await wake([request(1)])

        PaykitWakeNotifier.forgetAll(defaults: defaults)

        let again = await wake([request(1)])

        XCTAssertEqual(again, [request(1).id])
    }

    func testTheExtensionReadsTheUsdtSettingTheAppRecorded() {
        XCTAssertFalse(PaykitWakeNotifier.includesUsdt(defaults: defaults))

        PaykitWakeNotifier.recordIncludesUsdt(true, defaults: defaults)

        XCTAssertTrue(PaykitWakeNotifier.includesUsdt(defaults: defaults))
    }
}
