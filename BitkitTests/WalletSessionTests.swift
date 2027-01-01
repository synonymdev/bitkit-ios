@testable import Bitkit
import BreezSdkSpark
import LDKNode
import XCTest

final class WalletSessionTests: XCTestCase {
    private enum LeafSelectionFailure {
        static let error = SdkError.SparkError("Failed to select leaves after all retries")
    }

    func testARetriedPaymentStopsOnceItsWalletIsWiped() async throws {
        let sessions = Bitkit.WalletSessions()
        var sends = 0

        do {
            try await sessions.bound {
                try await SparkManager.sendRetryingLeafSelection(retryDelay: .zero, canRetry: { true }) {
                    sends += 1
                    // The wipe lands while Spark still can't pick its coins, and the next wallet opens.
                    sessions.end()
                    sessions.open()
                    throw LeafSelectionFailure.error
                }
            }
            XCTFail("The payment must not go out")
        } catch {
            XCTAssertTrue(error is SdkError)
        }

        XCTAssertEqual(sends, 1)
    }

    func testWorkOfAWipedWalletDoesNotStart() async {
        let sessions = Bitkit.WalletSessions()
        let wiped = sessions.current
        sessions.end()
        sessions.open()

        do {
            try await sessions.within(wiped) { XCTFail("The work must not run") }
            XCTFail("The work must be refused")
        } catch {
            XCTAssertTrue(error is Bitkit.WalletSessionEnded)
        }
    }

    func testTasksInheritTheWalletTheyWereStartedIn() async throws {
        let sessions = Bitkit.WalletSessions()

        let isEnded = try await sessions.bound {
            let task = Task { () -> Bool in
                while !Task.isCancelled, !Bitkit.WalletSession.isCallerEnded {
                    await Task.yield()
                }
                return Bitkit.WalletSession.isCallerEnded
            }
            sessions.end()
            sessions.open()
            return await task.value
        }

        XCTAssertTrue(isEnded)
        XCTAssertFalse(sessions.current.isEnded)
    }

    func testAWipeCancelsLaunchedWork() async throws {
        let sessions = Bitkit.WalletSessions()
        let cancelled = expectation(description: "cancelled")
        sessions.launch {
            try? await Task.sleep(for: .seconds(60))
            if Task.isCancelled {
                cancelled.fulfill()
            }
        }

        sessions.end()

        await fulfillment(of: [cancelled], timeout: 5)
        try await sessions.openOnceOver()
    }

    func testTheNextWalletWaitsForTheWipedOne() async throws {
        let sessions = Bitkit.WalletSessions()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let started = expectation(description: "started")
        let payment = Task {
            try await sessions.bound {
                started.fulfill()
                for await _ in gate {}
            }
        }
        await fulfillment(of: [started], timeout: 5)
        sessions.end()

        let nextWallet = Task { try await StartupHandler.waitForPreviousWallet(sessions: sessions) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(sessions.current.isEnded, "The next wallet must not open beside a running payment")

        release.finish()
        try await payment.value
        try await nextWallet.value
        XCTAssertFalse(sessions.current.isEnded)
    }

    func testAPromptAWipeTookAwayDoesNotHoldTheNextWallet() async throws {
        let sessions = Bitkit.WalletSessions()
        let (prompt, answer) = AsyncStream<Void>.makeStream()
        let asking = expectation(description: "asking")
        let payment = Task {
            try await sessions.carried {
                asking.fulfill()
                for await _ in prompt {}
                try await sessions.bound { XCTFail("The payment must not go on") }
            }
        }
        await fulfillment(of: [asking], timeout: 5)
        sessions.end()

        try await StartupHandler.waitForPreviousWallet(sessions: sessions)
        XCTAssertFalse(sessions.current.isEnded)

        answer.finish()
        let result = await payment.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is Bitkit.WalletSessionEnded) }
    }

    func testOnlyTheWalletAskedForLastIsOpened() async throws {
        let sessions = Bitkit.WalletSessions()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let working = expectation(description: "working")
        let work = Task { try await sessions.bound { working.fulfill(); for await _ in gate {} } }
        await fulfillment(of: [working], timeout: 5)
        sessions.end()

        let first = Task { try await StartupHandler.waitForPreviousWallet(sessions: sessions) }
        try await Task.sleep(for: .milliseconds(100))
        let second = Task { try await StartupHandler.waitForPreviousWallet(sessions: sessions) }
        try await Task.sleep(for: .milliseconds(100))
        release.finish()
        try await work.value

        let replaced = await first.result
        XCTAssertThrowsError(try replaced.get()) { XCTAssertTrue($0 is CancellationError) }
        try await second.value
        XCTAssertFalse(sessions.current.isEnded)
    }

    func testABroadcastRefusedByAWipeCountsAsNotSent() async throws {
        let sessions = Bitkit.WalletSessions()
        let wiped = sessions.current
        sessions.end()

        do {
            _ = try await PreparedOnchainSendNotSubmitted.onWipe {
                try await sessions.within(wiped) { XCTFail("The broadcast must not run") }
            }
            XCTFail("The broadcast must be refused")
        } catch {
            XCTAssertTrue(error is PreparedOnchainSendNotSubmitted)
        }
    }

    func testALightningSendRefusedByAWipeDoesNotCountAsNotSent() {
        XCTAssertFalse(Bitkit.PaykitPaymentProofService.submissionSentNothing(Bitkit.WalletSessionEnded()))
        XCTAssertFalse(Bitkit.PaykitPaymentProofService.submissionSentNothing(Bitkit.AppError(error: Bitkit.WalletSessionEnded())))
    }

    func testAnEventOfAWipedWalletIsNotDelivered() async throws {
        let sessions = Bitkit.WalletSessions()
        let event = LDKNode.Event.paymentReceived(paymentId: "aa", paymentHash: "aa", amountMsat: 1000, customRecords: [])
        var delivered = 0

        try await sessions.bound {
            _ = await Bitkit.LightningService.shared.deliverEvent(event, onEvent: { _ in delivered += 1 })
            sessions.end()
            _ = await Bitkit.LightningService.shared.deliverEvent(event, onEvent: { _ in delivered += 1 })
        }

        XCTAssertEqual(delivered, 1)
    }

    @MainActor
    func testABalanceRefreshOfAWipedWalletSavesNothing() async {
        let key = "maxSendChannelSats"
        let saved = UserDefaults.standard.object(forKey: key)
        let wallet = Bitkit.WalletViewModel()
        UserDefaults.standard.removeObject(forKey: key)
        Bitkit.WalletSessions.shared.end()
        defer {
            Bitkit.WalletSessions.shared.open()
            UserDefaults.standard.set(saved, forKey: key)
        }

        await wallet.updateBalanceState()

        XCTAssertNil(UserDefaults.standard.object(forKey: key), "The next wallet must not get the wiped one's limit")
    }

    @MainActor
    func testALateSparkOptimizationOfAWipedWalletLeavesNothing() async throws {
        let key = "sparkOptimizationActivityAt"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let sessions = Bitkit.WalletSessions()

        try await sessions.bound {
            sessions.end()
            SparkManager.shared.noteOptimization(.cancelled)
        }

        XCTAssertNil(UserDefaults.standard.object(forKey: key))
    }

    func testANodeRestartOfAWipedWalletStopsBeforeTheNextWalletOpens() async throws {
        let sessions = Bitkit.WalletSessions()
        let service = Bitkit.LightningService.shared
        let started = expectation(description: "started")
        let (wiped, signalWiped) = AsyncStream<Void>.makeStream()
        let isOver = LockedFlag()
        let isOpen = LockedFlag()
        let isDrained = LockedFlag()
        var stopRequestedBeforeTheWipe: Bool?
        var stopRequestedAfterTheWipe: Bool?

        let restart = Task {
            try await service.queueRestart(sessions: sessions) { stopRequested in
                stopRequestedBeforeTheWipe = stopRequested()
                started.fulfill()
                for await _ in wiped {}
                stopRequestedAfterTheWipe = stopRequested()
                isOver.set()
            }
        }
        await fulfillment(of: [started], timeout: 10)
        sessions.end()
        let drain = Task {
            await service.waitForRestarts()
            isDrained.set()
        }
        let next = Task {
            try await sessions.openOnceOver()
            isOpen.set()
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(isOpen.isSet, "The next wallet must wait for the restart")
        XCTAssertFalse(isDrained.isSet, "The wipe must not look for a node while a restart can still build one")

        signalWiped.finish()
        try await restart.value
        await drain.value
        try await next.value

        XCTAssertTrue(isOver.isSet)
        XCTAssertEqual(stopRequestedBeforeTheWipe, false)
        XCTAssertEqual(stopRequestedAfterTheWipe, true, "No node of the wiped wallet may start")
    }

    func testANodeRestartOfAWipedWalletDoesNotBegin() async {
        let sessions = Bitkit.WalletSessions()
        sessions.end()

        do {
            try await Bitkit.LightningService.shared.queueRestart(sessions: sessions) { _ in XCTFail("The restart must not run") }
            XCTFail("The restart must be refused")
        } catch {
            XCTAssertTrue(error is Bitkit.WalletSessionEnded)
        }
    }

    @MainActor
    func testAFailedAddressTypeChangeOfAWipedWalletRestoresNothing() async {
        snapshotAppDefaultsDomain()
        let settings = Bitkit.SettingsViewModel.shared
        settings.resetToDefaults()
        defer {
            Bitkit.WalletSessions.shared.open()
            settings.resetToDefaults()
        }
        UserDefaults.standard.set("wiped-address", forKey: "onchainAddress")
        UserDefaults.standard.set("bitcoin:wiped-address", forKey: "bip21")

        let isChanged = await settings.updateAddressType(.taproot) { _ in try self.wipeDuringAChange(of: settings) }

        XCTAssertFalse(isChanged)
        XCTAssertNil(UserDefaults.standard.string(forKey: "onchainAddress"), "The next wallet must not show the wiped one's address")
        XCTAssertNil(UserDefaults.standard.string(forKey: "bip21"))
        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit)
        XCTAssertNil(settings.lastAddressTypeError)
    }

    @MainActor
    func testAFailedMonitoringChangeOfAWipedWalletRestoresNothing() async {
        snapshotAppDefaultsDomain()
        let settings = Bitkit.SettingsViewModel.shared
        settings.resetToDefaults()
        defer {
            Bitkit.WalletSessions.shared.open()
            settings.resetToDefaults()
        }
        settings.addressTypesToMonitor = [.nativeSegwit, .nestedSegwit]

        let isChanged = await settings.setMonitoring(.taproot, enabled: true) { _ in try self.wipeDuringAChange(of: settings) }

        XCTAssertFalse(isChanged)
        XCTAssertEqual(settings.addressTypesToMonitor, [.nativeSegwit])
        XCTAssertNil(settings.lastAddressTypeError)
    }

    @MainActor
    private func wipeDuringAChange(of settings: Bitkit.SettingsViewModel) throws {
        Bitkit.WalletSessions.shared.end()
        UserDefaults.standard.removeObject(forKey: "onchainAddress")
        UserDefaults.standard.removeObject(forKey: "bip21")
        settings.resetToDefaults()
        throw CancellationError()
    }

    func testALateRetryKeyOfAWipedWalletIsNotKept() async throws {
        let stored = UserDefaults.standard.data(forKey: "sparkSendAttempts")
        defer { UserDefaults.standard.set(stored, forKey: "sparkSendAttempts") }
        let sessions = Bitkit.WalletSessions()
        let paymentHash = "wallet-session-test"

        try await sessions.bound {
            sessions.end()
            Bitkit.SparkSendAttempts.set(paymentHash: paymentHash, attempt: 1, amountSats: 1, expiresAt: .max, now: 0)
        }

        XCTAssertNil(Bitkit.SparkSendAttempts.latest(paymentHash: paymentHash))
    }

    func testQueuedDatabaseWorkOfAWipedWalletIsRefused() async throws {
        let sessions = Bitkit.WalletSessions()

        try await sessions.bound {
            sessions.end()
            do {
                try await Bitkit.ServiceQueue.background(.core) { XCTFail("The work must not run") }
                XCTFail("The work must be refused")
            } catch {}
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }
}
