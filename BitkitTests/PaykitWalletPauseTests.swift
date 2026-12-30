@testable import Bitkit
import Combine
import os
import Paykit
import XCTest

final class PaykitWalletPauseTests: XCTestCase {
    private struct Failure: Error, Equatable {
        let step: String
    }

    /// Runs a take-back whose `failing` steps fail, and answers with the steps it took.
    private func takeBack(failing: Set<String> = [], mayRestore: Bool = true) async -> (steps: [String], error: Error?) {
        let steps = OSAllocatedUnfairLock(initialState: [String]())
        let step: @Sendable (String) throws -> Void = { name in
            steps.withLock { $0.append(name) }
            if failing.contains(name) {
                throw Failure(step: name)
            }
        }
        let store = PaykitStoreBackup.Store(appId: Data([0xC1]), cursor: .init(generation: 3, sequence: 9), data: Data([5]))
        let takeBack = PaykitTakeBack(
            newestBackup: {
                try step("fetch")
                return store
            },
            closeWallet: { restore in
                try step("close")
                try await restore()
            },
            mayRestore: { mayRestore },
            forgetLists: {
                try? step("forget lists")
            },
            restore: { backup in
                XCTAssertEqual(backup, store)
                try step("restore")
            },
            openWallet: {
                do {
                    try step("open")
                    return nil
                } catch {
                    return error
                }
            }
        )
        do {
            try await takeBack.run()
            return (steps.withLock { $0 }, nil)
        } catch {
            return (steps.withLock { $0 }, error)
        }
    }

    func testTheNewestBackupIsRestoredWhileTheWalletIsClosed() async {
        let result = await takeBack()
        XCTAssertEqual(result.steps, ["fetch", "close", "forget lists", "restore", "open"])
        XCTAssertNil(result.error)
    }

    func testAFailedTakeBackSaysSoWithTheWalletOpenAgain() async {
        let cases: [(failing: String, steps: [String])] = [
            // Nothing changed yet, so the wallet stays open.
            ("fetch", ["fetch"]),
            ("close", ["fetch", "close", "open"]),
            ("restore", ["fetch", "close", "forget lists", "restore", "open"]),
            ("open", ["fetch", "close", "forget lists", "restore", "open"]),
        ]
        for (failing, steps) in cases {
            let result = await takeBack(failing: [failing])
            XCTAssertEqual(result.steps, steps, failing)
            XCTAssertEqual(result.error as? Failure, Failure(step: failing))
        }
        let both = await takeBack(failing: ["restore", "open"])
        XCTAssertEqual(both.error as? Failure, Failure(step: "restore"), "The first failure is the cause")
    }

    /// As after a wipe or a sign-out while the backup was read.
    func testNothingIsRestoredOnceTheWalletIsNoLongerTheOneTheBackupWasReadFor() async {
        let result = await takeBack(mayRestore: false)
        XCTAssertEqual(result.steps, ["fetch", "close", "open"])
        guard case .walletUnavailable = result.error as? PaykitRequestsError else { return XCTFail("\(String(describing: result.error))") }
    }

    /// The leave ends the same for it, and what is backed up is the other phone's then.
    func testAPauseNobodyToldOfYetIsFoundAsTheAppLeaves() async {
        defer {
            PaykitWalletPause.shared.set(false)
            PaykitPaymentWaits.setClosing(false)
        }
        let answers: [(pause: Result<WalletPause?, Error>, outcome: LeaveOutcome, stands: Bool)] = [
            (.success(nil), .left, false),
            (.success(WalletPause(n: 2, seenAtMs: 1)), .left, true),
            (.failure(WalletError.Closed), .left, true),
            // Only the leave finds it out.
            (.success(nil), .takenOver, true),
        ]
        for (pause, outcome, stands) in answers {
            PaykitWalletPause.shared.set(false)
            let wallet = LeavingWallet(pause: pause, outcome: .success(outcome))

            await PaykitWalletService.operations.leave(wallet)

            XCTAssertEqual(PaykitWalletPause.shared.stands, stands, "\(pause), \(outcome)")
            XCTAssertEqual(wallet.calls.withLock { $0 }, ["paused", "leaveDispatch"])
        }
    }

    /// Its copy in the wallet backup is removed only then.
    func testAnAppLeftForGoodOnlyWhenPaykitSaysSoAndNoOtherPhoneTookOver() async {
        defer {
            PaykitWalletPause.shared.set(false)
            PaykitPaymentWaits.setClosing(false)
        }
        let taken = WalletPause(n: 2, seenAtMs: 1)
        let answers: [(pause: WalletPause?, outcome: Result<LeaveOutcome, Error>, hasLeft: Bool)] = [
            (nil, .success(.left), true),
            (nil, .success(.takenOver), false),
            (nil, .success(.pending), false),
            (nil, .failure(WalletError.Closed), false),
            (taken, .success(.left), false),
        ]
        for (pause, outcome, hasLeft) in answers {
            PaykitWalletPause.shared.set(false)

            await PaykitWalletService.operations.leave(LeavingWallet(pause: .success(pause), outcome: outcome))

            XCTAssertEqual(PaykitWalletService.hasLeftForGood(), hasLeft, "\(outcome)")
            XCTAssertFalse(PaykitWalletService.hasLeftForGood(), "It says nothing of the next one")
        }
    }

    /// A wallet with no Rust object behind it.
    final class LeavingWallet: NativeWallet, @unchecked Sendable {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        var onShutdown: () -> Void = {}
        private let pause: Result<WalletPause?, Error>
        private let outcome: Result<LeaveOutcome, Error>
        private let loss: AccountLoss?

        init(pause: Result<WalletPause?, Error>, outcome: Result<LeaveOutcome, Error> = .success(.left), loss: AccountLoss? = nil) {
            self.pause = pause
            self.outcome = outcome
            self.loss = loss
            super.init(noPointer: NoPointer())
        }

        required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
            fatalError("fakes have no pointer")
        }

        override func paused() async throws -> WalletPause? {
            calls.withLock { $0.append("paused") }
            return try pause.get()
        }

        override func restoreState() async throws -> WalletRestoreState {
            WalletRestoreState(reconciling: false, cursor: nil, alarm: nil)
        }

        override func accountLoss() async throws -> AccountLoss? {
            loss
        }

        override func leaveDispatch(limitMs _: UInt64) async throws -> LeaveOutcome {
            calls.withLock { $0.append("leaveDispatch") }
            return try outcome.get()
        }

        override func shutdown() async throws {
            onShutdown()
        }
    }

    func testOnlyPaykitsRefusalOfAPausedWalletTellsOfThePause() {
        let pause = PaykitWalletPause()
        let others: [Error] = [
            WalletError.Recovery(failure: PaykitFakeFailure(code: "stopped")),
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "paused")),
            WalletError.Closed,
            URLError(.notConnectedToInternet),
        ]
        for error in others {
            XCTAssertFalse(pause.isTold(by: error), "\(error)")
        }
        XCTAssertFalse(pause.stands)

        XCTAssertTrue(pause.isTold(by: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))))
        XCTAssertTrue(pause.stands)
    }

    func testALateRefusalOfAWalletThatWasReplacedDoesntPauseTheNextOne() {
        let pause = PaykitWalletPause()
        let refusal = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        let version = pause.version

        // Another wallet opens.
        pause.set(false)
        XCTAssertTrue(pause.isTold(by: refusal, at: version), "It still is a refusal, so what was refused ends")
        XCTAssertFalse(pause.stands)

        XCTAssertTrue(pause.isTold(by: refusal, at: pause.version))
        XCTAssertTrue(pause.stands)
    }

    func testTheScreensHearOfAChangeAlone() {
        let pause = PaykitWalletPause()
        var changes = 0
        let listener = NotificationCenter.default.publisher(for: PaykitWalletPause.changedNotification).sink { _ in changes += 1 }
        defer { listener.cancel() }

        for stands in [false, true, true, false] {
            pause.set(stands)
        }

        XCTAssertEqual(changes, 2)
    }

    func testEveryLanguageHasTheNotice() throws {
        let keys = ["subscriptions__phone_paused_title", "subscriptions__phone_paused_description", "subscriptions__phone_paused_use"]
        let languages = Bundle.main.localizations.filter { $0 != "Base" }
        XCTAssertGreaterThan(languages.count, 10)
        for language in languages {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), language)
            let bundle = try XCTUnwrap(Bundle(path: path), language)
            for key in keys {
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: key, table: nil), key, language)
            }
        }
    }
}
