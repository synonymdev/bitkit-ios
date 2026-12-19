@testable import Bitkit
import Foundation
import os
import Paykit
import XCTest

final class PaykitPushTests: XCTestCase {
    private actor FakeWallet: PaykitPushWallet {
        enum Call: Equatable {
            case register(relayUrl: String, token: String)
            case reregister
            case rotate
            case unregister
        }

        private(set) var calls: [Call] = []
        private var registerErrors: [Error] = []
        private var savedSetting = false
        private var whileRegistering: (@Sendable () async -> Void)?
        private var whileReregistering: (@Sendable () async -> Void)?

        func failRegister(with errors: [Error]) {
            registerErrors = errors
        }

        func whileRegistering(_ body: @escaping @Sendable () async -> Void) {
            whileRegistering = body
        }

        func whileReregistering(_ body: @escaping @Sendable () async -> Void) {
            whileReregistering = body
        }

        func registerPush(relay _: WalletPushRelay, relayUrl: String, deviceToken: String) async throws -> WalletPushRegistration {
            calls.append(.register(relayUrl: relayUrl, token: deviceToken))
            await whileRegistering?()
            if !registerErrors.isEmpty {
                throw registerErrors.removeFirst()
            }
            savedSetting = true
            return WalletPushRegistration(relayUrl: relayUrl, handles: 1)
        }

        func reregisterPush(relay: WalletPushRelay) async throws -> WalletPushRegistration? {
            calls.append(.reregister)
            await whileReregistering?()
            return savedSetting ? WalletPushRegistration(relayUrl: PaykitPush.relayUrl(relay), handles: 1) : nil
        }

        func rotatePushKey(relay: WalletPushRelay) async throws -> WalletPushRegistration {
            calls.append(.rotate)
            return WalletPushRegistration(relayUrl: PaykitPush.relayUrl(relay), handles: 1)
        }

        func unregisterPush() async throws {
            calls.append(.unregister)
            savedSetting = false
        }

        func forgetSetting() {
            savedSetting = false
        }
    }

    private let hook = "https://relay.example/v1/hook"
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "PaykitPushTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func push(
        _ wallet: FakeWallet,
        origin: String? = "https://relay.example",
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) -> PaykitPush {
        PaykitPush(relayOrigin: origin, apnsEnv: .sandbox, defaults: defaults, openWallet: { wallet }, sleep: sleep)
    }

    func testARegistrationGoesToTheRelaysHookAndIsResumedForTheSameToken() async {
        let wallet = FakeWallet()
        let push = push(wallet)

        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        await push.sync(wallet)
        // After a restore the wallet keeps no setting, so the same token registers afresh.
        await wallet.forgetSetting()
        await push.sync(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [
            .register(relayUrl: hook, token: "aa"),
            .reregister,
            .reregister, .register(relayUrl: hook, token: "aa"),
        ])
    }

    func testANewTokenRegistersAndTurningNotificationsOffUnregisters() async {
        let wallet = FakeWallet()
        let push = push(wallet)

        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        await push.update(.init(deviceToken: "bb", isAllowed: true)).value
        await push.update(.init(deviceToken: "bb", isAllowed: false)).value
        await push.update(.init(deviceToken: "bb", isAllowed: false)).value

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.register(relayUrl: hook, token: "aa"), .register(relayUrl: hook, token: "bb"), .unregister])
        XCTAssertNil(defaults.string(forKey: PaykitPush.registeredTokenKey))
    }

    func testRelayRefusalsAreAnsweredAsTheGuideSays() async {
        let wallet = FakeWallet()
        let push = push(wallet)
        await wallet.failRegister(with: [
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "push_relay_quota_exceeded")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "client_not_now")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "push_relay_refused")),
        ])

        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        await push.sync(wallet)
        var calls = await wallet.calls
        XCTAssertEqual(
            calls,
            [.register(relayUrl: hook, token: "aa"), .rotate, .reregister, .register(relayUrl: hook, token: "aa")],
            "The rotated key's registration is resumed, and `client_not_now` waits"
        )

        await push.afterReceive(wallet)
        await push.afterReceive(wallet)

        calls = await wallet.calls
        XCTAssertEqual(calls.count, 6, "The feed's next receive tries once more, and the refusal ends it")
        XCTAssertNil(defaults.string(forKey: PaykitPush.registeredTokenKey), "A refused registration starts afresh next time")
    }

    func testARegistrationPutOffTwiceWaitsForTheNextTrigger() async {
        let wallet = FakeWallet()
        let push = push(wallet)
        let notNow = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "client_not_now"))
        await wallet.failRegister(with: [notNow, notNow])

        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        await push.afterReceive(wallet)
        await push.afterReceive(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.register(relayUrl: hook, token: "aa"), .register(relayUrl: hook, token: "aa")])
    }

    func testARegistrationThatOutlastsAWipeKeepsNothingAndOwesNothing() async {
        let wallet = FakeWallet()
        let push = push(wallet)
        await wallet.failRegister(with: [WalletError.NeedsUser(failure: PaykitFakeFailure(code: "client_not_now"))])
        await wallet.whileRegistering { await push.forget() }

        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        await push.afterReceive(wallet)
        await push.sync(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.register(relayUrl: hook, token: "aa"), .register(relayUrl: hook, token: "aa")], "No retry is owed")
        XCTAssertNil(defaults.string(forKey: PaykitPush.registeredTokenKey), "The next wallet registers afresh")
    }

    func testAResumeThatOutlastsASignOutRegistersNothingAfresh() async {
        let wallet = FakeWallet()
        let push = push(wallet)
        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        // The wallet keeps no setting to resume, and the identity leaves while the resume runs.
        await wallet.forgetSetting()
        await wallet.whileReregistering { await push.forget() }

        await push.sync(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.register(relayUrl: hook, token: "aa"), .reregister])
    }

    func testACallWhoseCallerStopsWaitingReturnsAtOnceAndTheNextWaitsForItsPaykitCall() async {
        let wallet = FakeWallet()
        let push = push(wallet)
        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        let registering = expectation(description: "registering")
        let release = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        // Paykit calls ignore cancellation: this one runs on until released.
        await wallet.whileRegistering {
            await withCheckedContinuation { continuation in
                release.withLock { $0 = continuation }
                registering.fulfill()
            }
        }

        let stuck = push.update(.init(deviceToken: "bb", isAllowed: true))
        await fulfillment(of: [registering], timeout: 5)
        stuck.cancel()
        await stuck.value
        // A call queued behind it whose caller stops waiting too never lets a later one through early.
        let middle = Task { await push.unregister(wallet) }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        middle.cancel()
        await middle.value
        let teardown = Task { await push.unregister(wallet) }
        for _ in 0 ..< 100 {
            await Task.yield()
        }

        var calls = await wallet.calls
        XCTAssertEqual(calls.last, .register(relayUrl: hook, token: "bb"), "No call overlaps the one still running")
        release.withLock { $0 }?.resume()
        await teardown.value
        calls = await wallet.calls
        XCTAssertEqual(calls.last, .unregister)
    }

    func testAnUnavailableRelayIsTriedAgainAfterItsWait() async {
        let wallet = FakeWallet()
        let waited = expectation(description: "waited")
        let push = push(wallet, sleep: { delay in
            XCTAssertEqual(delay, .milliseconds(1500))
            waited.fulfill()
        })
        await wallet.failRegister(with: [WalletError.RetryLater(failure: PaykitFakeFailure(code: "push_relay_unavailable", retryAfterMs: 1500))])

        await push.update(.init(deviceToken: "aa", isAllowed: true)).value
        await fulfillment(of: [waited], timeout: 2)
        while await wallet.calls.count < 2 {
            await Task.yield()
        }

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.register(relayUrl: hook, token: "aa"), .register(relayUrl: hook, token: "aa")])
    }

    func testInputsNotKnownYetLeaveTheRegistration() async {
        let wallet = FakeWallet()
        let push = push(wallet)
        await push.update(.init(deviceToken: "aa", isAllowed: true)).value

        // A cold launch, before iOS answers and APNs hands back the token.
        await push.update(.init(deviceToken: nil, isAllowed: nil)).value
        await push.update(.init(deviceToken: nil, isAllowed: true)).value

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.register(relayUrl: hook, token: "aa")])
        XCTAssertEqual(defaults.string(forKey: PaykitPush.registeredTokenKey), "aa")
    }

    func testUpdatesThatArriveOutOfOrderApplyTheLast() async {
        let wallet = FakeWallet()
        let push = push(wallet)

        let first = push.update(.init(deviceToken: "aa", isAllowed: true))
        let last = push.update(.init(deviceToken: "bb", isAllowed: true))
        await last.value
        await first.value

        let calls = await wallet.calls
        XCTAssertEqual(calls.last, .register(relayUrl: hook, token: "bb"))
        XCTAssertEqual(defaults.string(forKey: PaykitPush.registeredTokenKey), "bb")
    }

    func testWithoutARelayNothingRegisters() async {
        let wallet = FakeWallet()

        await push(wallet, origin: nil).update(.init(deviceToken: "aa", isAllowed: true)).value

        let calls = await wallet.calls
        XCTAssertEqual(calls, [])
    }
}
