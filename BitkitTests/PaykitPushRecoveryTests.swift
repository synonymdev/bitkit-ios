@testable import Bitkit
import Paykit
import XCTest

final class PaykitPushRecoveryTests: XCTestCase {
    private let relay = WalletPushRelay(origin: "https://relay.example", platform: .apns(env: .sandbox))
    private let registration = WalletPushRegistration(relayUrl: "https://relay.example/v1/hook", handles: 1)

    private final class RelayFailure: WalletFailure, @unchecked Sendable {
        private let fakeCode: String
        private let fakeRetryAfterMs: UInt64?

        init(_ code: String, retryAfterMs: UInt64? = nil) {
            fakeCode = code
            fakeRetryAfterMs = retryAfterMs
            super.init(noPointer: NoPointer())
        }

        required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
            fatalError("fakes have no pointer")
        }

        override func code() -> String {
            fakeCode
        }

        override func retryAfterMs() -> UInt64? {
            fakeRetryAfterMs
        }
    }

    private final class FakeWallet: PaykitPushWallet {
        var rotations = 0
        let registration: WalletPushRegistration

        init(_ registration: WalletPushRegistration) {
            self.registration = registration
        }

        func rotatePushKey(relay _: WalletPushRelay) async throws -> WalletPushRegistration {
            rotations += 1
            return registration
        }
    }

    private func recover(
        _ error: WalletError, wallet: FakeWallet? = nil, register: @escaping () async throws -> WalletPushRegistration,
        awaitFeedRead: @escaping () async throws -> Void = {}, waits: ((Duration) -> Void)? = nil
    ) async throws -> WalletPushRegistration {
        try await PaykitPushRecovery.recover(
            error, wallet: wallet ?? FakeWallet(registration), relay: relay, register: register, awaitFeedRead: awaitFeedRead,
            sleep: { waits?($0) }
        )
    }

    func testAFullRelayQuotaRotatesThePushKey() async throws {
        let wallet = FakeWallet(registration)

        let result = try await recover(.NeedsUser(failure: RelayFailure(PaykitPushRecovery.relayQuotaExceeded)), wallet: wallet) {
            XCTFail("A full quota rotates rather than registers")
            return self.registration
        }

        XCTAssertEqual(result.relayUrl, registration.relayUrl)
        XCTAssertEqual(wallet.rotations, 1)
    }

    func testClientNotNowWaitsForTheFeedReadAndRegistersOnceMore() async throws {
        var steps: [String] = []

        _ = try await recover(
            .NeedsUser(failure: RelayFailure(PaykitPushRecovery.clientNotNow)),
            register: { steps.append("register"); return self.registration },
            awaitFeedRead: { steps.append("feed read") }
        )

        XCTAssertEqual(steps, ["feed read", "register"])
    }

    func testClientNotNowRefusedAgainFailsWithoutALoop() async {
        let refusal = WalletError.NeedsUser(failure: RelayFailure(PaykitPushRecovery.clientNotNow))
        var registers = 0

        do {
            _ = try await recover(refusal, register: { registers += 1; throw refusal })
            XCTFail("A second refusal fails")
        } catch {}

        XCTAssertEqual(registers, 1)
    }

    func testAnUnavailableRelayIsAskedAgainAfterItsWaitUpToThreeTimes() async {
        let unavailable = WalletError.RetryLater(failure: RelayFailure(PaykitPushRecovery.relayUnavailable, retryAfterMs: 5000))
        var registers = 0
        var waits: [Duration] = []

        do {
            _ = try await recover(unavailable, register: { registers += 1; throw unavailable }, waits: { waits.append($0) })
            XCTFail("A relay that stays unavailable fails")
        } catch {}

        XCTAssertEqual(registers, PaykitPushRecovery.relayRetries)
        XCTAssertEqual(waits, [.seconds(5), .seconds(5), .seconds(5)])
    }

    func testAnUnknownOutcomeRegistersAgain() async throws {
        var registers = 0

        _ = try await recover(.OutcomeUnknown(failure: RelayFailure("push_relay_timeout")), register: {
            registers += 1
            return self.registration
        })

        XCTAssertEqual(registers, 1)
    }

    func testInvalidInputIsASetupErrorAndNeverRetried() async {
        var registers = 0

        do {
            _ = try await recover(.InvalidInput(field: "relay_url"), register: { registers += 1; return self.registration })
            XCTFail("Invalid input fails")
        } catch {}

        XCTAssertEqual(registers, 0)
    }

    func testTheRelayRetryWaitFollowsTheRelayWithinTheCap() {
        XCTAssertEqual(PaykitPushRecovery.relayRetryDelay(retryAfterMs: nil), .seconds(30))
        XCTAssertEqual(PaykitPushRecovery.relayRetryDelay(retryAfterMs: 5000), .seconds(5))
        XCTAssertEqual(PaykitPushRecovery.relayRetryDelay(retryAfterMs: 5_000_000), .seconds(3600))
    }
}
