@testable import Bitkit
import Foundation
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

        func failRegister(with errors: [Error]) {
            registerErrors = errors
        }

        func registerPush(relay _: WalletPushRelay, relayUrl: String, deviceToken: String) async throws -> WalletPushRegistration {
            calls.append(.register(relayUrl: relayUrl, token: deviceToken))
            if !registerErrors.isEmpty {
                throw registerErrors.removeFirst()
            }
            savedSetting = true
            return WalletPushRegistration(relayUrl: relayUrl, handles: 1)
        }

        func reregisterPush(relay: WalletPushRelay) async throws -> WalletPushRegistration? {
            calls.append(.reregister)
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

        await push.update(.init(deviceToken: "aa", isAllowed: true))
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

        await push.update(.init(deviceToken: "aa", isAllowed: true))
        await push.update(.init(deviceToken: "bb", isAllowed: true))
        await push.update(.init(deviceToken: "bb", isAllowed: false))
        await push.update(.init(deviceToken: "bb", isAllowed: false))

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

        await push.update(.init(deviceToken: "aa", isAllowed: true))
        await push.sync(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [
            .register(relayUrl: hook, token: "aa"), .rotate,
            // `client_not_now` is called once more, then the refusal leaves nothing kept.
            .register(relayUrl: hook, token: "aa"), .register(relayUrl: hook, token: "aa"),
        ])
        XCTAssertNil(defaults.string(forKey: PaykitPush.registeredTokenKey), "A refused registration starts afresh next time")
    }

    func testAnUnavailableRelayIsTriedAgainAfterItsWait() async {
        let wallet = FakeWallet()
        let waited = expectation(description: "waited")
        let push = push(wallet, sleep: { delay in
            XCTAssertEqual(delay, .milliseconds(1500))
            waited.fulfill()
        })
        await wallet.failRegister(with: [WalletError.RetryLater(failure: PaykitFakeFailure(code: "push_relay_unavailable", retryAfterMs: 1500))])

        await push.update(.init(deviceToken: "aa", isAllowed: true))
        await fulfillment(of: [waited], timeout: 2)
        while await wallet.calls.count < 2 {
            await Task.yield()
        }

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.register(relayUrl: hook, token: "aa"), .register(relayUrl: hook, token: "aa")])
    }

    func testWithoutARelayNothingRegisters() async {
        let wallet = FakeWallet()

        await push(wallet, origin: nil).update(.init(deviceToken: "aa", isAllowed: true))

        let calls = await wallet.calls
        XCTAssertEqual(calls, [])
    }
}
