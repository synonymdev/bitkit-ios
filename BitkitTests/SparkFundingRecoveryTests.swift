@testable import Bitkit
import BitkitCore
import os
import XCTest

/// A Spark funding whose outcome was unknown, resolved from the Send sheet's pending screen.
@MainActor
final class SparkFundingRecoveryTests: XCTestCase {
    private let walletId = OnchainSendAttemptService.walletId(index: 0)

    /// Published to nobody: the app that hosts the tests follows a resolution, and would keep the deposit for later runs.
    private func resolvedSend(isSparkFunding: Bool, txid: String) async throws -> OnchainSendLocalResolution {
        let service = OnchainSendAttemptService(
            store: MemoryAttemptStore(), keepSparkFunding: { _, _, _, _ in }, publishResolution: { _ in }
        )
        let id = try await service.admit(
            walletId: walletId, requestId: nil, orderId: nil, address: "bcrt1qspark-deposit", amountSats: 30000, isMaxAmount: false,
            followupContext: OnchainSendFollowupContext(feeSats: 200, feeRate: 2, tags: [], contact: nil, createdAt: 100),
            isSparkFunding: isSparkFunding
        )
        try await service.record(.accepted(txid: txid), attemptId: id)
        let resolution = try await service.resumeAcceptedOrdinarySend(walletId: walletId)
        return try XCTUnwrap(resolution)
    }

    func testARecoveredSparkFundingIsHandedToSparkAndLeavesTheFundingFlow() async throws {
        let txid = String(repeating: "5a", count: 32)
        let resolution = try await resolvedSend(isSparkFunding: true, txid: txid)
        var handedOff: [(String, UInt64)] = []

        let leaves = await SparkFundingRecovery.follow(resolution) { handedOff.append(($0, $1)) }

        XCTAssertTrue(resolution.isSparkFunding)
        XCTAssertTrue(leaves, "The old confirm screen would offer the sent transfer again")
        XCTAssertEqual(handedOff.map(\.0), [txid])
        XCTAssertEqual(handedOff.map(\.1), [30000])
    }

    /// The app died after the funding was accepted. The next launch completes it as any send, and may die again at once.
    func testAFundingIsKeptForSparkBeforeItIsComplete() async throws {
        for isSparkFunding in [true, false] {
            let store = MemoryAttemptStore()
            let txid = String(repeating: isSparkFunding ? "9e" : "af", count: 32)
            let first = OnchainSendAttemptService(store: store, keepSparkFunding: { _, _, _, _ in }, publishResolution: { _ in })
            let id = try await first.admit(
                walletId: walletId, requestId: nil, orderId: nil, address: "bcrt1qspark-deposit", amountSats: 30000, isMaxAmount: false,
                followupContext: OnchainSendFollowupContext(feeSats: 200, feeRate: 2, tags: [], contact: nil, createdAt: 100),
                isSparkFunding: isSparkFunding
            )
            try await first.record(.accepted(txid: txid), attemptId: id)

            let kept = OSAllocatedUnfairLock<[String]>(initialState: [])
            let relaunched = OnchainSendAttemptService(store: store, keepSparkFunding: { txid, sats, _, _ in
                let isComplete = store.snapshot().first?.localFollowupComplete == true
                kept.withLock { $0.append("\(txid) \(sats) \(isComplete)") }
            }, publishResolution: { _ in })
            let winner = try await relaunched.acceptedTransaction(observed: [txid], walletId: walletId)
            _ = try await relaunched.resumeAcceptedOrdinarySend(walletId: walletId, observedTxid: winner)

            XCTAssertEqual(kept.withLock { $0 }, isSparkFunding ? ["\(txid) 30000 false"] : [])
            XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
        }
    }

    /// It is added to the deposits of earlier launches, and a claim that is stored for it stays.
    func testAKeptFundingIsAddedToTheStoredDeposits() async throws {
        let deposits = try SparkSentDeposits(defaults: makeIsolatedDefaults())
        let txid = String(repeating: "b1", count: 32)
        deposits.record(txid: "earlier", amountSats: 7000)
        deposits.update(txid: txid) {
            $0.ceilingSats = 90
            $0.state = .looking
        }
        await SparkFundingRecovery.keep(
            txid: txid,
            amountSats: 30000,
            generation: SparkManager.shared.walletGeneration,
            deposits: deposits,
            markTransfer: { _ in }
        )
        XCTAssertEqual(deposits.load().mapValues(\.amountSats), ["earlier": 7000, txid: 30000])
        XCTAssertEqual(deposits.load()[txid]?.ceilingSats, 90)
        XCTAssertEqual(deposits.load()[txid]?.state, .looking)
    }

    func testNoFundingIsKeptWhileAWipeRuns() async throws {
        let deposits = try SparkSentDeposits(defaults: makeIsolatedDefaults())
        for (isAllowed, kept) in [(false, 0), (true, 1)] {
            await SparkFundingRecovery.keep(
                txid: "txid", amountSats: 30000, generation: SparkManager.shared.walletGeneration, deposits: deposits, allowsWork: { isAllowed },
                markTransfer: { _ in }
            )
            XCTAssertEqual(deposits.load().count, kept)
        }
    }

    func testNoFundingOfAWipedWalletIsKept() async throws {
        let deposits = try SparkSentDeposits(defaults: makeIsolatedDefaults())
        await SparkFundingRecovery.keep(
            txid: "txid", amountSats: 30000, generation: SparkManager.shared.walletGeneration - 1, deposits: deposits, markTransfer: { _ in }
        )
        XCTAssertTrue(deposits.load().isEmpty)
    }

    /// A wipe can begin while the activity is saved, so the funding names the wallet from before that.
    func testAFundingNamesTheWalletFromBeforeItsActivityWasSaved() async throws {
        let generation = OSAllocatedUnfairLock(initialState: 1)
        let named = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let txid = String(repeating: "3c", count: 32)
        let service = OnchainSendAttemptService(
            store: MemoryAttemptStore(), localFollowup: FollowupDuringAWipe { generation.withLock { $0 = 2 } },
            keepSparkFunding: { _, _, kept, _ in named.withLock { $0.append(kept) } },
            walletGeneration: { generation.withLock { $0 } }, publishResolution: { _ in }
        )
        let id = try await service.admit(
            walletId: walletId, requestId: nil, orderId: nil, address: "bcrt1qspark-deposit", amountSats: 30000, isMaxAmount: false,
            followupContext: OnchainSendFollowupContext(feeSats: 200, feeRate: 2, tags: [], contact: nil, createdAt: 100),
            isSparkFunding: true
        )
        try await service.record(.accepted(txid: txid), attemptId: id)
        _ = try await service.resumeAcceptedOrdinarySend(walletId: walletId)

        XCTAssertEqual(named.withLock { $0 }, [1])
        XCTAssertEqual(generation.withLock { $0 }, 2)
    }

    func testAMarkThatHangsDoesNotHoldUpTheSend() async throws {
        let deposits = try SparkSentDeposits(defaults: makeIsolatedDefaults())
        let gate = AsyncGate()
        let start = ContinuousClock.now
        await SparkFundingRecovery.keep(
            txid: "txid", amountSats: 30000, generation: SparkManager.shared.walletGeneration, limit: .milliseconds(100),
            deposits: deposits, markTransfer: { _ in await gate.wait() }
        )
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(deposits.load()["txid"]?.amountSats, 30000)
        gate.open()
    }

    func testAMarkThatHangsDoesNotKeepTheDepositFromSpark() async {
        let gate = AsyncGate()
        let start = ContinuousClock.now
        var told: [String] = []
        await SparkFundingRecovery.handOff(
            txid: "txid", amountSats: 30000, limit: .milliseconds(100), markTransfer: { _ in await gate.wait() },
            tellSpark: { txid, sats, _ in
                told.append("\(txid) \(sats)")
                return true
            }
        )
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(told, ["txid 30000"])
        gate.open()
    }

    func testARecoveredOrdinarySendIsNotHandedToSpark() async throws {
        let resolution = try await resolvedSend(isSparkFunding: false, txid: String(repeating: "6b", count: 32))
        var handedOff = 0

        let leaves = await SparkFundingRecovery.follow(resolution) { _, _ in handedOff += 1 }

        XCTAssertFalse(resolution.isSparkFunding)
        XCTAssertFalse(leaves)
        XCTAssertEqual(handedOff, 0)
    }

    func testSpendingConfirmFollowsItsFundingOnceItResolvesOnItsOwn() async throws {
        let spark = try await resolvedSend(isSparkFunding: true, txid: String(repeating: "7c", count: 32))
        let ordinary = try await resolvedSend(isSparkFunding: false, txid: String(repeating: "8d", count: 32))

        XCTAssertTrue(SpendingConfirm.followsRecovered(spark, isPaying: false))
        XCTAssertFalse(SpendingConfirm.followsRecovered(spark, isPaying: true), "The swipe's own funding goes on to Setting Up")
        XCTAssertFalse(SpendingConfirm.followsRecovered(ordinary, isPaying: false))
    }

    func testAnOpenSpendingConfirmOwnsTheRecoveredFunding() {
        XCTAssertFalse(SparkFundingRecovery.pendingScreenGoesHome(confirmScreenOpen: true), "Spending Confirm follows it at the chosen speed")
        XCTAssertTrue(SparkFundingRecovery.pendingScreenGoesHome(confirmScreenOpen: false))
    }

    /// Every deposit state shows one frame of the Funds In Transfer (spark) design, at the step that frame shows.
    func testSettingUpShowsTheDesignFrameForEveryState() {
        let expected: [(SparkClaimState, Bool, SettingUpStage, Int)] = [
            (.looking, false, .processing(normalSpeed: false), 0),
            (.looking, true, .received(normalSpeed: false), 1),
            (.later, false, .processing(normalSpeed: true), 0),
            (.later, true, .received(normalSpeed: true), 1),
            (.notSeen, false, .processing(normalSpeed: true), 0),
            (.claiming, false, .received(normalSpeed: false), 1),
            (.repriced(feeSats: 2134), true, .feeChanged(feeSats: 2134), 2),
            (.unavailable, true, .fastUnavailable, 2),
            (.adding, true, .adding(normalSpeed: false), 2),
            (.added, true, .done, 2),
        ]
        for (state, isSeen, stage, step) in expected {
            let shown = SettingUpStage(state: state, isSeen: isSeen)
            XCTAssertEqual(shown, stage, "\(state), seen \(isSeen)")
            XCTAssertEqual(shown.currentStep, step, "\(state), seen \(isSeen)")
            XCTAssertEqual(shown.steps.count, 3, "\(state) shows three steps")
        }
    }

    func testWaitingOverAChangedFeeShowsTheNormalSpeedOnTheLastStep() {
        XCTAssertEqual(SettingUpStage(state: .later, isSeen: true, hasWaited: true), .adding(normalSpeed: true))
    }

    func testApprovingAChangedFeeNeverStepsBackToPaymentSuccessful() {
        XCTAssertEqual(SettingUpStage(state: .claiming, approvedFee: true), .adding(normalSpeed: false))
    }

    func testSettingUpSaysAboutThirtyMinutesOnlyAtNormalSpeed() {
        let normal: [SettingUpStage] = [
            .processing(normalSpeed: true), .received(normalSpeed: true), .fastUnavailable, .adding(normalSpeed: true),
        ]
        let fast: [SettingUpStage] = [.processing(normalSpeed: false), .received(normalSpeed: false), .adding(normalSpeed: false)]
        normal.forEach { XCTAssertTrue($0.isNormalSpeed, "\($0)") }
        fast.forEach { XCTAssertFalse($0.isNormalSpeed, "\($0)") }
    }

    func testSettingUpLabelsTheLastStepByWhatItIsDoing() {
        XCTAssertEqual(SettingUpStage.feeChanged(feeSats: 1).steps.last, t("lightning__setting_up__step_fee_changed"))
        XCTAssertEqual(SettingUpStage.fastUnavailable.steps.last, t("lightning__setting_up__step_normal_speed"))
        XCTAssertEqual(SettingUpStage.adding(normalSpeed: true).steps.last, t("lightning__setting_up__step_normal_speed"))
        XCTAssertEqual(SettingUpStage.adding(normalSpeed: false).steps.last, t("lightning__setting_up_step_spark"))
    }
}

private struct FollowupDuringAWipe: OnchainSendLocalFollowupHandling {
    let wipeBegins: @Sendable () -> Void

    func stage(_: OnchainSendAttempt) async throws {}

    func unstage(txid _: String) async {}

    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        wipeBegins()
        return try await OnchainSendLocalFollowup().save(attempt)
    }
}
