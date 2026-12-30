@testable import Bitkit
import BitkitCore
import Foundation
import Paykit
import SwiftUI
import UserNotifications
import XCTest

@MainActor
final class PaykitPushRegistrationTests: XCTestCase {
    private let store = PaykitPushContext.Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))

    override func setUp() async throws {
        let directory = store.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    }

    private func context(app: UInt8 = 1, name: String = "Alice") -> PaykitPushContext {
        PaykitPushContext(
            identity: "pubky" + String(repeating: "y", count: 52), appId: Data([app]), includesUsdt: false,
            names: ["contact": name], title: "Request", body: "{name}"
        )
    }

    private final class FakeWallet: NativeWallet, @unchecked Sendable {
        private let pause: WalletPause?
        private let refusal: String?
        private(set) var calls = [String]()
        var whenAsked: @Sendable () -> Void = {}

        init(pause: WalletPause? = nil, refusal: String? = nil) {
            self.pause = pause
            self.refusal = refusal
            super.init(noPointer: NoPointer())
        }

        required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
            fatalError("fakes have no pointer")
        }

        override func paused() async throws -> WalletPause? {
            whenAsked()
            return pause
        }

        override func registerPush(relay _: WalletPushRelay, relayUrl: String, deviceToken: String) async throws -> WalletPushRegistration {
            calls.append("\(deviceToken) at \(relayUrl)")
            if let refusal {
                throw WalletError.NeedsUser(failure: PaykitFakeFailure(code: refusal))
            }
            return WalletPushRegistration(relayUrl: relayUrl, handles: 1)
        }

        override func rotatePushKey(relay _: WalletPushRelay) async throws -> WalletPushRegistration {
            calls.append("new key")
            return WalletPushRegistration(relayUrl: "", handles: 1)
        }
    }

    func testOnlyARelayWithoutRoomUnderThePushKeyGetsANewOne() async throws {
        let relay = WalletPushRelay(origin: "https://relay.test", platform: .apns(env: .sandbox))
        for (refusal, calls) in [(nil, []), ("push_relay_quota_exceeded", ["new key"])] as [(String?, [String])] {
            let wallet = FakeWallet(refusal: refusal)
            try await PaykitPushRegistration.registerOrRotate(wallet, at: relay, token: "token") { try await $0() }
            XCTAssertEqual(wallet.calls, ["token at https://relay.test/v1/hook"] + calls)
        }
        let refused = FakeWallet(refusal: "push_relay_refused")
        do {
            try await PaykitPushRegistration.registerOrRotate(refused, at: relay, token: "token") { try await $0() }
            XCTFail("The relay refused the token")
        } catch WalletError.NeedsUser {}
        XCTAssertEqual(refused.calls.count, 1)
    }

    func testTheRelayGetsTheEnvironmentThatIssuedTheToken() {
        XCTAssertEqual(PaykitPushRegistration.relay(at: "https://relay.test").platform, .apns(env: .sandbox), "Tests run in a debug build")
        let released = PaykitPushRegistration.relay(at: "https://relay.test", environment: .production)
        XCTAssertEqual(released, WalletPushRelay(origin: "https://relay.test", platform: .apns(env: .production)))
    }

    /// The user can have begun to pay, or left, while the relay answered.
    func testNoNewPushKeyIsAskedForOnceNoCallMayBeMade() async throws {
        let relay = WalletPushRelay(origin: "https://full.test", platform: .apns(env: .sandbox))
        let full = FakeWallet(refusal: "push_relay_quota_exceeded")
        do {
            try await PaykitPushRegistration.registerOrRotate(full, at: relay, token: "token") { push in
                guard full.calls.isEmpty else { throw CancellationError() }
                try await push()
            }
            XCTFail("No second call may be made any more")
        } catch is CancellationError {}
        XCTAssertEqual(full.calls.count, 1)
    }

    /// What Paykit reads by itself before the call may bring an Allowance and a request from before it.
    func testAPushCallCountsAsAReadThatNobodyLookedAt() async throws {
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: store.directory.appendingPathComponent("payments.json"))
        let payments = PaykitAutomaticPayments(file: file, isEnabled: { false })
        var calls = 0
        try await PaykitPushRegistration.callPush(of: FakeWallet(), payments: payments) {
            XCTAssertEqual(try file.load().hasMissedLook, true)
            calls += 1
        }
        XCTAssertEqual(calls, 1)
    }

    func testNoPushCallIsMadeOnceAnotherPhoneTookOverOrTheWalletClosed() async throws {
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: store.directory.appendingPathComponent("payments.json"))
        let payments = PaykitAutomaticPayments(file: file, isEnabled: { false })
        // The wallet can also close between the two looks before a call.
        for (wallet, currentLooks) in [(FakeWallet(pause: WalletPause(n: 2, seenAtMs: 1)), 2), (FakeWallet(), 0), (FakeWallet(), 1)] {
            var looks = 0
            do {
                try await PaykitPushRegistration.callPush(of: wallet, payments: payments, isCurrent: {
                    looks += 1
                    return looks <= currentLooks
                }) { XCTFail("No call") }
                XCTFail("The call was made")
            } catch is CancellationError {}
        }
    }

    /// The wallet answers nothing else during such a call, so no payment may have to wait for it.
    func testARegistrationComesAfterThePaymentsThatAreDue() async throws {
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: store.directory.appendingPathComponent("payments.json"))
        let awaited = PaykitAwaitedPayments(limit: .seconds(60))
        let payments = PaykitAutomaticPayments(file: file, isEnabled: { false }, awaited: awaited)
        awaited.expect()
        var calls = 0
        let registration = Task {
            try await PaykitPushRegistration.callPushAfterPayments(
                of: FakeWallet(), payments: payments, isUserPaying: { false }, isCurrent: { true }
            ) { calls += 1 }
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(calls, 0)
        await awaited.during {}
        try await registration.value
        XCTAssertEqual(calls, 1)

        do {
            try await PaykitPushRegistration.callPushAfterPayments(
                of: FakeWallet(), payments: payments, isUserPaying: { true }, isCurrent: { true }
            ) { XCTFail("No call") }
            XCTFail("The call was made")
        } catch is CancellationError {}
    }

    func testARegistrationIsLeftToTheNextReadWhileAPaymentTakesLongerThanTheWait() async throws {
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: store.directory.appendingPathComponent("payments.json"))
        let awaited = PaykitAwaitedPayments(limit: .milliseconds(50))
        let payments = PaykitAutomaticPayments(file: file, isEnabled: { false }, awaited: awaited)
        var calls = 0
        let wallet = FakeWallet()
        func register() async throws {
            try await PaykitPushRegistration.callPushAfterPayments(
                of: wallet, payments: payments, isUserPaying: { false }, isCurrent: { true }
            ) { calls += 1 }
        }
        // The first comes up while the wallet answers, and is still under way at the next read.
        for whenAsked in [{ awaited.pays(true) }, { XCTFail("The wallet is asked nothing meanwhile") }] as [@Sendable () -> Void] {
            wallet.whenAsked = whenAsked
            do {
                try await register()
                XCTFail("The call was made")
            } catch is CancellationError {}
            XCTAssertEqual(calls, 0)
            XCTAssertNil(try file.load().hasMissedLook, "It counts as no read either")
        }

        wallet.whenAsked = {}
        await awaited.during {}
        try await register()
        XCTAssertEqual(calls, 1)
    }

    func testUnreadableContextIsNeitherUsedNorOverwritten() throws {
        let url = store.directory.appendingPathComponent("push.json")
        let unreadable = Data("{".utf8)
        try unreadable.write(to: url)

        XCTAssertNil(store.load())
        XCTAssertThrowsError(try store.save(context()))
        XCTAssertEqual(try Data(contentsOf: url), unreadable)
    }

    func testRefreshesContextButRegistersOncePerTokenAndInstallationEachLaunch() async throws {
        let first = PaykitPushRegistration(store: store)
        let attempt = PaykitOpenAttempt()
        var calls = [String]()
        try await first.register(context(), token: "old", attempt: attempt) { calls.append("initial") }
        try await first.register(context(name: "Bob"), token: "old", attempt: attempt) { XCTFail("Renaming a contact needs no push call") }
        XCTAssertEqual(store.load(), context(name: "Bob"))
        try await first.register(context(), token: "new", attempt: attempt) { calls.append("refresh") }
        try await first.register(context(app: 2), token: "new", attempt: attempt) { calls.append("replacement") }
        let second = PaykitPushRegistration(store: store)
        try await second.register(context(app: 2), token: "new", attempt: attempt) { calls.append("launch") }
        XCTAssertEqual(calls, ["initial", "refresh", "replacement", "launch"])
        second.forgetRegistration()
        try await second.register(context(app: 2), token: "new", attempt: attempt) { calls.append("took over") }
        XCTAssertEqual(calls.last, "took over", "Another phone was registered under the same app meanwhile")
    }

    func testRegistersAgainOnceTheLastTimeIsOverADayAgoOrInTheFuture() async throws {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        let registration = PaykitPushRegistration(store: store, date: { date })
        var calls = 0
        for (passed, expected) in [(0.0, 1), (86399, 1), (1, 2), (86399, 2), (-86400, 3), (60, 3)] {
            date += passed
            try await registration.register(context(), token: "token", attempt: PaykitOpenAttempt()) { calls += 1 }
            XCTAssertEqual(calls, expected, "\(passed)")
        }
    }

    /// The wallet answers nothing else during such a call.
    func testAfterAFailedCallTheNextReadsMakeNoneForAPauseThatGrows() async throws {
        var now = ContinuousClock.now
        let registration = PaykitPushRegistration(store: store, now: { now })
        let attempt = PaykitOpenAttempt()
        var failure: Error? = URLError(.timedOut)
        var calls = 0
        func call() async throws -> Bool {
            let before = calls
            try await registration.register(context(), token: "token", attempt: attempt) {
                calls += 1
                if let failure {
                    throw failure
                }
            }
            return calls > before
        }
        let limited = WalletError.RetryLater(failure: PaykitFakeFailure(code: "rate_limited", retryAfterMs: 600_000))
        for (error, pause) in [(URLError(.timedOut) as Error, 30), (URLError(.timedOut), 60), (limited, 600), (URLError(.timedOut), 240)] {
            failure = error
            var isMade = try await call()
            XCTAssertTrue(isMade)
            now = now.advanced(by: .seconds(pause - 1))
            isMade = try await call()
            XCTAssertFalse(isMade, "\(pause)")
            now = now.advanced(by: .seconds(1))
        }
        XCTAssertEqual(store.load(), context(), "The extension can read meanwhile")

        // One that wasn't made, as while the user pays, is no failure.
        failure = CancellationError()
        for _ in 1 ... 2 {
            let isMade = try await call()
            XCTAssertTrue(isMade)
        }
        failure = nil
        let isMade = try await call()
        XCTAssertTrue(isMade)
    }

    func testAfterOptingOutAndInAgainNoCallWaitsForAnEarlierPause() async throws {
        let now = ContinuousClock.now
        let registration = PaykitPushRegistration(store: store, now: { now })
        let attempt = PaykitOpenAttempt()
        try await registration.register(context(), token: "token", attempt: attempt) { throw URLError(.timedOut) }
        registration.suspend()

        var calls = [String]()
        let isReady = await registration.finishWithdrawal(context().installation) { calls.append("withdrew") }
        XCTAssertTrue(isReady)
        try await registration.register(context(), token: "token", attempt: attempt) { calls.append("registered") }
        XCTAssertEqual(calls, ["withdrew", "registered"])
    }

    func testARegistrationThatFailsOnceTheUserOptedOutGivesTheWithdrawalNoPause() async throws {
        let registration = PaykitPushRegistration(store: store)
        let installation = context().installation
        for isQueued in [true, false] {
            var withdrawal: Task<Bool, Never>?
            var (isAsked, sent) = (false, 0)
            try await registration.register(context(), token: "token", attempt: PaykitOpenAttempt()) {
                registration.suspend()
                if isQueued {
                    withdrawal = Task {
                        isAsked = true
                        return await registration.finishWithdrawal(installation) { sent += 1 }
                    }
                    await self.eventually("the withdrawal waits") { isAsked }
                }
                throw URLError(.timedOut)
            }
            let last = withdrawal ?? Task { await registration.finishWithdrawal(installation) { sent += 1 } }
            let isReady = await last.value
            XCTAssertTrue(isReady, "queued: \(isQueued)")
            XCTAssertEqual(sent, 1, "queued: \(isQueued)")
        }
    }

    /// Each read of the feed goes by the settings again.
    func testAWithdrawalThatFailedKeepsItsPauseWhileNotificationsStayOff() async throws {
        var now = ContinuousClock.now
        let registration = PaykitPushRegistration(store: store, now: { now })
        let off = WakeRegistrationInputs(
            isNodeReady: false, pushToken: "token", authorizationStatus: .authorized, notificationsEnabled: false, pubkyPublicKey: nil
        )
        var calls = 0
        func withdraw(_ failure: Error? = nil) async -> Bool {
            XCTAssertTrue(registration.applyPreferences(off, paykitEnabled: true))
            return await registration.finishWithdrawal(context().installation) {
                calls += 1
                if let failure {
                    throw failure
                }
            }
        }
        try await registration.register(context(), token: "token", attempt: PaykitOpenAttempt()) { throw URLError(.timedOut) }

        var isReady = await withdraw(WalletError.RetryLater(failure: PaykitFakeFailure(code: "rate_limited", retryAfterMs: 600_000)))
        XCTAssertFalse(isReady)
        XCTAssertEqual(calls, 1, "Just turned off, so it doesn't wait for the registration's pause")
        now = now.advanced(by: .seconds(599))
        isReady = await withdraw()
        XCTAssertFalse(isReady)
        XCTAssertEqual(calls, 1)
        now = now.advanced(by: .seconds(1))
        isReady = await withdraw()
        XCTAssertTrue(isReady)
        XCTAssertEqual(calls, 2)
    }

    func testAWithdrawalAskedForWhileAnotherOneFailsWaitsForThePauseToo() async throws {
        let registration = PaykitPushRegistration(store: store)
        let installation = context().installation
        try await registration.register(context(), token: "token", attempt: PaykitOpenAttempt()) {}
        registration.suspend()
        var second: Task<Bool, Never>?
        var isAsked = false
        _ = await registration.finishWithdrawal(installation) {
            second = Task {
                isAsked = true
                return await registration.finishWithdrawal(installation) { XCTFail("Too soon") }
            }
            await self.eventually("the second one waits") { isAsked }
            throw URLError(.timedOut)
        }

        let isReady = await second?.value
        XCTAssertEqual(isReady, false)
        XCTAssertTrue(store.owesWithdrawal(installation))
    }

    /// Another pubky can sign in while the withdrawal of the one before still fails, or without one if its wallet never opened.
    func testThePauseAfterAFailedCallIsNeitherForTheNextPubkyNorForARegistrationThatWent() async throws {
        let now = ContinuousClock.now
        let registration = PaykitPushRegistration(store: store, now: { now })
        var calls = [String]()
        func fail(app: UInt8, _ call: String) async throws {
            try await registration.register(context(app: app), token: "token", attempt: PaykitOpenAttempt()) {
                calls.append(call)
                throw URLError(.timedOut)
            }
        }
        try await fail(app: 1, "first")
        try await fail(app: 2, "next")
        await registration.withdraw(context(app: 2).installation) { throw URLError(.notConnectedToInternet) }
        try await fail(app: 3, "after a failed withdrawal")
        try await fail(app: 3, "too soon")
        registration.forgetRegistration()
        try await fail(app: 3, "went")
        XCTAssertEqual(calls, ["first", "next", "after a failed withdrawal", "went"])
    }

    func testFailedWithdrawalSurvivesRestartWithoutNamesOrRequestsUntilSameInstallationCanRetry() async throws {
        var now = ContinuousClock.now
        let registration = PaykitPushRegistration(store: store, now: { now })
        let attempt = PaykitOpenAttempt()
        var calls = 0
        try await registration.register(context(), token: "token", attempt: attempt) {
            calls += 1
            throw URLError(.notConnectedToInternet)
        }
        now = now.advanced(by: PaykitPushRegistration.retryPauses.first)
        try await registration.register(context(), token: "token", attempt: attempt) { calls += 1 }
        XCTAssertEqual(calls, 2)
        let id = PaykitPushSubject.request(RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)))
        XCTAssertEqual(store.claimFirst([id], for: context()), id)
        await registration.withdraw(context().installation) {
            XCTAssertNil(self.store.load())
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertNil(store.load())
        attempt.end(identityLeaves: true)
        do {
            try await registration.register(context(), token: "token", attempt: attempt) { XCTFail("Attempt ended") }
            XCTFail("An ended wallet may not reenable notifications")
        } catch is CancellationError {}
        XCTAssertNil(store.load())

        let reopened = PaykitPushContext.Store(directory: store.directory)
        let restarted = PaykitPushRegistration(store: reopened, now: { now })
        let old = context().installation
        XCTAssertTrue(reopened.owesWithdrawal(old))
        let saved = try String(contentsOf: store.directory.appendingPathComponent("push.json"), encoding: .utf8)
        XCTAssertFalse(saved.contains("Alice"))
        XCTAssertFalse(saved.contains(id.text))
        var ready = await restarted.finishWithdrawal(old) { throw URLError(.timedOut) }
        XCTAssertFalse(ready)
        XCTAssertTrue(reopened.owesWithdrawal(old))
        ready = await restarted.finishWithdrawal(old) { XCTFail("Not again at once") }
        XCTAssertFalse(ready)
        now = now.advanced(by: PaykitPushRegistration.retryPauses.first)
        try await restarted.register(context(app: 2), token: "new", attempt: PaykitOpenAttempt()) {}
        for other in [context(app: 2).installation, .init(identity: "another", appId: old.appId)] {
            ready = await restarted.finishWithdrawal(other) { XCTFail("Another installation cannot withdraw it") }
            XCTAssertTrue(ready)
        }
        XCTAssertTrue(reopened.owesWithdrawal(old))
        var sent = 0
        ready = await restarted.finishWithdrawal(old) { sent += 1 }
        XCTAssertTrue(ready)
        XCTAssertFalse(reopened.owesWithdrawal(old))
        XCTAssertEqual(reopened.load(), context(app: 2))
        _ = await restarted.finishWithdrawal(old) { sent += 1 }
        XCTAssertEqual(sent, 1)
    }

    private func changeSaved(_ change: (inout [String: Any]) throws -> Void) throws {
        let url = store.directory.appendingPathComponent("push.json")
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        try change(&saved)
        try JSONSerialization.data(withJSONObject: saved).write(to: url)
    }

    func testWhatWasNotifiedTakesNothingWithItWhenItCantBeRead() throws {
        try store.save(context(app: 2))
        try store.save(context())
        try changeSaved { $0["notified"] = "all" }
        XCTAssertEqual(store.load(), context())
        XCTAssertFalse(store.owesWithdrawal(context().installation))
        XCTAssertTrue(store.owesWithdrawal(context(app: 2).installation))

        try store.suspend(context().installation)
        try changeSaved { $0["notified"] = "all" }
        for app in [1, 2] as [UInt8] {
            XCTAssertTrue(store.owesWithdrawal(context(app: app).installation), "\(app)")
        }
    }

    func testTheRegistrationOfAContextThatCantBeReadIsStillWithdrawn() async throws {
        try store.save(context())
        try changeSaved { saved in
            var kept = try XCTUnwrap(saved["context"] as? [String: Any])
            kept["names"] = nil
            saved["context"] = kept
        }

        XCTAssertNil(store.load())
        XCTAssertTrue(store.mayBeRegistered(context().installation))
        XCTAssertFalse(store.mayBeRegistered(context(app: 2).installation))
        var sent = 0
        await PaykitPushRegistration(store: store).withdraw(context().installation) { sent += 1 }
        XCTAssertEqual(sent, 1)
        XCTAssertFalse(store.mayBeRegistered(context().installation))
        try store.save(context())
        XCTAssertEqual(store.load(), context())
    }

    func testOptingOutStopsWakesAndTapsEvenWhenTheWalletCannotOpenToWithdraw() async throws {
        try await checkOptOut(.denied, notificationsEnabled: true, paykitEnabled: true)
        try await checkOptOut(.authorized, notificationsEnabled: false, paykitEnabled: true)
        try await checkOptOut(.authorized, notificationsEnabled: true, paykitEnabled: false)
    }

    private func checkOptOut(_ status: UNAuthorizationStatus, notificationsEnabled: Bool, paykitEnabled: Bool) async throws {
        let registration = PaykitPushRegistration(store: store)
        let attempt = PaykitOpenAttempt()
        try await registration.register(context(), token: "token", attempt: attempt) {}
        let id = PaykitPushSubject.request(RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)))
        XCTAssertEqual(store.claimFirst([id], for: context()), id)
        let inputs = WakeRegistrationInputs(
            isNodeReady: false, pushToken: nil, authorizationStatus: status,
            notificationsEnabled: notificationsEnabled, pubkyPublicKey: nil
        )
        XCTAssertTrue(registration.applyPreferences(inputs, paykitEnabled: paykitEnabled))
        XCTAssertNil(store.load())
        XCTAssertNil(store.notified(id, identity: context().identity))
        let restarted = PaykitPushRegistration(store: .init(directory: store.directory))
        XCTAssertTrue(store.owesWithdrawal(context().installation))
        XCTAssertThrowsError(try store.save(context()), "No registration over an unfinished withdrawal")
        var calls = 0
        let ready = await restarted.finishWithdrawal(context().installation) { calls += 1 }
        XCTAssertTrue(ready)
        XCTAssertEqual(calls, 1)
        var resumed = false
        try await restarted.register(context(), token: "token", attempt: attempt) { resumed = true }
        XCTAssertTrue(resumed)
        XCTAssertEqual(store.load(), context())
    }

    func testSignOutWaitsForRegistrationThatHasReachedTheRelay() async throws {
        let registration = PaykitPushRegistration(store: store)
        let attempt = PaykitOpenAttempt()
        let started = expectation(description: "Registration started")
        let (replies, reply) = AsyncStream<Void>.makeStream()
        var calls = [String]()
        let sending = Task {
            try await registration.register(context(), token: "token", attempt: attempt) {
                started.fulfill()
                for await _ in replies {
                    break
                }
                calls.append("registered")
            }
        }
        await fulfillment(of: [started], timeout: 5)
        attempt.end(identityLeaves: true)
        let leaving = Task { await registration.withdraw(context().installation) { calls.append("withdrew") } }
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while store.load() != nil, ContinuousClock.now < limit {
            await Task.yield()
        }
        XCTAssertNil(store.load())
        XCTAssertTrue(calls.isEmpty)
        reply.yield()
        try await sending.value
        await leaving.value
        XCTAssertEqual(calls, ["registered", "withdrew"])
        XCTAssertNil(store.load())
    }

    func testOpeningTheAppKeepsOnlyClaimedRequestShortcutsWithoutAKnownResult() throws {
        func request(_ hash: UInt8) -> PaykitPushSubject {
            .request(RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: hash, count: 32)))
        }
        let wallet = context()
        try store.save(wallet)
        let paid = request(1)
        let pending = request(2)
        XCTAssertEqual(store.claimFirst([paid], for: wallet), paid)
        XCTAssertEqual(store.claimFirst([pending], for: wallet), pending)
        func keep(_ id: PaykitPushSubject) -> Bool {
            let info = [PaykitPushContext.requestKey: id.text, PaykitPushContext.identityKey: wallet.identity]
            return PaykitPushTap.keepDelivered(info, settled: [paid], store: store)
        }
        XCTAssertTrue(keep(pending))
        XCTAssertFalse(keep(paid))
        XCTAssertFalse(keep(request(3)))
        XCTAssertFalse(PaykitPushTap.keepDelivered([:], settled: [], store: store))
        try store.suspend(wallet.installation)
        XCTAssertFalse(keep(pending))
    }

    func testTapRequiresANotifiedRequestForThisInstallationAndSurvivesContactChanges() throws {
        let request = RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32))
        let id = PaykitPushSubject.request(request)
        let info = [PaykitPushContext.requestKey: id.text, PaykitPushContext.identityKey: context().identity]
        // Nil without a tap, false for one that only says that its request is gone.
        func opens() -> Bool? {
            PaykitPushTap(userInfo: info, store: store).map { $0.subject == id && $0.matches(store.load()) }
        }
        try store.save(context())
        XCTAssertEqual(opens(), false)
        XCTAssertEqual(store.claimFirst([id], for: context()), id)
        try store.save(context(name: "Bob"))
        XCTAssertNil(store.claimFirst([id], for: context(name: "Bob")))
        XCTAssertEqual(opens(), true)
        XCTAssertEqual(AppDelegate.foregroundPresentationOptions(for: info), [])
        var another = info
        another[PaykitPushContext.identityKey] = "another"
        XCTAssertNil(PaykitPushTap(userInfo: another, store: store))
        another = info
        another[PaykitPushContext.requestKey] = PaykitShownRequests.text(PaykitIncomingRequest.ID(request: request, periodStart: 4))
        XCTAssertNil(PaykitPushTap(userInfo: another, store: store), "No alert names a Billing Period")
        store.forgetNotified([id], for: context(name: "Bob"))
        XCTAssertEqual(opens(), false)
        XCTAssertEqual(store.claimFirst([id], for: context(name: "Bob")), id)
        try store.save(context(app: 2))
        try store.suspend(context(name: "Bob").installation)
        XCTAssertEqual(store.load(), context(app: 2))
        XCTAssertNil(store.claimFirst([id], for: context(name: "Bob")))
        XCTAssertEqual(opens(), false)
        try store.suspend(context(app: 2).installation)
        XCTAssertNil(opens())
    }

    private func proposal(_ status: RecurringRequestStatus = .open, hash: UInt8 = 1) throws -> PaykitSubscription {
        try XCTUnwrap(PaykitSubscription(RecurringRequest(
            id: RequestId(payee: PaykitTestIdentity.payee, requestHash: Data(repeating: hash, count: 32)),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", acceptanceCreatedAtMs: nil, status: status,
            recurrence: Recurrence(every: 1, unit: .month, anchor: 1, startsAt: 1, endsAt: nil)
        ), payee: "pubky" + PaykitTestIdentity.payeeId))
    }

    private func allowance(
        _ status: AllowanceStatus = .proposed, record: UInt8 = 1, role: AllowanceRole = .allower, isBlocked: Bool = false
    ) throws -> PaykitAllowance {
        var view = AllowanceView(
            record: Data(repeating: record, count: 32), counterparty: PaykitTestIdentity.payee, role: role, proposedHere: false,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 1000, monthlySats: 10000), status: status, consented: false
        )
        view.blocked = isBlocked
        return try XCTUnwrap(PaykitAllowance(view))
    }

    private func tapped(_ subject: PaykitPushSubject, readLimit: Duration = .seconds(60)) throws -> PaykitPushTap.Pending {
        try store.save(context())
        XCTAssertEqual(store.claimFirst([subject], for: context()), subject)
        let pending = PaykitPushTap.Pending(readLimit: readLimit)
        pending.tap = try tap(on: subject)
        XCTAssertEqual(pending.tap?.matches(store.load()), true)
        return pending
    }

    private func tap(on subject: PaykitPushSubject) throws -> PaykitPushTap {
        try XCTUnwrap(PaykitPushTap(
            userInfo: [PaykitPushContext.requestKey: subject.text, PaykitPushContext.identityKey: context().identity], store: store
        ))
    }

    private var tappedSubscription: PaykitPushSubject {
        .subscription(RequestId(payee: PaykitTestIdentity.payee, requestHash: Data(repeating: 1, count: 32)))
    }

    private var tappedAllowance: PaykitPushSubject {
        .allowance(record: Data(repeating: 1, count: 32), contact: PaykitTestIdentity.payee)
    }

    func testATappedOfferOpensItsOwnReviewOnceItMayAndTheOffersAreRead() async throws {
        let offers = try PaykitOpenOffers(
            subscriptions: [proposal(hash: 2), proposal()], allowances: [allowance(record: 2), allowance()]
        )
        for (subject, review) in try [(tappedSubscription, .review(proposal())), (tappedAllowance, .allowanceReview(allowance()))]
            as [(PaykitPushSubject, SubscriptionSheetItem.Route)]
        {
            let pending = try tapped(subject)
            var opened = [SubscriptionSheetItem.Route]()
            var mayOpen = false
            func open(_ read: () async throws -> PaykitOpenOffers) async {
                await pending.openOffer(
                    canOpen: { mayOpen },
                    read: {
                        XCTAssertEqual($0, subject)
                        return try await read()
                    },
                    open: { opened.append($0) }, onEnded: { _ in XCTFail("The offer still waits") },
                    onLetGo: { XCTFail("The tap isn't let go") }
                )
            }
            await open { XCTFail("Nothing is read behind the lock"); return offers }
            mayOpen = true
            await open { throw CancellationError() }
            await open { PaykitOpenOffers(subscriptions: [], allowances: [], isWhole: false) }
            await open { mayOpen = false; return offers }
            XCTAssertTrue(opened.isEmpty)
            XCTAssertNotNil(pending.tap, "It waits")
            mayOpen = true
            await open { offers }
            XCTAssertEqual(opened, [review])
            XCTAssertNil(pending.tap)
            await open { XCTFail("A tap opens once"); return offers }
        }
    }

    func testATappedOfferThatNoLongerWaitsOpensNoOther() async throws {
        let others = try (proposal(hash: 2), allowance(record: 2))
        let ended: [PaykitOpenOffers] = try [
            PaykitOpenOffers(subscriptions: [others.0], allowances: [others.1]),
            PaykitOpenOffers(subscriptions: [others.0, proposal(.cancelled)], allowances: [others.1, allowance(.ended)]),
            PaykitOpenOffers(subscriptions: [others.0, proposal(.subscribed)], allowances: [others.1, allowance(.accepted)]),
            PaykitOpenOffers(subscriptions: [others.0, proposal(.expired)], allowances: [others.1, allowance(role: .allowee)]),
            PaykitOpenOffers(subscriptions: [others.0], allowances: [others.1, allowance(isBlocked: true)]),
        ]
        for offers in ended {
            for subject in [tappedSubscription, tappedAllowance] {
                let pending = try tapped(subject)
                var told = [PaykitPushSubject]()
                await pending.openOffer(
                    canOpen: { true }, read: { _ in offers }, open: { _ in XCTFail("Not another one") },
                    onEnded: { told.append($0) }, onLetGo: { XCTFail("The tap isn't let go") }
                )
                XCTAssertEqual(told, [subject])
                XCTAssertNil(pending.tap)
                store.forgetNotified([subject], for: context())
            }
        }
    }

    func testATappedOfferListedAsOverIsToldAlsoFromAListThatLacksOthers() async throws {
        let cases: [(subject: PaykitPushSubject, offers: PaykitOpenOffers, isTold: Bool)] = try [
            (tappedSubscription, PaykitOpenOffers(subscriptions: [proposal(.cancelled)], allowances: [], isWhole: false), true),
            (tappedSubscription, PaykitOpenOffers(subscriptions: [proposal(.cancelled, hash: 2)], allowances: [], isWhole: false), false),
            (tappedAllowance, PaykitOpenOffers(subscriptions: [], allowances: [allowance(.ended)], isWhole: false), true),
            (tappedAllowance, PaykitOpenOffers(subscriptions: [], allowances: [allowance(.ended, record: 2)], isWhole: false), false),
        ]
        for (subject, offers, isTold) in cases {
            let pending = try tapped(subject)
            var told = [PaykitPushSubject]()
            await pending.openOffer(
                canOpen: { true }, read: { _ in offers }, open: { _ in XCTFail("It is over") }, onEnded: { told.append($0) },
                onLetGo: { XCTFail("The tap isn't let go") }
            )
            XCTAssertEqual(told, isTold ? [subject] : [])
            XCTAssertEqual(pending.tap == nil, isTold, "One that isn't listed waits")
            pending.tap = nil
            store.forgetNotified([subject], for: context())
        }
    }

    func testAnOfferOpensAlsoFromAListThatLacksOthers() async throws {
        let offers = try PaykitOpenOffers(subscriptions: [proposal()], allowances: [allowance()], isWhole: false)
        for subject in [tappedSubscription, tappedAllowance] {
            let pending = try tapped(subject)
            var opened = 0
            await pending.openOffer(
                canOpen: { true }, read: { _ in offers }, open: { _ in opened += 1 }, onEnded: { _ in XCTFail("The offer still waits") },
                onLetGo: { XCTFail("The tap isn't let go") }
            )
            XCTAssertEqual(opened, 1)
            XCTAssertNil(pending.tap)
        }
    }

    func testATapWaitsOnWhereNothingMayOpenOnceItsTimeIsOver() async throws {
        let pending = try tapped(tappedSubscription, readLimit: .milliseconds(100))
        let offers = try PaykitOpenOffers(subscriptions: [proposal()], allowances: [])
        var (mayOpen, opened, letGo) = (true, 0, 0)
        func open(_ read: () async throws -> PaykitOpenOffers) async {
            await pending.openOffer(
                canOpen: { mayOpen }, read: { _ in try await read() }, open: { _ in opened += 1 },
                onEnded: { _ in XCTFail("The offer still waits") }, onLetGo: { letGo += 1 }
            )
        }
        await open { mayOpen = false; return offers }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(pending.tap)
        XCTAssertEqual(letGo, 0)
        mayOpen = true
        await open { throw CancellationError() }
        XCTAssertNotNil(pending.tap)
        await eventually("it has its time again from then") { letGo == 1 }
        XCTAssertNil(pending.tap)
        XCTAssertEqual(opened, 0)
    }

    func testTheSameAlertTappedAgainAsItsTimeEndsHasItsOwnTime() async throws {
        let pending = try tapped(tappedSubscription, readLimit: .milliseconds(200))
        var letGo = 0
        func open() async {
            await pending.openOffer(
                canOpen: { true }, read: { _ in throw CancellationError() }, open: { _ in XCTFail("Nothing was read") },
                onEnded: { _ in XCTFail("It isn't told") }, onLetGo: { letGo += 1 }
            )
        }
        await open()
        try await Task.sleep(for: .milliseconds(50))
        // Its time ends while the main thread is busy, and the tap comes before that is told.
        usleep(300_000)
        pending.tap = try tap(on: tappedSubscription)
        await open()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(pending.tap)
        XCTAssertEqual(letGo, 0)
        await eventually("the second one is let go too") { letGo == 1 }
        XCTAssertNil(pending.tap)
    }

    /// Reads what the alert named with each tap, as the app's scene does.
    private struct Scene: View {
        let pending: PaykitPushTap.Pending
        let open: @MainActor () async -> Void

        var body: some View {
            Color.clear.task(id: pending.tap) { await open() }
        }
    }

    func testTheSameAlertTappedAgainWhileItIsReadIsReadAgainInItsOwnTime() async throws {
        let pending = try tapped(tappedSubscription, readLimit: .milliseconds(500))
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        var (reads, letGo) = (0, 0)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Scene(pending: pending) {
            await pending.openOffer(
                canOpen: { true },
                read: { _ in
                    reads += 1
                    for await _ in answers {}
                    throw CancellationError()
                },
                open: { _ in XCTFail("Nothing was read") }, onEnded: { _ in XCTFail("It isn't told") }, onLetGo: { letGo += 1 }
            )
        })
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await eventually("the first tap has it read") { reads == 1 }

        pending.tap = try tap(on: tappedSubscription)

        await eventually("the second one too") { reads == 2 }
        XCTAssertEqual(letGo, 0)
        await eventually("the second one is let go") { letGo == 1 }
        XCTAssertNil(pending.tap)
    }

    func testATapWhoseOfferCantBeReadIsLetGoAfterAWhile() async throws {
        let reads: [() async throws -> PaykitOpenOffers] = [
            { throw CancellationError() }, { PaykitOpenOffers(subscriptions: [], allowances: [], isWhole: false) },
        ]
        for read in reads {
            let pending = try tapped(tappedSubscription, readLimit: .milliseconds(200))
            var letGo = 0
            func open() async {
                await pending.openOffer(
                    canOpen: { true }, read: { _ in try await read() }, open: { _ in XCTFail("Nothing was read") },
                    onEnded: { _ in XCTFail("It isn't told") }, onLetGo: { letGo += 1 }
                )
            }
            for _ in 1 ... 3 {
                await open()
                XCTAssertNotNil(pending.tap)
            }
            // A new tap on the same alert has its own time.
            try await Task.sleep(for: .milliseconds(100))
            pending.tap = try tap(on: tappedSubscription)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertNotNil(pending.tap)
            XCTAssertEqual(letGo, 0)
            await open()
            await eventually("the tap is let go") { pending.tap == nil }
            XCTAssertEqual(letGo, 1)
            store.forgetNotified([tappedSubscription], for: context())
        }
    }

    func testAnAllowancesAlertOpensNothingWhileAllowancesAreOff() async throws {
        let list = try PaykitShownList(entries: [allowance()], refusal: nil)
        for (before, after) in [(false, false), (true, false), (true, true)] {
            var isOn = before
            let offers = try await PaykitOpenOffers.read(
                for: tappedAllowance, areAllowancesEnabled: { isOn },
                allowances: {
                    isOn = after
                    return list
                }
            )
            XCTAssertEqual(offers.review(of: tappedAllowance) != nil, after)
            XCTAssertTrue(offers.isWhole)
        }
    }

    func testAllowancesThatAreTurnedOffAreInNoAlertAtOnceAndEachIsNamedOnlyOnce() throws {
        let registration = PaykitPushRegistration(store: store)
        let inputs = WakeRegistrationInputs(
            isNodeReady: false, pushToken: nil, authorizationStatus: .authorized, notificationsEnabled: true, pubkyPublicKey: nil
        )
        try store.save(context())
        XCTAssertEqual(store.claimFirst([tappedAllowance], for: context()), tappedAllowance)
        XCTAssertFalse(registration.applyPreferences(inputs, paykitEnabled: true, allowancesEnabled: true))
        XCTAssertEqual(store.load(), context())

        XCTAssertFalse(registration.applyPreferences(inputs, paykitEnabled: true, allowancesEnabled: false))
        let off = try XCTUnwrap(store.load())
        XCTAssertNil(off.text(for: tappedAllowance))
        XCTAssertNotNil(off.text(for: tappedSubscription))

        try store.save(context())
        XCTAssertNil(store.claimFirst([tappedAllowance], for: context()))
    }

    func testAnAllowanceWhoseAlertGoesAsTheyAreTurnedOffIsNotNamedAgain() async throws {
        try store.save(context())
        XCTAssertEqual(store.claimFirst([tappedAllowance], for: context()), tappedAllowance)
        for (before, after) in [(false, false), (true, false), (true, true)] {
            var isOn = before
            let settled = await PaykitOpenOffers.settled([tappedAllowance], read: { offer in
                try await PaykitOpenOffers.read(for: offer, areAllowancesEnabled: { isOn }, allowances: {
                    isOn = after
                    return PaykitShownList(entries: [], refusal: nil)
                })
            }, isBlocked: { _ in false })
            XCTAssertEqual(settled.all, [tappedAllowance], "Its alert goes")
            // As long as the alerts still have their text.
            store.forgetNotified(settled.over, for: context())
            XCTAssertEqual(store.claimFirst([tappedAllowance], for: context()), after ? tappedAllowance : nil, "Only one that is over is forgotten")
        }
    }

    func testNothingIsReadToForgetNothing() {
        store.forgetNotified([], for: context())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [])
        store.forgetNotified([tappedSubscription], for: context())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), ["push.lock"])
    }

    func testAnOfferWhoseAlertGoesAsItsContactIsBlockedIsNotNamedAgain() async throws {
        try store.save(context())
        // Before and after the offers are read, nil where the wallet can't tell.
        let answers: [(before: Bool?, after: Bool?, isForgotten: Bool)] = [
            (true, true, false), (nil, nil, false), (true, false, false), (false, true, false), (false, false, true),
        ]
        for offer in [tappedSubscription, tappedAllowance] {
            XCTAssertEqual(store.claimFirst([offer], for: context()), offer)
            for (before, after, isForgotten) in answers {
                var answer = before
                let settled = await PaykitOpenOffers.settled(
                    [offer],
                    read: { _ in
                        answer = after
                        return PaykitOpenOffers(subscriptions: [], allowances: [])
                    },
                    isBlocked: {
                        XCTAssertEqual($0, offer.contact)
                        guard let answer else { throw CancellationError() }
                        return answer
                    }
                )
                XCTAssertEqual(settled.all, [offer], "Its alert goes")
                store.forgetNotified(settled.over, for: context())
                XCTAssertEqual(store.claimFirst([offer], for: context()), isForgotten ? offer : nil)
            }
        }
    }

    func testOnlyTheReviewOfTheTappedOfferIsTheOneThatIsOpenAlready() throws {
        let subscription = try XCTUnwrap(tapped(tappedSubscription).tap)
        XCTAssertTrue(try subscription.isOf(.review(proposal())))
        XCTAssertFalse(try subscription.isOf(.review(proposal(hash: 2))))
        XCTAssertFalse(try subscription.isOf(.allowanceReview(allowance())))
        let asked = try XCTUnwrap(tapped(tappedAllowance).tap)
        XCTAssertTrue(try asked.isOf(.allowanceReview(allowance())))
        XCTAssertFalse(try asked.isOf(.allowanceReview(allowance(record: 2))))
        XCTAssertFalse(asked.isOf(.create))
    }
}
