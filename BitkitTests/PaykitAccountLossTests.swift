@testable import Bitkit
import os
import Paykit
import XCTest

final class PaykitAccountLossTests: XCTestCase {
    private let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 3, reason: .dataLost)
    private let suite = "PaykitAccountLossTests"

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        addTeardownBlock { [suite] in UserDefaults().removePersistentDomain(forName: suite) }
    }

    private func accountLoss(_ state: PaykitAccountLoss.State = .none) -> PaykitAccountLoss {
        let accountLoss = PaykitAccountLoss(defaults: { [suite] in UserDefaults(suiteName: suite) ?? .standard })
        accountLoss.found(state, at: accountLoss.version)
        return accountLoss
    }

    // MARK: Requests from before the loss

    func testAReconciliationIsKeptForItsGenerationAndEarlierOnesAlsoAfterARestart() {
        let file = PaykitStateFile<PaykitAccountLoss.Reconciled>(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("reconciled-\(UUID().uuidString).json")
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: file.url) }
        func opened() -> PaykitAccountLoss {
            PaykitAccountLoss(reconciledFile: file, appId: { Data([4]) })
        }
        opened().accountWasReconciled(at: PaykitAccountLoss.firstGeneration)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path), "Nothing was lost")
        XCTAssertFalse(opened().isReconciled(since: 2))

        opened().accountWasReconciled(at: 3)
        let restarted = opened()
        // One that began at an earlier generation ended last.
        restarted.accountWasReconciled(at: 2)
        XCTAssertEqual([2, 3, 4].map(restarted.isReconciled(since:)), [true, true, false])
        for state in [PaykitAccountLoss.State.lost(loss), .inRing(loss)] {
            restarted.found(state, at: restarted.version)
            XCTAssertFalse(restarted.isReconciled(since: 3), "\(state)")
        }
    }

    /// As after the app was removed from its identity, when a new one is set up in the same store.
    func testAReconciliationCountsOnlyForTheAppThatMadeIt() throws {
        let file = PaykitStateFile<PaykitAccountLoss.Reconciled>(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("reconciled-\(UUID().uuidString).json")
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: file.url) }
        let appId = OSAllocatedUnfairLock<Data?>(initialState: Data([4]))
        let accountLoss = PaykitAccountLoss(reconciledFile: file, appId: { appId.withLock { $0 } })
        try Data(#"{"generation":2}"#.utf8).write(to: file.url)
        XCTAssertFalse(accountLoss.isReconciled(since: 2), "It doesn't say which app that was")
        accountLoss.accountWasReconciled(at: 2)
        XCTAssertTrue(accountLoss.isReconciled(since: 2))

        for next in [nil, Data([5])] {
            appId.withLock { $0 = next }
            XCTAssertFalse(accountLoss.isReconciled(since: 2), "\(String(describing: next))")
        }
        accountLoss.accountWasReconciled(at: 2)
        XCTAssertTrue(accountLoss.isReconciled(since: 2))
    }

    // MARK: Asking the user

    func testTheUserIsAskedOnceForEachLoss() async {
        let first = ContactRestartTimedSheet(loss: accountLoss(.lost(loss)))
        let asks = await first.shouldShow()
        XCTAssertTrue(asks)
        first.onShown()

        for state in [PaykitAccountLoss.State.lost(loss), .inRing(loss)] {
            let asksAgain = await ContactRestartTimedSheet(loss: accountLoss(state)).shouldShow()
            XCTAssertFalse(asksAgain, "after another launch: \(state)")
        }
        let next = AccountLoss(dispatchOrigin: loss.dispatchOrigin, generation: 4, reason: .dataContradicts)
        XCTAssertTrue(accountLoss(.lost(next)).asksUser)
        XCTAssertTrue(accountLoss(.inRing(next)).asksUser)
    }

    func testTheNextIdentityIsAskedForItsOwnLoss() {
        let accountLoss = accountLoss(.lost(loss))
        accountLoss.userWasAsked()

        accountLoss.reset()
        XCTAssertEqual(accountLoss.state, .none)
        accountLoss.found(.lost(loss), at: accountLoss.version)

        XCTAssertTrue(accountLoss.asksUser)
    }

    func testNothingAsksWithoutALossThatPaykitTells() {
        for state in [PaykitAccountLoss.State.none, .lost(nil), .inRing(nil)] {
            XCTAssertFalse(accountLoss(state).asksUser, "\(state)")
        }
    }

    // MARK: Start

    func testALossIsPassedOnUnchangedAndASecondTapStartsNothing() async throws {
        for lost in [loss, nil] {
            let accountLoss = accountLoss(.lost(lost))
            let started = OSAllocatedUnfairLock(initialState: [AccountLoss?]())
            let (answer, answers) = AsyncStream<Void>.makeStream()

            let first = Task {
                try await PaykitWalletService.startAccountAgain(accountLoss) { loss in
                    started.withLock { $0.append(loss) }
                    for await _ in answer {}
                }
            }
            for _ in 0 ..< 500 where started.withLock({ $0.isEmpty }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(accountLoss.state, .running(lost))
            XCTAssertFalse(accountLoss.asksUser)
            let isSecond = try await PaykitWalletService.startAccountAgain(accountLoss) { loss in started.withLock { $0.append(loss) } }
            XCTAssertFalse(isSecond)
            // What the feed still reads of the old account changes nothing.
            accountLoss.found(.lost(lost), at: accountLoss.version)
            accountLoss.found(.none, at: accountLoss.version)
            XCTAssertEqual(accountLoss.state, .running(lost))

            answers.finish()
            let isFirst = try await first.value
            XCTAssertTrue(isFirst)
            XCTAssertEqual(started.withLock { $0 }, [lost])
            XCTAssertEqual(accountLoss.state, .none)
        }
    }

    /// Paykit finishes a start whose answer was lost when it is asked for the same loss again, and begins no second one.
    func testAStartThatFailedOrEndedUnclearIsMadeAgainOnlyByTheUserAndForTheSameLoss() async throws {
        let failures: [WalletError] = [
            .RetryLater(failure: PaykitFakeFailure(code: "unreachable")), .OutcomeUnknown(failure: PaykitFakeFailure(code: "maybe_sent")),
        ]
        for failure in failures {
            let accountLoss = accountLoss(.lost(loss))
            let started = OSAllocatedUnfairLock(initialState: [AccountLoss?]())

            do {
                try await PaykitWalletService.startAccountAgain(accountLoss) { loss in
                    started.withLock { $0.append(loss) }
                    throw failure
                }
                XCTFail("The user has to hear of it")
            } catch is WalletError {}
            XCTAssertEqual(accountLoss.state, .lost(loss))
            XCTAssertEqual(started.withLock { $0 }, [loss], "Nothing starts it again by itself")

            try await PaykitWalletService.startAccountAgain(accountLoss) { loss in started.withLock { $0.append(loss) } }
            XCTAssertEqual(started.withLock { $0 }, [loss, loss])
            XCTAssertEqual(accountLoss.state, .none)
        }
    }

    func testAnAccountThatStartedAgainHasThePhoneRegisterForNotificationsAgain() async {
        for failure in [nil, WalletError.RetryLater(failure: PaykitFakeFailure(code: "unreachable"))] {
            let ends = OSAllocatedUnfairLock(initialState: 0)
            _ = try? await PaykitWalletService.startAccountAgain(
                accountLoss(.lost(loss)), start: { _ in
                    if let failure {
                        throw failure
                    }
                }, pushEnded: { ends.withLock { $0 += 1 } }
            )
            XCTAssertEqual(ends.withLock { $0 }, failure == nil ? 1 : 0)
        }
    }

    /// As after a start in Pubky Ring, or one whose answer was lost.
    func testTheFirstReadThatFindsALostAccountRunningHasThePhoneRegisterForNotificationsAgain() async {
        for state in [PaykitAccountLoss.State.none, .lost(loss), .inRing(loss)] {
            let accountLoss = accountLoss(state)
            let ends = OSAllocatedUnfairLock(initialState: 0)
            for _ in 1 ... 2 {
                await PaykitWalletService.accountRuns(at: accountLoss.version, accountLoss, pushEnded: { ends.withLock { $0 += 1 } })
            }
            XCTAssertEqual(ends.withLock { $0 }, state == .none ? 0 : 1, "\(state)")
        }
    }

    func testAStartWhoseAnswerWasLostIsNotOfferedOnceAReadFindsItDone() async throws {
        let accountLoss = accountLoss(.lost(loss))
        _ = try? await PaykitWalletService.startAccountAgain(accountLoss) { _ in
            throw WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "maybe_sent"))
        }

        accountLoss.found(.none, at: accountLoss.version)

        let isMade = try await PaykitWalletService.startAccountAgain(accountLoss) { _ in XCTFail("The account is back") }
        XCTAssertFalse(isMade)
    }

    func testAPubkyBitkitNoLongerSignsForStartsAgainInRing() async throws {
        for refusal in [WalletError.NotSigner, .SignerRestoreRequired] {
            let accountLoss = accountLoss(.lost(loss))
            do {
                try await PaykitWalletService.startAccountAgain(accountLoss) { _ in throw refusal }
                XCTFail("expected the refusal")
            } catch is WalletError {}
            XCTAssertEqual(accountLoss.state, .inRing(loss))

            accountLoss.found(.lost(loss), at: accountLoss.version)
            XCTAssertEqual(accountLoss.state, .inRing(loss), "The next read finds the same loss")
            let isMade = try await PaykitWalletService.startAccountAgain(accountLoss) { _ in XCTFail("Bitkit never signs then") }
            XCTAssertFalse(isMade)
        }
    }

    func testAStartEndsAStopOfTheSignerWithoutALoss() async throws {
        let accountLoss = accountLoss()
        accountLoss.signerFound(isStopped: true, at: accountLoss.version)
        accountLoss.found(.none, at: accountLoss.version)
        XCTAssertEqual(accountLoss.offered, .lost(nil), "The wallet's reads say nothing of the signer")

        do {
            try await PaykitWalletService
                .startAccountAgain(accountLoss) { _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "away")) }
            XCTFail("The user has to hear of it")
        } catch is WalletError {}
        XCTAssertEqual(accountLoss.offered, .lost(nil))
        XCTAssertEqual(accountLoss.state, .none, "The wallet lost nothing")

        let isMade = try await PaykitWalletService.startAccountAgain(accountLoss) { loss in
            XCTAssertNil(loss)
            XCTAssertEqual(accountLoss.offered, .running(nil))
        }
        XCTAssertTrue(isMade)
        XCTAssertEqual(accountLoss.offered, .none)
    }

    func testAStoppedSignerHidesNoLossOfTheWallet() async throws {
        let accountLoss = accountLoss(.lost(loss))
        accountLoss.signerFound(isStopped: true, at: accountLoss.version)
        XCTAssertEqual(accountLoss.offered, .lost(loss))

        _ = try? await PaykitWalletService.startAccountAgain(accountLoss) { _ in throw WalletError.Closed }
        XCTAssertEqual(accountLoss.state, .lost(loss))

        try await PaykitWalletService.startAccountAgain(accountLoss) { XCTAssertEqual($0, self.loss) }
        XCTAssertEqual(accountLoss.offered, .none)
    }

    func testASignerThatStoppedAndSignsElsewhereByNowIsOfferedNoStart() async {
        let accountLoss = accountLoss()
        accountLoss.signerFound(isStopped: true, at: accountLoss.version)

        _ = try? await PaykitWalletService.startAccountAgain(accountLoss) { _ in throw WalletError.NotSigner }
        XCTAssertEqual(accountLoss.offered, .inRing(nil))
        XCTAssertEqual(accountLoss.state, .none, "The wallet lost nothing and pays as before")
        XCTAssertNil(accountLoss.begin())

        accountLoss.signerFound(isStopped: true, at: accountLoss.version)
        XCTAssertEqual(accountLoss.offered, .inRing(nil), "It is still stopped")
        accountLoss.signerIsElsewhere(at: accountLoss.version)
        XCTAssertEqual(accountLoss.offered, .inRing(nil), "Nothing says that Ring started it again")
        accountLoss.signerFound(isStopped: false, at: accountLoss.version)
        XCTAssertEqual(accountLoss.offered, .none, "It signs again")
    }

    /// That one starts the account again where it has to.
    func testAPhoneThatAnotherOneTookOverFromOffersNoStartUntilItIsTakenBack() {
        defer { PaykitWalletPause.shared.set(false) }
        let accountLoss = accountLoss()
        for isPaused in [true, false] {
            PaykitWalletPause.shared.set(isPaused)
            accountLoss.signerFound(isStopped: true, at: accountLoss.version)
            XCTAssertEqual(accountLoss.offered, isPaused ? .none : .lost(nil), "paused: \(isPaused)")
        }
    }

    /// The refusal of any call can tell that the other one took over, before the feed notes it.
    func testNothingIsOfferedFromTheMomentAnotherPhoneTookOver() async {
        defer { PaykitWalletPause.shared.set(false) }
        for state in [PaykitAccountLoss.State.lost(loss), .inRing(loss)] {
            let accountLoss = accountLoss(state)
            let told = expectation(description: "The screens look again: \(state)")
            told.assertForOverFulfill = false
            let telling = PaykitAccountLoss.changedPublisher.sink { told.fulfill() }
            defer { telling.cancel() }

            PaykitWalletPause.shared.set(true)
            XCTAssertEqual(accountLoss.offered, .none, "\(state)")
            XCTAssertFalse(accountLoss.asksUser, "\(state)")
            XCTAssertNil(accountLoss.begin(), "\(state)")
            await fulfillment(of: [told], timeout: 5)

            PaykitWalletPause.shared.set(false)
            XCTAssertEqual(accountLoss.offered, state)
        }
    }

    /// The wallet has the loss in its store, and reads that when it opens.
    func testALossIsNotShownWhileAnotherPhoneGoesOn() {
        defer { PaykitWalletPause.shared.set(false) }
        for before in [PaykitAccountLoss.State.none, .inRing(loss)] {
            PaykitWalletPause.shared.set(false)
            let accountLoss = accountLoss(before)
            for isPaused in [true, false] {
                PaykitWalletPause.shared.set(isPaused)
                accountLoss.found(.lost(loss), at: accountLoss.version)
                XCTAssertEqual(accountLoss.offered, isPaused ? .none : .lost(loss), "paused: \(isPaused), before: \(before)")
            }
        }
    }

    func testAStartThatFailsOnceAnotherPhoneTookOverIsOfferedNoMoreUntilThisOneIsTakenBack() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let failures: [WalletError] = [.RetryLater(failure: PaykitFakeFailure(code: "away")), .NotSigner]
        for (lost, failure) in [loss, nil].flatMap({ lost in failures.map { (lost, $0) } }) {
            let name = "\(String(describing: lost)), \(failure)"
            let accountLoss = accountLoss(lost.map { .lost($0) } ?? .none)
            accountLoss.signerFound(isStopped: true, at: accountLoss.version)

            _ = try? await PaykitWalletService.startAccountAgain(accountLoss) { _ in
                PaykitWalletPause.shared.set(true)
                accountLoss.found(.none, at: accountLoss.version)
                accountLoss.signerFound(isStopped: false, at: accountLoss.version)
                throw failure
            }
            XCTAssertEqual(accountLoss.offered, .none, name)
            let isBegun = try await PaykitWalletService.startAccountAgain(accountLoss) { _ in XCTFail(name) }
            XCTAssertFalse(isBegun, name)

            PaykitWalletPause.shared.set(false)
            accountLoss.found(lost.map { .lost($0) } ?? .none, at: accountLoss.version)
            accountLoss.signerFound(isStopped: true, at: accountLoss.version)
            let isMade = try await PaykitWalletService.startAccountAgain(accountLoss) { XCTAssertEqual($0, lost) }
            XCTAssertTrue(isMade, name)
        }
    }

    func testAStopFromBeforeAStartOrOfAnotherIdentityCountsNoMore() async throws {
        let accountLoss = accountLoss()
        let earlier = accountLoss.version
        accountLoss.signerFound(isStopped: true, at: earlier)
        try await PaykitWalletService.startAccountAgain(accountLoss) { _ in
            accountLoss.signerFound(isStopped: true, at: accountLoss.version)
        }
        accountLoss.signerFound(isStopped: true, at: earlier)
        XCTAssertEqual(accountLoss.offered, .none, "A call that began before the start ended")

        accountLoss.signerFound(isStopped: true, at: accountLoss.version)
        accountLoss.reset()
        XCTAssertEqual(accountLoss.offered, .none, "The identity left")
    }

    func testAStartThatASignOutOrWipeCutShortTellsNoError() async throws {
        for (isLeaving, isReset) in [(true, false), (false, true)] {
            let accountLoss = accountLoss(.lost(loss))
            let isMade = try await PaykitWalletService.startAccountAgain(accountLoss, start: { _ in
                if isReset {
                    accountLoss.reset()
                }
                throw WalletError.Closed
            }, isLeaving: { isLeaving })
            XCTAssertFalse(isMade)
        }

        do {
            // Closed for the background, the user has to tap again.
            try await PaykitWalletService.startAccountAgain(
                accountLoss(.lost(loss)), start: { _ in throw WalletError.Closed }, isLeaving: { false }
            )
            XCTFail("The user has to hear of it")
        } catch WalletError.Closed {}
    }

    func testAStartThatWentThroughAfterASignOutOrWipeTellsOfNoSuccess() async throws {
        for (isLeaving, isReset) in [(true, false), (false, true)] {
            let accountLoss = accountLoss(.lost(loss))
            let isMade = try await PaykitWalletService.startAccountAgain(accountLoss, start: { _ in
                if isReset {
                    accountLoss.reset()
                }
            }, isLeaving: { isLeaving })
            XCTAssertFalse(isMade, "leaving: \(isLeaving)")
            XCTAssertEqual(accountLoss.state, .none)
        }
    }

    func testAStartOfAnIdentityThatLeftTellsNoErrorThoughTheNextOneLostItsAccountToo() async throws {
        let next = AccountLoss(dispatchOrigin: loss.dispatchOrigin, generation: 7, reason: .dataLost)
        for error in [WalletError.Closed, nil] {
            let accountLoss = accountLoss(.lost(loss))
            let isMade = try await PaykitWalletService.startAccountAgain(accountLoss, start: { _ in
                accountLoss.reset()
                accountLoss.found(.lost(next), at: accountLoss.version)
                if let error {
                    throw error
                }
            }, isLeaving: { false })
            XCTAssertFalse(isMade)
            XCTAssertEqual(accountLoss.state, .lost(next))
        }
    }

    func testAnAnswerFromBeforeAStartOrOfAnotherIdentityCountsNoMore() async throws {
        let accountLoss = accountLoss(.lost(loss))
        let earlier = accountLoss.version
        try await PaykitWalletService.startAccountAgain(accountLoss) { _ in }
        accountLoss.found(.lost(loss), at: earlier)
        XCTAssertEqual(accountLoss.state, .none, "A read that began before the start")

        accountLoss.found(.lost(loss), at: accountLoss.version)
        _ = try? await PaykitWalletService.startAccountAgain(accountLoss) { _ in
            accountLoss.reset()
            throw WalletError.Closed
        }
        XCTAssertEqual(accountLoss.state, .none, "The identity left meanwhile")
    }
}
