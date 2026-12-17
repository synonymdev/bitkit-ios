@testable import Bitkit
import Foundation
import Paykit
import XCTest

@MainActor
final class PaymentRequestPresenterTests: XCTestCase {
    /// Answers each read with the next answer, nil for a closed wallet, which it stays once the answers run out. One read,
    /// the first by default, can be held until released.
    private actor FakeHost: PaykitRequestsHost {
        private var answers: [[PaykitIncomingRequest]?]
        private var holdsCall: Int?
        private var held: CheckedContinuation<Void, Never>?
        private var holding: CheckedContinuation<Void, Never>?
        private(set) var calls = 0

        init(answers: [[PaykitIncomingRequest]?], holdsFirst: Bool = false, holdsCall: Int? = nil) {
            self.answers = answers
            self.holdsCall = holdsCall ?? (holdsFirst ? 1 : nil)
        }

        func untilHolding() async {
            guard held == nil else { return }
            await withCheckedContinuation { holding = $0 }
        }

        func release() {
            held?.resume()
            held = nil
        }

        func incomingRequests() async throws -> [PaykitIncomingRequest] {
            calls += 1
            let answer = answers.isEmpty ? nil : answers.removeFirst()
            if holdsCall == calls {
                await withCheckedContinuation { continuation in
                    held = continuation
                    holding?.resume()
                    holding = nil
                }
            }
            guard let answer else { throw PaykitRequestsError.walletUnavailable }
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
            []
        }

        func cancelSentRequest(_: UUID) async throws {}
    }

    /// The scene as a check reads it live.
    @MainActor
    private final class Scene {
        var session: String?
        var lastFeedReadIdentity: String?
        var isActive = true
        var shown: [RequestId] = []

        var live: PaymentRequestPresenter.Live<String> {
            PaymentRequestPresenter.Live(
                session: { self.session },
                identity: { $0 },
                lastFeedReadIdentity: { self.lastFeedReadIdentity },
                isReady: { self.isActive && self.session != nil },
                present: { self.shown.append($0.id) }
            )
        }
    }

    private let identity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
    private let request = PaymentRequestPresenterTests.makeRequest(hash: 2)
    private let otherRequest = PaymentRequestPresenterTests.makeRequest(hash: 5)

    private nonisolated static func makeRequest(hash: UInt8) -> PaykitIncomingRequest {
        PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([3]),
                amount: Amount(asset: PaykitBitcoin.asset, value: "0.000015"), paymentReference: "Coffee", label: nil,
                proposalExpiresAtMs: nil, status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "payee"
        )
    }

    func testAReadBeforeTheSessionPresentsOnlyAfterTheWokenRead() async {
        let host = FakeHost(answers: [[request], [request]])
        let presenter = PaymentRequestPresenter(host: host)
        let scene = Scene()
        let feedReads = PaykitFeedReads()

        // A read before the session, by a feed the wallet's reopening at the sign-in replaced, counts for nothing.
        feedReads.read(identity: identity)
        feedReads.started()
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live).value
        XCTAssertEqual(scene.shown, [], "No session yet")

        scene.session = identity
        XCTAssertTrue(feedReads.takeWake(identity: identity), "The session's activation wakes the feed")
        XCTAssertFalse(feedReads.takeWake(identity: identity), "Once")
        await presenter.presentIfReady(scene.live).value
        XCTAssertEqual(scene.shown, [], "No read under the session's identity yet")

        feedReads.read(identity: identity)
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live).value
        XCTAssertEqual(scene.shown, [request.id], "The woken read presents")
        XCTAssertFalse(feedReads.takeWake(identity: identity), "A read under it needs no wake")
    }

    func testASecondFeedReadWithANewRequestOpensNoSheet() async {
        let host = FakeHost(answers: [[request], [request, otherRequest], [request, otherRequest]])
        let presenter = PaymentRequestPresenter(host: host)
        let scene = Scene()
        scene.session = identity
        scene.lastFeedReadIdentity = identity

        await presenter.presentIfReady(scene.live, isFeedRead: true).value
        XCTAssertEqual(scene.shown, [request.id], "The first counted read presents")
        await presenter.presentIfReady(scene.live, isFeedRead: true).value
        XCTAssertEqual(scene.shown, [request.id], "A later read only updates the bell")
        await presenter.presentIfReady(scene.live).value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id], "A return to the foreground presents it")
    }

    func testATriggerDuringARunningCheckWinsAndDropsNothing() async {
        let host = FakeHost(answers: [[request], [request]], holdsFirst: true)
        let presenter = PaymentRequestPresenter(host: host)
        let scene = Scene()
        scene.session = identity
        scene.lastFeedReadIdentity = identity

        let first = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        let second = presenter.presentIfReady(scene.live)
        await second.value
        await host.release()
        await first.value

        XCTAssertEqual(scene.shown, [request.id], "The latest check presents; the one it replaced doesn't")
    }
}
