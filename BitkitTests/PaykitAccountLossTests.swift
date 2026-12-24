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
