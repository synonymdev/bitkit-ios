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
    private let otherIdentity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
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

    /// A scene with an active session and a read under it.
    private func readyScene() -> Scene {
        let scene = Scene()
        scene.session = identity
        scene.lastFeedReadIdentity = identity
        return scene
    }

    func testAReadBeforeTheSessionPresentsOnlyAfterTheWokenRead() async {
        let host = FakeHost(answers: [[request], [request], [request]])
        let presenter = PaymentRequestPresenter(host: host)
        let scene = Scene()
        let feedReads = PaykitFeedReads()

        // A read before the session, by a wallet the sign-in reopened, counts for nothing.
        feedReads.opened(identity: identity)
        feedReads.read()
        feedReads.opened(identity: identity)
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "No session yet")

        scene.session = identity
        XCTAssertTrue(feedReads.takeWake(identity: identity), "The session's activation wakes the feed")
        XCTAssertFalse(feedReads.takeWake(identity: identity), "Once")
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "No read under the session's identity yet")

        feedReads.read()
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live, isFeedRead: true)?.value
        XCTAssertEqual(scene.shown, [request.id], "The woken read presents")
        XCTAssertFalse(feedReads.takeWake(identity: identity), "A read under it needs no wake")
    }

    func testASecondFeedReadWithANewRequestOpensNoSheet() async {
        let host = FakeHost(answers: [[request], [request, otherRequest]])
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()

        await presenter.presentIfReady(scene.live, isFeedRead: true)?.value
        XCTAssertEqual(scene.shown, [request.id], "The first counted read presents")
        XCTAssertNil(presenter.presentIfReady(scene.live, isFeedRead: true), "A later read only updates the bell")
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id], "A return to the foreground presents it")
    }

    func testAFeedReadDuringAForegroundCheckDropsNothing() async {
        let host = FakeHost(answers: [[request], [request]], holdsFirst: true)
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()

        let foreground = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        let feedRead = presenter.presentIfReady(scene.live, isFeedRead: true)
        await host.release()
        await foreground?.value
        await feedRead?.value

        XCTAssertEqual(scene.shown, [request.id], "The foreground check presents; the read only adds a run after it")
    }

    func testTwoFeedReadsDuringACheckGiveOneRerun() async {
        let host = FakeHost(answers: [[], [request]], holdsFirst: true)
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        presenter.presentIfReady(scene.live, isFeedRead: true)
        presenter.presentIfReady(scene.live, isFeedRead: true)
        await host.release()
        await check?.value

        let calls = await host.calls
        XCTAssertEqual(calls, 2, "One run more, for both reads")
        XCTAssertEqual(scene.shown, [request.id])
    }

    func testAFirstReadWhileLockedPresentsAtTheUnlockAndALaterReadOpensNothing() async {
        let host = FakeHost(answers: [[request], [request], [request, otherRequest]])
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()
        scene.isActive = false

        await presenter.presentIfReady(scene.live, isFeedRead: true)?.value
        XCTAssertEqual(scene.shown, [], "Locked")
        scene.isActive = true
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "The unlock presents")
        XCTAssertNil(presenter.presentIfReady(scene.live, isFeedRead: true), "A later read only updates the bell")
        XCTAssertEqual(scene.shown, [request.id])
    }

    func testASessionChangeDuringTheReadPresentsNothing() async {
        let host = FakeHost(answers: [[request]], holdsFirst: true)
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        scene.session = otherIdentity
        await host.release()
        await check?.value

        XCTAssertEqual(scene.shown, [], "The check presents only under the session it captured")
    }

    func testACheckSkipsTheWalletUntilAReadUnderTheSessionAndThatReadStillPresents() async {
        let host = FakeHost(answers: [[request]])
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()
        scene.lastFeedReadIdentity = nil

        await presenter.presentIfReady(scene.live)?.value
        let skipped = await host.calls
        XCTAssertEqual(skipped, 0, "No wallet read before a feed read under the session")

        scene.lastFeedReadIdentity = identity
        await presenter.presentIfReady(scene.live, isFeedRead: true)?.value
        XCTAssertEqual(scene.shown, [request.id], "The skipped check marked nothing, so the read presents")
    }

    func testAReadGateLostDuringTheReadPresentsAndMarksNothing() async {
        let host = FakeHost(answers: [[request], [request]], holdsFirst: true)
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        // The wallet closed while the check read; the session stays.
        scene.lastFeedReadIdentity = nil
        await host.release()
        await check?.value
        XCTAssertEqual(scene.shown, [])

        scene.lastFeedReadIdentity = identity
        await presenter.presentIfReady(scene.live, isFeedRead: true)?.value
        XCTAssertEqual(scene.shown, [request.id], "The next wallet's first read presents")
    }

    func testAReadUnderAnotherIdentityPresentsNothing() async {
        let host = FakeHost(answers: [[request]])
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()
        scene.lastFeedReadIdentity = otherIdentity

        await presenter.presentIfReady(scene.live)?.value

        XCTAssertEqual(scene.shown, [])
    }

    func testAResetCancelsTheCheckAndForgetsWhatWasPresented() async {
        let host = FakeHost(answers: [[request], [request], [request]], holdsCall: 2)
        let presenter = PaymentRequestPresenter(host: host)
        let scene = readyScene()
        await presenter.presentIfReady(scene.live, isFeedRead: true)?.value

        let held = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        presenter.reset()
        await host.release()
        await held?.value
        XCTAssertEqual(scene.shown, [request.id], "The cancelled check presents nothing")

        await presenter.presentIfReady(scene.live, isFeedRead: true)?.value
        XCTAssertEqual(scene.shown, [request.id, request.id], "The next identity's first read presents it again")
    }
}
