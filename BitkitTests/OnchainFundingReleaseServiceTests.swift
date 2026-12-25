@testable import Bitkit
import LDKNode
import XCTest

@MainActor
final class OnchainFundingReleaseServiceTests: XCTestCase {
    private let fundingAddress = "bcrt1qexitfunding"

    /// A savings send that pays a request and has no known outcome.
    private func unknownRequestPayment() async throws -> (OnchainFundingReleaseService, MemoryAttemptStore, OnchainSendAttempt) {
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = 1000
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: "bcrt1qrequest", amountSats: sender.amount,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: .init(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil),
                                    paymentIdentity: "payer")
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        XCTAssertEqual(attempt.status, .unknown)
        return (OnchainFundingReleaseService(attemptService: attempts), attemptsStore, attempt)
    }

    private func context(_ attempt: OnchainSendAttempt) -> OnchainSendPendingContext {
        .init(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
    }

    func testEndedRequestReleasesPaymentThatNeverReachedTheNetwork() async throws {
        let (service, attempts, attempt) = try await unknownRequestPayment()
        let wallet = ReleaseWalletMock()
        try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
        XCTAssertEqual(wallet.broadcasts, 1)
        XCTAssertTrue(attempts.snapshot().isEmpty)
    }

    func testACancelBrokenOffAtItsFeeLeavesThePaymentAsItWas() async throws {
        let (service, attempts, attempt) = try await unknownRequestPayment()
        let wallet = ReleaseWalletMock()
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet) { _ in throw CancellationError() }
            XCTFail("The user declined the fee")
        } catch is CancellationError {}
        XCTAssertEqual(attempts.snapshot(), [attempt], "It can still be sent again")
        XCTAssertEqual(wallet.prepared, 1)
        XCTAssertEqual(wallet.broadcasts, 0)
    }

    func testPaymentThatMayStillConfirmIsKept() async throws {
        let (service, attempts, attempt) = try await unknownRequestPayment()
        do {
            let wallet = ReleaseWalletMock()
            wallet.neverReached = false
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("Released a payment that must stay pending")
        } catch let error as OnchainSendAbandonError {
            XCTAssertEqual(error, .mayStillConfirm)
        }
        XCTAssertEqual(attempts.snapshot(), [attempt])
    }

    func testRejectedOrUnknownReleaseKeepsTheGuard() async throws {
        for result in ["rejected", "unknown"] {
            let (service, attempts, attempt) = try await unknownRequestPayment()
            let wallet = ReleaseWalletMock()
            wallet.result = result == "rejected" ? .rejected(txid: wallet.releaseTxid, reason: "conflict") : .unknown(txid: wallet.releaseTxid)
            do {
                try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
                XCTFail("Released a payment whose release was not accepted")
            } catch let error as OnchainSendAbandonError {
                XCTAssertEqual(error, result == "rejected" ? .mayStillConfirm : .releasePending)
            }
            let pending = try XCTUnwrap(attempts.snapshot().first)
            XCTAssertEqual(pending.releaseTxid, wallet.releaseTxid)
            XCTAssertTrue(pending.blocksNewSend, "A send with other coins must stay blocked while the release is unconfirmed")

            // Once a sync puts the release in the wallet, a later cancel finishes without a second release.
            wallet.knownTxids = [wallet.releaseTxid]
            try await service.abandonUnbroadcastOnchainPayment(context: context(pending), wallet: wallet, approveRelease: { _ in })
            XCTAssertEqual(wallet.prepared, 1)
            XCTAssertTrue(attempts.snapshot().isEmpty)
        }
    }

    func testACoinAlreadySpentElsewhereFinishesTheCancelWithoutAnotherRelease() async throws {
        let (service, attempts, attempt) = try await unknownRequestPayment()
        let wallet = ReleaseWalletMock()
        wallet.spentElsewhere = true
        try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
        XCTAssertEqual(wallet.prepared, 0)
        XCTAssertTrue(attempts.snapshot().isEmpty)
    }

    func testSpentElsewhereCancelCutShortBeforeItsAttemptWasDeletedCanFinish() async throws {
        let (service, attempts, attempt) = try await unknownRequestPayment()
        let wallet = ReleaseWalletMock()
        wallet.spentElsewhere = true
        // The app dies after the approval is saved: the attempt deletion never runs.
        wallet.onSpentCheck = { attempts.failSave = true }
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("The attempt deletion was expected to fail")
        } catch {}
        wallet.onSpentCheck = nil
        attempts.failSave = false
        let leftover = try XCTUnwrap(attempts.snapshot().first)
        XCTAssertEqual(leftover.releaseApproved, true)
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(leftover), wallet: wallet, approveRelease: { _ in })
        } catch {
            XCTFail("A later cancel must finish an approved release, got \(error)")
        }
        XCTAssertTrue(attempts.snapshot().isEmpty, "The send block stayed")
    }

    func testApprovedReleaseFinishesAfterARestart() async throws {
        let (_, attempts, attempt) = try await unknownRequestPayment()
        // The app stopped after the approval, before the attempt was deleted.
        let approved = try await OnchainSendAttemptService(store: attempts).approveRelease(attempt)
        let service = OnchainFundingReleaseService(attemptService: OnchainSendAttemptService(store: attempts))
        let hasEnded = await service.fundingHasEnded(approved)
        XCTAssertTrue(hasEnded)
        try await service.abandonUnbroadcastOnchainPayment(context: context(approved), wallet: ReleaseWalletMock(), approveRelease: { _ in })
        XCTAssertTrue(attempts.snapshot().isEmpty)
    }

    // MARK: - Spark exit funding

    private func exitRecord(_ phase: SparkExitRecord.Phase, fundingTxid: String? = nil) -> SparkExitRecord {
        SparkExitRecord(
            network: "regtest", createdAt: Date(), phase: phase, feeRateSatPerVbyte: 2, destination: "bcrt1qdestination",
            leafIds: ["leaf-1"],
            funding: [.init(index: 0, address: fundingAddress, pubkey: "02", txid: fundingTxid, vout: fundingTxid == nil ? nil : 0,
                            valueSats: fundingTxid == nil ? nil : 5000)],
            expectedSats: 1000
        )
    }

    /// A savings send to `address` with no known outcome, and the release service over `exit`.
    private func unresolvedSavingsSend(
        to address: String, exit: SparkExitFundingRelease.Exit?
    ) async throws -> (OnchainFundingReleaseService, MemoryAttemptStore, OnchainSendAttempt) {
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: address, amountSats: sender.amount, satsPerVbyte: 2,
                                    utxosToSpend: nil, isMaxAmount: false)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        let service = OnchainFundingReleaseService(attemptService: attempts, sparkExit: { _ in exit })
        return (service, attemptsStore, attempt)
    }

    func testExitFundingTheExitNoLongerNeedsIsReleased() async throws {
        let other = String(repeating: "f1", count: 32)
        let cancelled = SparkExitEarlierAddress(address: fundingAddress, path: "m/0", kind: .cancelledFunding, date: Date())
        var stalePayment = exitRecord(.running, fundingTxid: other)
        stalePayment.fundingPaymentTxid = PreparedAttemptNodeMock().txid
        let exits: [SparkExitFundingRelease.Exit] = [
            .init(record: exitRecord(.running, fundingTxid: other), earlier: []),
            .init(record: exitRecord(.done, fundingTxid: other), earlier: []),
            .init(record: exitRecord(.failed(reason: "cancelled")), earlier: []),
            .init(record: nil, earlier: [cancelled]),
            // Funded by another wallet while this send's txid stayed behind as the exit's own payment.
            .init(record: stalePayment, earlier: []),
        ]
        for exit in exits {
            let (service, attempts, attempt) = try await unresolvedSavingsSend(to: fundingAddress, exit: exit)
            let hasEnded = await service.fundingHasEnded(attempt)
            XCTAssertTrue(hasEnded)
            let wallet = ReleaseWalletMock()
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTAssertEqual(wallet.broadcasts, 1)
            XCTAssertTrue(attempts.snapshot().isEmpty, "The released send must stop blocking new sends")
        }
    }

    func testExitFundingTheExitStillNeedsOrAdoptedIsKept() async throws {
        let sent = PreparedAttemptNodeMock().txid
        var awaited = exitRecord(.awaitingFunding(requiredSats: 5000))
        awaited.fundingPaymentTxid = sent
        var topUp = exitRecord(.needsFunding(requiredSats: 9000), fundingTxid: String(repeating: "f1", count: 32))
        topUp.generation = 1
        var endedPending = exitRecord(.failed(reason: "cancelled"))
        endedPending.fundingPaymentTxid = sent
        var sweptBack = exitRecord(.failed(reason: "cancelled"))
        sweptBack.leftover = [.init(txid: sent, vout: 0, valueSats: 5000)]
        let exits: [SparkExitFundingRelease.Exit?] = [
            // Adopted: the payment landed.
            .init(record: exitRecord(.running, fundingTxid: sent), earlier: []),
            // Still waited for as the exit's own payment.
            .init(record: awaited, earlier: []),
            // Still asked for, before any funding and for a top-up.
            .init(record: exitRecord(.awaitingFunding(requiredSats: 5000)), earlier: []),
            .init(record: topUp, earlier: []),
            // Ended while it was still waited for, and swept back as leftover.
            .init(record: endedPending, earlier: []),
            .init(record: sweptBack, earlier: []),
            // Unreadable.
            nil,
        ]
        for exit in exits {
            let (service, attempts, attempt) = try await unresolvedSavingsSend(to: fundingAddress, exit: exit)
            let hasEnded = await service.fundingHasEnded(attempt)
            XCTAssertFalse(hasEnded)
            do {
                try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: ReleaseWalletMock(), approveRelease: { _ in })
                XCTFail("Released a send the exit still needs")
            } catch let error as OnchainSendAbandonError {
                XCTAssertEqual(error, .requestOpen)
            }
            XCTAssertEqual(attempts.snapshot(), [attempt])
        }
    }

    func testAdoptedExitFundingIsKeptAfterItsReleaseWasApproved() async throws {
        let sent = PreparedAttemptNodeMock().txid
        let exit = SparkExitFundingRelease.Exit(record: exitRecord(.running, fundingTxid: sent), earlier: [])
        let (service, attempts, attempt) = try await unresolvedSavingsSend(to: fundingAddress, exit: exit)
        let attemptService = OnchainSendAttemptService(store: attempts)
        let approved = try await attemptService.approveRelease(attempt)
        let hasEnded = await service.fundingHasEnded(approved)
        XCTAssertFalse(hasEnded)

        var sweptBack = exitRecord(.failed(reason: "cancelled"))
        sweptBack.leftover = [.init(txid: sent, vout: 0, valueSats: 5000)]
        let (leftoverService, leftoverAttempts, leftoverAttempt) = try await unresolvedSavingsSend(
            to: fundingAddress, exit: .init(record: sweptBack, earlier: [])
        )
        let approvedLeftover = try await OnchainSendAttemptService(store: leftoverAttempts).approveRelease(leftoverAttempt)
        let leftoverHasEnded = await leftoverService.fundingHasEnded(approvedLeftover)
        XCTAssertFalse(leftoverHasEnded, "It landed as leftover")
    }

    func testApprovedReleaseOfExitFundingStaysOwnedAfterTheExitIsGone() async throws {
        let (service, attempts, attempt) = try await unresolvedSavingsSend(
            to: fundingAddress, exit: .init(record: nil, earlier: [])
        )
        let approved = try await OnchainSendAttemptService(store: attempts).approveRelease(attempt)
        let isExitFunding = await service.isSparkExitFunding(approved)
        XCTAssertTrue(isExitFunding, "Send Pending must finish the release, never retry it")
        let hasEnded = await service.fundingHasEnded(approved)
        XCTAssertTrue(hasEnded)
    }

    func testSendPendingKnowsTheFundingOfARunningExit() async throws {
        let running = SparkExitFundingRelease.Exit(record: exitRecord(.awaitingFunding(requiredSats: 5000)), earlier: [])
        for (address, exit, owned) in [
            (fundingAddress, running, true), (fundingAddress, nil, true), ("bcrt1qordinary", running, false),
        ] as [(String, SparkExitFundingRelease.Exit?, Bool)] {
            let (service, _, attempt) = try await unresolvedSavingsSend(to: address, exit: exit)
            let isExitFunding = await service.isSparkExitFunding(attempt)
            XCTAssertEqual(isExitFunding, owned)
            XCTAssertTrue(SendPendingScreen.offersRetry(attempt, isSparkExitFunding: isExitFunding, releaseOffered: false))
        }
    }

    func testOrdinarySendIsNeverReleasedWithoutAnExit() async throws {
        let exit = SparkExitFundingRelease.Exit(record: exitRecord(.done, fundingTxid: String(repeating: "f1", count: 32)), earlier: [])
        let (service, attempts, attempt) = try await unresolvedSavingsSend(to: "bcrt1qordinary", exit: exit)
        let hasEnded = await service.fundingHasEnded(attempt)
        XCTAssertFalse(hasEnded)
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: ReleaseWalletMock(), approveRelease: { _ in })
            XCTFail("Released an ordinary payment")
        } catch let error as OnchainSendAbandonError {
            XCTAssertEqual(error, .requestOpen)
        }
        XCTAssertEqual(attempts.snapshot(), [attempt])
    }
}

final class ReleaseWalletMock: OnchainReleasing, @unchecked Sendable {
    let releaseTxid = String(repeating: "77", count: 32)
    var neverReached = true
    var spentElsewhere = false
    var onSpentCheck: (() -> Void)?
    var knownTxids: Set<String> = []
    lazy var result: OnchainSendResult = .accepted(txid: releaseTxid)
    var prepared = 0
    var broadcasts = 0

    func onchainCandidatesNeverReachedNetwork(_: OnchainSendAttempt) async throws -> Bool {
        neverReached
    }

    func walletKnowsTransaction(_ txid: String) async -> Bool {
        knownTxids.contains(txid)
    }

    func originalCoinSpentElsewhere(_: OnchainSendAttempt) async throws -> Bool {
        onSpentCheck?()
        return spentElsewhere
    }

    func prepareRelease(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSendDispatch {
        prepared += 1
        let fee = max(attempt.recoveryContext?.candidateFeeSats?.values.max() ?? 0, attempt.followupContext?.feeSats ?? 0) + 1
        return PreparedOnchainSendDispatch(
            txid: releaseTxid, inputs: attempt.recoveryContext?.inputs ?? [], recipientAmountSats: 500, miningFeeSats: fee,
            broadcast: { [self] _ in
                broadcasts += 1
                return result
            }
        )
    }
}
