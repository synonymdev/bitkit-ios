@testable import Bitkit
import BitkitCore
import Foundation
import Paykit
import XCTest

@MainActor
final class PaykitSubscriptionsModelTests: XCTestCase {
    /// Answers each `incomingRequests` call with the next list; the first call waits until released, when it holds.
    private actor FakeHost: PaykitRequestsHost {
        private var answers: [[PaykitIncomingRequest]]
        private let sent: [PaykitSentRequest]
        private var held: CheckedContinuation<Void, Never>?
        private var holdsFirst: Bool
        private(set) var calls = 0

        init(answers: [[PaykitIncomingRequest]], sent: [PaykitSentRequest] = [], holdsFirst: Bool = true) {
            self.answers = answers
            self.sent = sent
            self.holdsFirst = holdsFirst
        }

        func release() {
            held?.resume()
            held = nil
        }

        func incomingRequests() async throws -> [PaykitIncomingRequest] {
            calls += 1
            let answer = answers.removeFirst()
            if holdsFirst {
                holdsFirst = false
                await withCheckedContinuation { held = $0 }
            }
            return answer
        }

        func pay(_: RequestId, plan _: PaykitPaymentPlan, confirmed _: [PaymentRefusal]) async throws -> PaykitPayResult {
            throw PaykitRequestsError.walletUnavailable
        }

        func decline(_: RequestId) async throws {}

        func sendRequest(to _: String, sats _: UInt64, note _: String, expiresAt _: Date?,
                         endpoints _: [ListEndpoint]) async throws -> PaykitSentRequest
        {
            throw PaykitRequestsError.walletUnavailable
        }

        func sendRequest(to _: String, usdtUnits _: UInt64, note _: String, expiresAt _: Date?) async throws -> PaykitSentRequest {
            throw PaykitRequestsError.walletUnavailable
        }

        func sentRequests() async throws -> [PaykitSentRequest] {
            sent
        }

        func cancelSentRequest(_: UUID) async throws {}
    }

    private let startMs: UInt64 = 1_800_000_000_000
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func subscription(_ hash: UInt8, status: RecurringRequestStatus = .subscribed) throws -> PaykitIncomingRequest {
        let payee = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "03", count: 32))
        let request = RecurringRequest(
            id: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([hash]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", label: nil, proposalExpiresAtMs: nil, status: status,
            held: nil, manualOnly: true, divergent: false, receipt: nil,
            recurrence: Recurrence(every: 1, unit: .month, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        )
        return try XCTUnwrap(PaykitIncomingRequest(request, payee: payee, now: Date(timeIntervalSince1970: TimeInterval(startMs) / 1000 + 60)))
    }

    func testALoadThatEndsAfterANewerOneKeepsItsResultToItself() async throws {
        let older = try subscription(1)
        let newer = try subscription(2)
        let host = FakeHost(answers: [[older], [newer]])
        let model = SubscriptionsModel(host: host, checks: PaykitPaymentChecks(url: directory.appendingPathComponent("checks.json")))

        let first = Task { await model.load() }
        while await host.calls == 0 {
            await Task.yield()
        }
        await model.load()
        await host.release()
        await first.value

        XCTAssertEqual(model.incoming.map(\.id), [newer.id], "The older load's answer never overwrites the newer one")
    }

    func testPaymentRequestsListOnlyOneTimeSentRequests() async {
        let oneTime = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        let subscription = PaykitSentRequest(
            id: UUID(), payer: "b", sats: 2, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil, frequency: .monthly
        )
        let host = FakeHost(answers: [[]], sent: [oneTime, subscription], holdsFirst: false)
        let model = PaymentRequestsModel(host: host, checks: PaykitPaymentChecks(url: directory.appendingPathComponent("checks.json")))

        await model.load()

        XCTAssertEqual(model.sent.map(\.id), [oneTime.id], "A sent subscription shows only under Subscriptions")
    }

    func testASubscriptionWhosePaymentNeedsCheckingIsMarked() async throws {
        let checked = try subscription(1, status: .mayBePaid)
        let other = try subscription(2)
        let url = directory.appendingPathComponent("checks.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([PaykitPaymentCheck(attemptId: "a1", requestHash: checked.id.requestHash, activity: nil)]).write(to: url)
        let host = FakeHost(answers: [[checked, other]])
        let model = SubscriptionsModel(host: host, checks: PaykitPaymentChecks(url: url))

        let load = Task { await model.load() }
        while await host.calls == 0 {
            await Task.yield()
        }
        await host.release()
        await load.value

        XCTAssertTrue(model.needsCheck(checked))
        XCTAssertFalse(model.needsCheck(other))
        XCTAssertEqual(SubscriptionDetailView.statusKey(checked, needsCheck: true), "wallet__payment_request_needs_check")
    }

    func testASubscriptionDueForItsPeriodReadsPending() throws {
        let due = try subscription(1)
        XCTAssertTrue(due.isPayable)
        XCTAssertEqual(SubscriptionDetailView.statusKey(due, needsCheck: false), "subscriptions__pending")
        let proposal = try subscription(2, status: .open)
        XCTAssertEqual(SubscriptionDetailView.statusKey(proposal, needsCheck: false), PaymentRequestDisplay.statusKey(proposal.status))
        let mayBePaid = try subscription(3, status: .mayBePaid)
        XCTAssertEqual(mayBePaid.status, .mayBePaid)
        XCTAssertEqual(
            SubscriptionDetailView.statusKey(mayBePaid, needsCheck: false), "wallet__payment_request_status_action_required",
            "A period that may be paid asks the user, as on Payment Requests"
        )
    }
}
