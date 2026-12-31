@testable import Bitkit
import BitkitCore
import XCTest

/// The send journal on its wallet: what `settle` records and never does, the rule for a coin that another confirmed
/// transaction spent, the release of every prepared transaction that is not sent, and the outcomes of bitkit-core's
/// broadcast as the journal stores them.
final class OnchainSendSettleTests: XCTestCase {
    private let original = String(repeating: "a1", count: 32)
    private let second = String(repeating: "b2", count: 32)
    private let third = String(repeating: "c3", count: 32)
    private let parent = String(repeating: "ef", count: 32)
    private let address = "bcrt1qrecipient"
    private let walletId = OnchainSendAttemptService.walletId(index: 0)
    private let payer = "pubky\(String(repeating: "z", count: 52))"

    enum Kind: CaseIterable {
        case ordinary, max, request, requestWithoutPayer, sparkDeposit, blocktank
    }

    private func attempt(
        _ kind: Kind = .ordinary, _ status: OnchainSendAttempt.Status = .unknown, candidates: [String]? = nil, amount: UInt64 = 1234
    ) -> OnchainSendAttempt {
        let candidates = candidates ?? [original]
        let isRequest = kind == .request || kind == .requestWithoutPayer
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: walletId,
            requestId: isRequest ? PaykitPaymentRequest.ID(paymentRequestId: "request", counterparty: "merchant") : nil,
            orderId: kind == .blocktank ? "order" : nil, address: address, amountSats: amount, isMaxAmount: kind == .max, status: status,
            txid: candidates.last
        )
        attempt.followupContext = OnchainSendFollowupContext(feeSats: 500, feeRate: 2, tags: [], contact: nil, createdAt: 1)
        attempt.sparkFunding = kind == .sparkDeposit ? true : nil
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: parent, vout: 0)], satsPerVbyte: 2, paymentIdentity: kind == .request ? payer : nil,
            candidateTxids: candidates, candidateFeeRates: [candidates[0]: 2], candidateFeeSats: [candidates[0]: 500]
        )
        return attempt
    }

    /// The journal as a new start of the app finds it.
    private func journal(
        _ attempts: [OnchainSendAttempt], followup: any OnchainSendLocalFollowupHandling = RecordingFollowup()
    ) throws -> (OnchainSendAttemptService, MemoryAttemptStore) {
        let store = MemoryAttemptStore()
        try store.save(attempts)
        return (OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in nil }), store)
    }

    private func spender(pays sats: UInt64?, fee: UInt64? = 410) -> OnchainSpender {
        OnchainSpender(
            txid: third, feeSats: fee,
            outputs: [.init(address: "bcrt1qchange", sats: 100)] + (sats.map { [.init(address: address, sats: $0)] } ?? [])
        )
    }

    // MARK: - What settle records

    func testSettleAcceptsTheTransactionTheWalletNames() async throws {
        for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
            let (service, store) = try journal([attempt(.ordinary, status, candidates: [original, second])])
            let wallet = PreparedAttemptNodeMock()
            wallet.status = .accepted(txid: second.uppercased(), feeSats: 777)
            let settled = try await service.settle(using: wallet)
            XCTAssertEqual(settled, second)
            let saved = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(saved.status, .accepted)
            XCTAssertEqual(saved.txid, second)
            XCTAssertEqual(saved.recoveryContext?.candidateTxids, [original, second])
            XCTAssertEqual(saved.recoveryContext?.candidateFeeSats, [original: 500, second: 777])
            XCTAssertEqual(saved.amountSats, 1234)
        }
    }

    func testSettleWritesNothingBeforeTheWalletLookedEverywhereOnce() async throws {
        let before = attempt(.ordinary, .pending)
        let store = MemoryAttemptStore()
        try store.save([before])
        let isComplete = CompleteFlag()
        let service = OnchainSendAttemptService(
            store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil }, isWalletComplete: { isComplete.value }
        )
        let wallet = PreparedAttemptNodeMock()
        for status in [OnchainBroadcastStatus.unknown, .dropped, .unlisted, .accepted(txid: original, feeSats: 1)] {
            wallet.status = status
            let settled = try await service.settle(using: wallet)
            XCTAssertNil(settled)
            XCTAssertEqual(store.snapshot(), [before])
        }
        isComplete.value = true
        let settled = try await service.settle(using: wallet)
        XCTAssertEqual(settled, original)
    }

    func testAnAcceptedPaymentIsFoundAmongManyListedTransactions() async throws {
        let (service, _) = try journal([attempt(.ordinary, .accepted)])
        let found = try await service.acceptedTransaction(observed: [second, original.uppercased()], walletId: walletId)
        XCTAssertEqual(found, original)
        let other = try await service.acceptedTransaction(observed: [second, third], walletId: walletId)
        XCTAssertNil(other)
        let none = try await service.acceptedTransaction(observed: [], walletId: walletId)
        XCTAssertNil(none)
    }

    func testSettleAddsATransactionTheJournalDidNotKnow() async throws {
        let (service, store) = try journal([attempt()])
        let wallet = PreparedAttemptNodeMock()
        wallet.status = .accepted(txid: third, feeSats: 900)
        let settled = try await service.settle(using: wallet)
        XCTAssertEqual(settled, third)
        let saved = try XCTUnwrap(store.snapshot().first)
        XCTAssertEqual(saved.txid, third)
        XCTAssertEqual(saved.recoveryContext?.candidateTxids, [original, third])
        XCTAssertEqual(saved.recoveryContext?.candidateFeeSats?[third], 900)
    }

    func testAPendingAttemptBecomesUnknownOnceTheWalletHasARecord() async throws {
        for status in [OnchainBroadcastStatus.unknown, .dropped] {
            let (service, store) = try journal([attempt(.ordinary, .pending)])
            let wallet = PreparedAttemptNodeMock()
            wallet.status = status
            let settled = try await service.settle(using: wallet)
            XCTAssertNil(settled)
            XCTAssertEqual(store.snapshot().first?.status, .unknown)
            XCTAssertEqual(store.snapshot().first?.txid, original)
        }
    }

    func testSettleWritesNothingElseAndNeverRemovesAnAttempt() async throws {
        let statuses: [OnchainBroadcastStatus] = [.unknown, .dropped, .unlisted]
        for stored in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
            for status in statuses where !(stored == .pending && status != .unlisted) {
                let before = attempt(.ordinary, stored)
                let (service, store) = try journal([before])
                let wallet = PreparedAttemptNodeMock()
                wallet.status = status
                let settled = try await service.settle(using: wallet)
                XCTAssertNil(settled)
                XCTAssertEqual(store.snapshot(), [before], "\(stored) \(status)")
                XCTAssertEqual(store.saves, 1, "only the seed was written")
            }
        }
    }

    func testAStatusThatCannotBeReadChangesNothing() async throws {
        let before = attempt(.ordinary, .pending)
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.statusError = OnchainWalletError.Internal(reason: "store")
        do {
            _ = try await service.settle(using: wallet)
            XCTFail("settled without a read")
        } catch {}
        XCTAssertEqual(store.snapshot(), [before])
    }

    func testSettleOfAnotherWalletChangesNothing() async throws {
        let before = attempt()
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.currentWalletIndex = 1
        wallet.status = .accepted(txid: original, feeSats: 1)
        let settled = try await service.settle(using: wallet)
        XCTAssertNil(settled)
        XCTAssertEqual(store.snapshot(), [before])
    }

    // MARK: - Settle beside the attempt's own work

    func testSettleDuringALiveSendWritesNothingAndTheSendReadsTheWalletAfterIt() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = original
        var settledInFlight: String?? = nil
        var duringFlight: [OnchainSendAttempt] = []
        wallet.onBroadcast = {
            // An event of the wallet arrives while the broadcast is under way
            wallet.status = .accepted(txid: self.third, feeSats: 900)
            settledInFlight = try await service.settle(using: wallet)
            duringFlight = store.snapshot()
        }
        let outcome = try await service.send(
            using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false
        )
        XCTAssertEqual(settledInFlight, .some(nil))
        XCTAssertEqual(duringFlight.first?.status, .pending, "Nothing is written while the send is at the network")
        XCTAssertEqual(duringFlight.first?.recoveryContext?.candidateTxids, [original])
        // The send's own outcome is unknown, so it reads the wallet once: the event is not lost
        XCTAssertEqual(outcome, .accepted(txid: third))
        let saved = try XCTUnwrap(store.snapshot().first)
        XCTAssertEqual(saved.status, .accepted)
        XCTAssertEqual(saved.recoveryContext?.candidateTxids, [original, third])
    }

    func testSettleDuringALiveRetryWritesNothingAndTheRetryReadsTheWalletAfterIt() async throws {
        let (service, store) = try journal([attempt()])
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = second
        wallet.inputs = [OnchainOutpoint(txid: parent, vout: 0)]
        var settledInFlight: String?? = nil
        var duringFlight: [OnchainSendAttempt] = []
        wallet.onBroadcast = {
            wallet.status = .accepted(txid: self.third, feeSats: 900)
            settledInFlight = try await service.settle(using: wallet)
            duringFlight = store.snapshot()
        }
        let outcome = try await service.retrySamePayment(
            using: wallet, context: .init(attemptId: XCTUnwrap(store.snapshot().first).id, walletId: walletId, txid: original),
            satsPerVbyte: 3, authorize: { _, _ in }
        )
        XCTAssertEqual(settledInFlight, .some(nil))
        XCTAssertEqual(duringFlight.first?.status, .unknown)
        XCTAssertEqual(duringFlight.first?.recoveryContext?.candidateTxids, [original, second])
        XCTAssertEqual(outcome, .accepted(txid: third))
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, [original, second, third])
    }

    func testAnOutcomeTheBroadcastGaveIsNotReadAgain() async throws {
        // Accepted and rejected are the wallet's own answer for this transaction
        for result in [OnchainSendOutcome.accepted(txid: original), .rejected(txid: original, reason: "refused")] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
            let wallet = PreparedAttemptNodeMock()
            wallet.txid = original
            wallet.result = result
            wallet.statusError = OnchainWalletError.Internal(reason: "must not be read")
            let outcome = try await service.send(
                using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false
            )
            XCTAssertEqual(outcome, result)
        }
    }

    func testAWalletThatCannotBeReadAfterAnUnknownOutcomeLeavesItUnknown() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = original
        wallet.statusError = OnchainWalletError.Timeout
        let outcome = try await service.send(
            using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false
        )
        XCTAssertEqual(outcome, .unknown(txid: original))
        XCTAssertEqual(store.snapshot().first?.status, .unknown)
    }

    func testARetryAsksTheWalletOnceMoreBeforeItsBroadcast() async throws {
        let before = attempt()
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = second
        wallet.inputs = [OnchainOutpoint(txid: parent, vout: 0)]
        // The original confirms after the user said yes
        let outcome = try await service.retrySamePayment(
            using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: original), satsPerVbyte: 3,
            authorize: { _, _ in wallet.status = .accepted(txid: self.original, feeSats: 500) }
        )
        XCTAssertEqual(outcome, .accepted(txid: original))
        XCTAssertEqual(wallet.broadcasts, 0, "Nothing more is sent for a payment that is made")
        XCTAssertEqual(wallet.releases, [second])
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, [original])
    }

    func testARetryIsNotHeldBackByAWalletThatCannotBeRead() async throws {
        let before = attempt()
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = second
        wallet.inputs = [OnchainOutpoint(txid: parent, vout: 0)]
        wallet.statusError = OnchainWalletError.Timeout
        let outcome = try await service.retrySamePayment(
            using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: original), satsPerVbyte: 3, authorize: { _, _ in }
        )
        XCTAssertEqual(outcome, .unknown(txid: second))
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, [original, second])
    }

    func testSettleDuringALiveCancelWritesNothing() async throws {
        var approved = attempt(.request)
        approved.releaseApproved = true
        approved.releaseTxid = third
        let (service, store) = try journal([approved])
        let wallet = PreparedAttemptNodeMock()
        wallet.status = .accepted(txid: original, feeSats: 500)
        var settledInFlight: String?? = nil
        let release = Bitkit.PreparedOnchainSend(
            txid: third, inputs: [OnchainOutpoint(txid: parent, vout: 0)], recipientAmountSats: 700, miningFeeSats: 900,
            broadcast: {
                settledInFlight = try await service.settle(using: wallet)
                return .accepted(txid: self.third)
            }
        )
        let outcome = try await service.broadcastRelease(approved, release)
        XCTAssertEqual(outcome, .accepted(txid: third))
        XCTAssertEqual(settledInFlight, .some(nil))
        XCTAssertEqual(store.snapshot(), [approved], "The replaced original must not be taken for the payment")
    }

    // MARK: - A coin that another confirmed transaction spent

    func testAConfirmedSpenderThatPaysTheAddressIsThePaymentWithItsRealValue() async throws {
        for kind in Kind.allCases {
            for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
                for paid in [UInt64(1000), 1234, 5000] {
                    let (service, store) = try journal([attempt(kind, status)])
                    let wallet = PreparedAttemptNodeMock()
                    wallet.status = status == .pending ? .unlisted : .dropped
                    wallet.spender = spender(pays: paid)
                    let settled = try await service.settle(using: wallet)
                    XCTAssertEqual(settled, third, "\(kind) \(status) \(paid)")
                    let saved = try XCTUnwrap(store.snapshot().first)
                    XCTAssertEqual(saved.status, .accepted)
                    XCTAssertEqual(saved.txid, third)
                    XCTAssertEqual(saved.settledAmountSats, paid, "the real value is stored for every kind")
                    XCTAssertEqual(saved.amountSats, 1234, "the amount the send was made for stays")
                    XCTAssertEqual(saved.paidAmountSats, paid == 1234 ? nil : paid)
                    XCTAssertEqual(saved.recoveryContext?.candidateFeeSats?[third], 410)
                    let isRequest = kind == .request || kind == .requestWithoutPayer
                    XCTAssertEqual(saved.provesRequest, isRequest && paid >= 1234, "\(kind) \(paid)")
                }
            }
        }
    }

    func testARequestPaidShortGetsNoProofAndFinishesAsAnOrdinarySend() async throws {
        let followup = RecordingFollowup()
        let (service, store) = try journal([attempt(.request)], followup: followup)
        let wallet = PreparedAttemptNodeMock()
        wallet.spender = spender(pays: 1000)
        _ = try await service.settle(using: wallet)
        let saved = try XCTUnwrap(store.snapshot().first)
        XCTAssertTrue(saved.paidShort)
        let proofTxid = try await service.acceptedTransactionId(for: XCTUnwrap(saved.requestId), paymentIdentity: payer)
        XCTAssertNil(proofTxid, "No proof of payment may be written for less than the request asked")
        let owed = try await service.acceptedRequestAttempt()
        XCTAssertNil(owed)
        // Its follow-up is the ordinary one, so the attempt does not stay open for a proof that never comes
        _ = try? await service.resumeAcceptedOrdinarySend(walletId: walletId)
        XCTAssertEqual(followup.saved.first?.settledAmountSats, 1000, "The activity is created with what was paid")
    }

    func testAPaymentFoundWithAnotherValueKeepsTheAmountItsProofWasStartedWith() async throws {
        for paid in [UInt64(1000), 1300] {
            let (service, store) = try journal([attempt(.request)])
            let wallet = PreparedAttemptNodeMock()
            wallet.spender = spender(pays: paid)
            _ = try await service.settle(using: wallet)
            let saved = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(saved.amountSats, 1234, "The proof was started for what the request asked, and compares with it")
            XCTAssertEqual(saved.paidAmountSats, paid)
            XCTAssertEqual(saved.settledAmountSats, paid)
            XCTAssertEqual(saved.paidShort, paid < 1234)
        }
        // Only a request can be paid short
        var ordinary = attempt(.ordinary, .accepted)
        ordinary.paidAmountSats = 1000
        XCTAssertFalse(ordinary.paidShort)
        XCTAssertEqual(attempt(.request).settledAmountSats, 1234)
    }

    func testABackupHoldsTheAttemptAsItWasBeforeAWinnerTheJournalDidNotBuild() async throws {
        // Found by the wallet: a confirmed spender paying less, and a transaction the wallet names
        for paid in [UInt64?.some(1000), nil] {
            var before = attempt(.request, .rejected, candidates: [original, second])
            before.recoveryContext?.candidateFeeRates = [original: 2, second: 5]
            before.rejectionReason = "refused"
            let (service, store) = try journal([before])
            let wallet = PreparedAttemptNodeMock()
            if let paid {
                wallet.spender = spender(pays: paid)
            } else {
                wallet.status = .accepted(txid: third, feeSats: 410)
            }
            _ = try await service.settle(using: wallet)
            let settled = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(settled.txid, third)
            let record = settled.forBackup
            XCTAssertEqual(record.foundWinner, third)
            XCTAssertEqual(record.attempt.status, .unknown)
            XCTAssertEqual(record.attempt.txid, second)
            XCTAssertEqual(record.attempt.recoveryContext?.candidateTxids, [original, second])
            XCTAssertEqual(record.attempt.recoveryContext?.candidateFeeSats, [original: 500])
            XCTAssertNil(record.attempt.paidAmountSats)
            XCTAssertFalse(record.attempt.paidShort)
            XCTAssertEqual(record.attempt.amountSats, 1234)
            XCTAssertEqual(record.attempt.followupContext?.feeSats, 500)
            XCTAssertNil(record.attempt.rejectionReason, "Unknown, not rejected")

            // Without a stored fee of the first transaction the record carries 0, never the found winner's fee
            var unknownFee = settled
            unknownFee.followupContext?.feeSats = 410
            unknownFee.recoveryContext?.candidateFeeSats = [third: 410]
            XCTAssertEqual(unknownFee.forBackup.attempt.followupContext?.feeSats, 0)
            XCTAssertEqual(unknownFee.forBackup.attempt.recoveryContext?.candidateFeeSats, [:])
            // The journal itself keeps the winner
            XCTAssertEqual(store.snapshot().first, settled)
        }
    }

    func testABackupHoldsAnAttemptWithItsOwnWinnerAsItIs() {
        var retried = attempt(.ordinary, .accepted, candidates: [original, second])
        retried.recoveryContext?.candidateFeeRates = [original: 2, second: 5]
        XCTAssertEqual(retried.forBackup.attempt, retried)
        XCTAssertNil(retried.forBackup.foundWinner)
        let first = attempt(.ordinary, .accepted, candidates: [original.uppercased()])
        XCTAssertEqual(first.forBackup.attempt, first)
        for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
            // Not accepted: nothing was found
            var open = attempt(.ordinary, status, candidates: [original, second])
            open.recoveryContext?.candidateFeeRates = [original: 2]
            XCTAssertEqual(open.forBackup.attempt, open)
        }
    }

    func testTheMetadataOfALaterTransactionDoesNotCarryTheFirstOnesRate() {
        let context = OnchainSendFollowupContext(feeSats: 500, feeRate: 2, tags: [], contact: nil, createdAt: 1)
        var retried = attempt(.ordinary, .unknown, candidates: [original, second])
        XCTAssertEqual(OnchainSendLocalFollowup.metadata(retried, txid: original, context: context).feeRate, 2)
        XCTAssertEqual(OnchainSendLocalFollowup.metadata(retried, txid: second, context: context).feeRate, 0)
        retried.recoveryContext?.candidateFeeRates?[second] = 5
        XCTAssertEqual(OnchainSendLocalFollowup.metadata(retried, txid: second, context: context).feeRate, 5)
    }

    func testARequestPaidInFullKeepsItsProofPath() async throws {
        let (service, store) = try journal([attempt(.request)])
        let wallet = PreparedAttemptNodeMock()
        wallet.spender = spender(pays: 1300)
        _ = try await service.settle(using: wallet)
        let saved = try XCTUnwrap(store.snapshot().first)
        XCTAssertFalse(saved.paidShort)
        let proofTxid = try await service.acceptedTransactionId(for: XCTUnwrap(saved.requestId), paymentIdentity: payer)
        XCTAssertEqual(proofTxid, third)
    }

    func testAConfirmedSpenderThatDoesNotPayTheAddressClosesNothingByItself() async throws {
        for kind in Kind.allCases {
            for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
                let before = attempt(kind, status)
                let (service, store) = try journal([before])
                let wallet = PreparedAttemptNodeMock()
                wallet.spender = spender(pays: nil)
                let settled = try await service.settle(using: wallet)
                XCTAssertNil(settled)
                XCTAssertEqual(store.snapshot(), [before], "settle never removes an attempt")
                // The close is the user's: it is offered for every kind, and removes the attempt
                let spent = try await OnchainSendAttemptService.isSpentWithoutPayment(before, wallet: wallet)
                XCTAssertTrue(spent, "\(kind) \(status)")
                try await service.closeUnpayable(before)
                XCTAssertTrue(store.snapshot().isEmpty)
            }
        }
    }

    func testAClosedAttemptLeavesNoMetadataOfItsTransactions() async throws {
        let followup = RecordingFollowup()
        let closed = attempt(.ordinary, .unknown, candidates: [original, second])
        let (service, store) = try journal([closed], followup: followup)
        try await service.closeUnpayable(closed)
        XCTAssertTrue(store.snapshot().isEmpty)
        XCTAssertEqual(followup.unstaged, [original, second])
    }

    func testAnAttemptThatIsNotClosedKeepsItsMetadata() async throws {
        let followup = RecordingFollowup()
        let accepted = attempt(.ordinary, .accepted)
        let (service, _) = try journal([accepted], followup: followup)
        do {
            try await service.closeUnpayable(accepted)
            XCTFail("removed an accepted payment")
        } catch {}
        XCTAssertTrue(followup.unstaged.isEmpty)
    }

    func testWithoutANamedSpenderNothingIsAcceptedOrClosed() async throws {
        let before = attempt()
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.spender = nil
        let settled = try await service.settle(using: wallet)
        XCTAssertNil(settled)
        let spent = try await OnchainSendAttemptService.isSpentWithoutPayment(before, wallet: wallet)
        XCTAssertFalse(spent, "No spender is known")
        XCTAssertEqual(store.snapshot(), [before])
    }

    func testACoinThatIsGoneEndsAPaymentOnlyWhenNoSpenderPaidIt() async throws {
        let wallet = PreparedAttemptNodeMock()
        wallet.isCoinGone = true
        for kind in Kind.allCases {
            let spent = try await OnchainSendAttemptService.isSpentWithoutPayment(attempt(kind, .unknown), wallet: wallet)
            XCTAssertTrue(spent, "\(kind)")
        }
        wallet.spender = spender(pays: 1234)
        let paid = try await OnchainSendAttemptService.isSpentWithoutPayment(attempt(), wallet: wallet)
        XCTAssertFalse(paid, "that one is the payment")
        wallet.spender = nil
        let accepted = try await OnchainSendAttemptService.isSpentWithoutPayment(attempt(.ordinary, .accepted), wallet: wallet)
        XCTAssertFalse(accepted)
    }

    func testAnAcceptedAttemptIsNeverClosedAsUnpayable() async throws {
        let accepted = attempt(.ordinary, .accepted)
        let (service, store) = try journal([accepted])
        let wallet = PreparedAttemptNodeMock()
        wallet.spender = spender(pays: nil)
        let spent = try await OnchainSendAttemptService.isSpentWithoutPayment(accepted, wallet: wallet)
        XCTAssertFalse(spent)
        do {
            try await service.closeUnpayable(accepted)
            XCTFail("removed an accepted payment")
        } catch {}
        XCTAssertEqual(store.snapshot(), [accepted])
    }

    func testTheReleaseIsNeverTakenForThePayment() async throws {
        var releasing = attempt(.request)
        releasing.releaseApproved = true
        releasing.releaseTxid = third
        let (service, store) = try journal([releasing])
        let wallet = ExcludingWallet(spender: spender(pays: 1234))
        let settled = try await service.settle(using: wallet)
        XCTAssertNil(settled)
        XCTAssertEqual(wallet.excluded, [original, third])
        XCTAssertEqual(store.snapshot(), [releasing])
    }

    // MARK: - A cancel that waits for a block

    /// The payment with a cancel of its remaining coins saved.
    private func cancelled(_ kind: Kind = .ordinary) -> OnchainSendAttempt {
        var cancelled = attempt(kind, .unknown)
        cancelled.releaseTxid = third
        cancelled.releaseWaitsForBlock = true
        return cancelled
    }

    func testWhileACancelWaitsOnlyAConfirmedVersionIsThePayment() async throws {
        let before = cancelled()
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        // Both are at the server
        wallet.statuses = [third: .accepted(txid: third, feeSats: 900), original: .accepted(txid: original, feeSats: 500)]
        var settled = try await service.settle(using: wallet)
        XCTAssertNil(settled)
        XCTAssertEqual(store.snapshot(), [before])
        wallet.statuses[original] = .accepted(txid: original, feeSats: 500, isConfirmed: true)
        settled = try await service.settle(using: wallet)
        XCTAssertEqual(settled, original)
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
    }

    func testACancelThatWasDroppedHoldsNoPaymentBack() async throws {
        for state in [OnchainBroadcastStatus.dropped, .unlisted] {
            let (service, _) = try journal([cancelled()])
            let wallet = PreparedAttemptNodeMock()
            wallet.statuses = [third: state, original: .accepted(txid: original, feeSats: 500)]
            let settled = try await service.settle(using: wallet)
            XCTAssertEqual(settled, original)
        }
        let wallet = PreparedAttemptNodeMock()
        wallet.statusError = OnchainWalletError.WalletStopped
        let isWaiting = await OnchainSendAttemptService.isReleaseWaiting(cancelled(), wallet: wallet)
        XCTAssertTrue(isWaiting, "one that cannot be read may be out")
    }

    func testACancelThatWaitsIsSavedWithoutAnApprovalAndForgottenWhenItWasNotSent() async throws {
        let before = attempt(.ordinary, .unknown)
        let (service, store) = try journal([before])
        do {
            _ = try await service.recordRelease(before, txid: third)
            XCTFail("an ordinary release needs its approval")
        } catch {}
        let saved = try await service.recordRelease(before, txid: third.uppercased(), waitsForBlock: true)
        XCTAssertEqual(saved.releaseTxid, third)
        XCTAssertEqual(saved.releaseWaitsForBlock, true)
        XCTAssertEqual(store.snapshot(), [saved])
        try await service.forgetRelease(before)
        XCTAssertEqual(store.snapshot(), [saved], "the attempt changed since")
        try await service.forgetRelease(saved)
        XCTAssertEqual(store.snapshot(), [before])

        var restored = before
        restored.restoredFromBackup = true
        let (other, _) = try journal([restored])
        do {
            _ = try await other.recordRelease(restored, txid: third, waitsForBlock: true)
            XCTFail("saved for a restored payment")
        } catch {}
    }

    // MARK: - A cancel that the journal does not start

    private func release(_ txid: String, broadcast: @escaping () async throws -> OnchainSendOutcome) -> Bitkit.PreparedOnchainSend {
        Bitkit.PreparedOnchainSend(
            txid: txid, inputs: [OnchainOutpoint(txid: parent, vout: 0)], recipientAmountSats: 700, miningFeeSats: 900, broadcast: broadcast
        )
    }

    func testAReleaseTheJournalDoesNotStartSaysThatNothingWasSent() async throws {
        var approved = attempt(.request)
        approved.releaseApproved = true
        approved.releaseTxid = third
        let (service, store) = try journal([approved])
        var broadcasts = 0
        // The attempt changed since the caller read it, and a release with another ID than the saved one
        var stale = approved
        stale.releaseTxid = second
        for (expected, txid) in [(stale, third), (approved, second)] {
            do {
                _ = try await service.broadcastRelease(expected, release(txid) {
                    broadcasts += 1
                    return .accepted(txid: txid)
                })
                XCTFail("broadcast")
            } catch is PreparedOnchainSendNotSubmitted {
                let mayBeOut = await service.releaseMayBeOut(txid: txid)
                XCTAssertFalse(mayBeOut, "The caller frees its coins")
            }
        }
        XCTAssertEqual(broadcasts, 0)
        XCTAssertEqual(store.snapshot(), [approved])
    }

    func testASecondCancelDuringAReleaseOnItsWayNeitherFreesItNorChangesItsRecord() async throws {
        var approved = attempt(.request)
        approved.releaseApproved = true
        approved.releaseTxid = third
        let (service, store) = try journal([approved])
        var second: [String] = []
        var broadcasts = 0
        let again = release(third) {
            broadcasts += 1
            return .accepted(txid: self.third)
        }
        let first = release(third) {
            broadcasts += 1
            // The second tap builds the same release while the first is at the network
            do {
                _ = try await service.recordRelease(approved, txid: self.second)
                second.append("recorded another release")
            } catch {}
            do {
                _ = try await service.broadcastRelease(approved, again)
                second.append("broadcast")
            } catch is PreparedOnchainSendNotSubmitted {
                second.append("nothing was sent")
            } catch {
                second.append("unresolved")
            }
            let mayBeOut = await service.releaseMayBeOut(txid: self.third.uppercased())
            second.append(mayBeOut ? "kept" : "freed")
            return .unknown(txid: self.third)
        }
        let outcome = try await service.broadcastRelease(approved, first)
        XCTAssertEqual(outcome, .unknown(txid: third))
        XCTAssertEqual(second, ["unresolved", "kept"], "Not said to be unsent, and its coins are not freed")
        XCTAssertEqual(broadcasts, 1)
        XCTAssertEqual(store.snapshot().first?.releaseTxid, third)
        // After an outcome that is not known the release may still be out
        let later = await service.releaseMayBeOut(txid: third)
        XCTAssertTrue(later)
    }

    func testAReleaseThatWasNotSentOrWasRefusedIsNotKeptAsOut() async throws {
        var approved = attempt(.request)
        approved.releaseApproved = true
        approved.releaseTxid = third
        let (service, _) = try journal([approved])
        do {
            _ = try await service.broadcastRelease(approved, release(third) {
                throw PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.WalletStopped)
            })
            XCTFail("sent")
        } catch is PreparedOnchainSendNotSubmitted {}
        var mayBeOut = await service.releaseMayBeOut(txid: third)
        XCTAssertFalse(mayBeOut)

        let outcome = try await service.broadcastRelease(approved, release(third) { .rejected(txid: self.third, reason: "refused") })
        XCTAssertEqual(outcome, .rejected(txid: third, reason: "refused"))
        mayBeOut = await service.releaseMayBeOut(txid: third)
        XCTAssertFalse(mayBeOut)

        do {
            _ = try await service.broadcastRelease(approved, release(third) { throw OnchainWalletError.Timeout })
            XCTFail("no error")
        } catch is PreparedOnchainSendNotSubmitted {
            XCTFail("An error that does not say so is not 'nothing was sent'")
        } catch {}
        mayBeOut = await service.releaseMayBeOut(txid: third)
        XCTAssertTrue(mayBeOut)
    }

    // MARK: - The fee and rate of the winner's activity

    func testTheActivityGetsOnlyWhatIsKnownOfTheWinner() {
        let context = OnchainSendFollowupContext(feeSats: 500, feeRate: 2, tags: [], contact: nil, createdAt: 1)
        var winner = attempt(.ordinary, .accepted, candidates: [original, second])

        // The first transaction: what the send was built with; an existing activity keeps its own
        var fees = OnchainSendLocalFollowup.activityFees(winner, txid: original.uppercased(), context: context)
        XCTAssertEqual([fees.feeSats, UInt64(fees.feeRate)], [500, 2])
        XCTAssertEqual([fees.overwritesFee, fees.overwritesRate], [false, false])

        // A later transaction with nothing known: never the first one's fee or rate
        fees = OnchainSendLocalFollowup.activityFees(winner, txid: second, context: context)
        XCTAssertEqual([fees.feeSats, UInt64(fees.feeRate)], [0, 0])
        XCTAssertEqual([fees.overwritesFee, fees.overwritesRate], [false, false])

        // Its fee is known and its rate is not: the fee is written, the rate is left
        winner.recoveryContext?.candidateFeeSats?[second] = 410
        fees = OnchainSendLocalFollowup.activityFees(winner, txid: second, context: context)
        XCTAssertEqual([fees.feeSats, UInt64(fees.feeRate)], [410, 0])
        XCTAssertEqual([fees.overwritesFee, fees.overwritesRate], [true, false])

        // Both known
        winner.recoveryContext?.candidateFeeRates?[second] = 5
        fees = OnchainSendLocalFollowup.activityFees(winner, txid: second, context: context)
        XCTAssertEqual([fees.feeSats, UInt64(fees.feeRate)], [410, 5])
        XCTAssertEqual([fees.overwritesFee, fees.overwritesRate], [true, true])
    }

    func testTheFeeOfASpenderFoundByTheWalletIsKeptForItsActivity() async throws {
        let followup = RecordingFollowup()
        let (service, store) = try journal([attempt()], followup: followup)
        let wallet = PreparedAttemptNodeMock()
        wallet.spender = spender(pays: 1234, fee: 410)
        _ = try await service.settle(using: wallet)
        _ = try? await service.resumeAcceptedOrdinarySend(walletId: walletId)
        let saved = try XCTUnwrap(followup.saved.first)
        let context = try XCTUnwrap(saved.followupContext)
        let settled = try XCTUnwrap(store.snapshot().first)
        let fees = OnchainSendLocalFollowup.activityFees(settled, txid: third, context: context)
        XCTAssertEqual(fees.feeSats, 410)
        XCTAssertTrue(fees.overwritesFee)
        XCTAssertFalse(fees.overwritesRate, "Its rate is not known: the first transaction's rate is not written as its own")
    }

    // MARK: - Every prepared transaction that is not sent is released

    func testASendThatFailsBeforeTheBroadcastReleasesItsTransaction() async throws {
        let store = MemoryAttemptStore()
        let followup = RecordingFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        do {
            _ = try await service.send(
                using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                followupContext: .init(feeSats: 500, feeRate: 2, tags: ["tag"], contact: nil, createdAt: 1),
                beforeBroadcastAttempt: { throw CancellationError() }
            )
            XCTFail("sent")
        } catch OnchainSendAttemptError.preDispatch {}
        XCTAssertEqual(wallet.releases, [wallet.txid])
        XCTAssertEqual(wallet.broadcasts, 0)
        XCTAssertTrue(store.snapshot().isEmpty)
        XCTAssertEqual(followup.staged, [wallet.txid], "The activity's metadata is stored before the broadcast")
        XCTAssertEqual(followup.unstaged, [wallet.txid], "and removed for a transaction that was not sent")
    }

    func testAPreparedSendIsShownBeforeItsRequestStartsAndCanBeRefused() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        var shown: [String] = []
        do {
            _ = try await service.send(
                using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                beforeBroadcastAttempt: { XCTFail("the request must not start") },
                approvePrepared: {
                    XCTAssertEqual(store.snapshot().first?.txid, $0.txid, "the journal has it before anything is noted about it")
                    shown.append($0.txid)
                    throw EarlierPaymentNotReplaced()
                }
            )
            XCTFail("sent")
        } catch let OnchainSendAttemptError.preDispatch(error) {
            XCTAssertTrue(error is EarlierPaymentNotReplaced, "\(error)")
        }
        XCTAssertEqual(shown, [wallet.txid])
        XCTAssertEqual(wallet.releases, [wallet.txid])
        XCTAssertEqual(wallet.broadcasts, 0)
        XCTAssertTrue(store.snapshot().isEmpty)
    }

    func testASendWhoseAmountDoesNotMatchReleasesItsTransaction() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        do {
            _ = try await service.send(using: wallet, address: address, amountSats: wallet.amount + 1, satsPerVbyte: 2,
                                       utxosToSpend: nil, isMaxAmount: false)
            XCTFail("sent")
        } catch OnchainSendAttemptError.preDispatch {}
        XCTAssertEqual(wallet.releases, [wallet.txid])
        XCTAssertTrue(store.snapshot().isEmpty)
    }

    func testASendThatTheWalletDidNotSubmitReleasesItsTransaction() async throws {
        let store = MemoryAttemptStore()
        let followup = RecordingFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.onBroadcast = { throw PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.Connection(reason: "down")) }
        do {
            _ = try await service.send(using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2,
                                       utxosToSpend: nil, isMaxAmount: false,
                                       followupContext: .init(feeSats: 500, feeRate: 2, tags: [], contact: nil, createdAt: 1))
            XCTFail("sent")
        } catch let OnchainSendAttemptError.preDispatch(error) {
            XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .connection)
        }
        XCTAssertEqual(wallet.releases, [wallet.txid])
        XCTAssertTrue(store.snapshot().isEmpty)
        XCTAssertEqual(followup.unstaged, [wallet.txid])
    }

    func testASendWhoseOwnTransactionIsTheSettledOneKeepsIt() async throws {
        let store = MemoryAttemptStore()
        let followup = RecordingFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = original
        let outcome = try await service.send(
            using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
            beforeBroadcastAttempt: {
                // The wallet's own answer for this transaction arrives before the broadcast call
                try await service.record(.accepted(txid: self.original), attemptId: XCTUnwrap(store.snapshot().first).id)
            }
        )
        XCTAssertEqual(outcome, .accepted(txid: original))
        XCTAssertEqual(wallet.broadcasts, 0)
        XCTAssertTrue(wallet.releases.isEmpty, "The accepted transaction keeps its coins")
        XCTAssertTrue(followup.unstaged.isEmpty)
    }

    func testASendThatCannotReadItsJournalBeforeTheBroadcastReleasesItsTransaction() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = original
        do {
            _ = try await service.send(
                using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                beforeBroadcastAttempt: { store.failLoad = true }
            )
            XCTFail("sent without its journal")
        } catch {}
        XCTAssertEqual(wallet.broadcasts, 0)
        XCTAssertEqual(wallet.releases, [original])
    }

    func testASentOrUnknownTransactionIsNotReleased() async throws {
        for result in [OnchainSendOutcome.accepted(txid: original), .unknown(txid: original), .rejected(txid: original, reason: "ldk")] {
            let store = MemoryAttemptStore()
            let followup = RecordingFollowup()
            let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in nil })
            let wallet = PreparedAttemptNodeMock()
            wallet.txid = original
            wallet.result = result
            _ = try await service.send(using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2,
                                       utxosToSpend: nil, isMaxAmount: false)
            XCTAssertTrue(wallet.releases.isEmpty, "\(result)")
            XCTAssertTrue(followup.unstaged.isEmpty)
            XCTAssertEqual(store.snapshot().count, 1)
        }
    }

    func testAnErrorOfTheBroadcastThatDoesNotSayNothingWasSentIsUnknown() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.onBroadcast = { throw OnchainWalletError.Timeout }
        let outcome = try await service.send(using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2,
                                             utxosToSpend: nil, isMaxAmount: false)
        XCTAssertEqual(outcome, .unknown(txid: wallet.txid))
        XCTAssertTrue(wallet.releases.isEmpty)
        XCTAssertEqual(store.snapshot().first?.status, .unknown)
    }

    func testATransactionKeptForARenewedApprovalIsReleasedWhenItIsDropped() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.miningFee = 900
        do {
            _ = try await service.send(using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2,
                                       utxosToSpend: nil, isMaxAmount: false, reviewedMiningFeeSats: 500)
            XCTFail("sent at a fee the user did not see")
        } catch let OnchainSendAttemptError.preDispatch(error) {
            XCTAssertTrue(error is OnchainSendFeeIncreased)
        }
        XCTAssertTrue(wallet.releases.isEmpty, "It is kept for the user's yes")
        await service.discardHeldCandidate()
        XCTAssertEqual(wallet.releases, [wallet.txid])
        await service.discardHeldCandidate()
        XCTAssertEqual(wallet.releases.count, 1)
    }

    func testAKeptTransactionIsReleasedByTheNextSendAndByTheWalletsStop() async throws {
        for byStop in [true, false] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
            let wallet = PreparedAttemptNodeMock()
            wallet.miningFee = 900
            _ = try? await service.send(using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2,
                                        utxosToSpend: nil, isMaxAmount: false, reviewedMiningFeeSats: 500)
            let kept = wallet.txid
            if byStop {
                await wallet.beforeNodeStop?()
            } else {
                wallet.txid = second
                wallet.miningFee = 400
                wallet.result = .accepted(txid: second)
                _ = try await service.send(using: wallet, address: "bcrt1qother", amountSats: wallet.amount, satsPerVbyte: 2,
                                           utxosToSpend: nil, isMaxAmount: false)
            }
            XCTAssertEqual(wallet.releases, [kept], byStop ? "stop" : "next send")
        }
    }

    func testARetryThatIsNotSentReleasesItsTransactionAndKeepsTheAttempt() async throws {
        let exits: [String] = ["declined", "not authorized", "not submitted"]
        for exit in exits {
            let before = attempt()
            let (service, store) = try journal([before])
            let wallet = PreparedAttemptNodeMock()
            wallet.txid = second
            wallet.inputs = [OnchainOutpoint(txid: parent, vout: 0)]
            if exit == "not submitted" {
                wallet.onBroadcast = { throw PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.Connection(reason: "down")) }
            }
            do {
                _ = try await service.retrySamePayment(
                    using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: original), satsPerVbyte: 3,
                    approvePrepared: {
                        _ in if exit == "declined" {
                            throw CancellationError()
                        }
                    },
                    authorize: {
                        _, _ in if exit == "not authorized" {
                            throw CancellationError()
                        }
                    }
                )
                XCTFail("\(exit): sent")
            } catch {}
            XCTAssertEqual(wallet.releases, [second], exit)
            let saved = try XCTUnwrap(store.snapshot().first, "A retry never removes the attempt")
            XCTAssertEqual(saved.id, before.id)
            XCTAssertEqual(saved.status, .unknown)
            XCTAssertEqual(saved.recoveryContext?.candidateTxids, [original], "\(exit): only the transaction this retry added goes")
        }
    }

    func testARetryWithTheIdOfAnEarlierTransactionKeepsThatTransactionWhenItIsNotSent() async throws {
        // The wallet builds the second transaction again: it was handed over before, so it stays a candidate
        let before = attempt(.ordinary, .unknown, candidates: [original, second])
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = second
        wallet.miningFee = nil
        wallet.inputs = [OnchainOutpoint(txid: parent, vout: 0)]
        wallet.onBroadcast = { throw PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.Timeout) }
        do {
            _ = try await service.retrySamePayment(
                using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: second), satsPerVbyte: 2,
                authorize: { _, _ in }
            )
            XCTFail("sent")
        } catch OnchainSendAttemptError.preDispatch {}
        XCTAssertEqual(wallet.broadcasts, 1)
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, [original, second])
        XCTAssertEqual(store.snapshot().first?.txid, second)
        XCTAssertEqual(store.snapshot().first?.status, .unknown)
    }

    func testARetryMustSpendEveryOriginalCoinAndKeepTheAmount() async throws {
        for wrong in ["coins", "amount"] {
            let before = attempt()
            let (service, store) = try journal([before])
            let wallet = PreparedAttemptNodeMock()
            wallet.txid = second
            wallet.inputs = wrong == "coins" ? [OnchainOutpoint(txid: third, vout: 0)] : [OnchainOutpoint(txid: parent, vout: 0)]
            wallet.amount = wrong == "amount" ? 1000 : 1234
            do {
                _ = try await service.retrySamePayment(
                    using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: original), satsPerVbyte: 3,
                    authorize: { _, _ in }
                )
                XCTFail("\(wrong): sent")
            } catch OnchainSendAttemptError.retryConstruction {}
            XCTAssertEqual(wallet.releases, [second])
            XCTAssertEqual(wallet.broadcasts, 0)
            XCTAssertEqual(store.snapshot(), [before])
        }
    }

    func testABumpThatAddsACoinIsAccepted() async throws {
        let before = attempt()
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = second
        wallet.inputs = [OnchainOutpoint(txid: parent, vout: 0), OnchainOutpoint(txid: third, vout: 1)]
        wallet.result = .accepted(txid: second)
        let outcome = try await service.retrySamePayment(
            using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: original), satsPerVbyte: 3, authorize: { _, _ in }
        )
        XCTAssertEqual(outcome, .accepted(txid: second))
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
    }

    func testARetryTheWalletRefusesAsTooLowCarriesTheRateItNames() async throws {
        let (service, store) = try journal([attempt()])
        let wallet = PreparedAttemptNodeMock()
        wallet.onPrepare = { throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 3001) }
        do {
            _ = try await service.retrySamePayment(
                using: wallet, context: .init(attemptId: XCTUnwrap(store.snapshot().first).id, walletId: walletId, txid: original),
                satsPerVbyte: 3, authorize: { _, _ in }
            )
            XCTFail("retried")
        } catch let OnchainSendAttemptError.retryFeeTooLow(minSatsPerVByte) {
            XCTAssertEqual(minSatsPerVByte, 13)
        }
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, [original])
    }

    func testARetryTheWalletDoesNotBuildSaysWhy() async throws {
        let cases: [(OnchainWalletError, String)] = [
            (.FeeRateTooLow(minSatPerKwu: 3001), "wallet__send_fee_too_low"),
            (.UnsettledBroadcastPaysAddress(txid: third), "wallet__send_retry_address_unsettled"),
            (.DroppedBroadcastPaysAddress(txid: third), "wallet__send_retry_address_dropped"),
            (.ParentTransactionDropped(parentTxid: third), "wallet__send_error_parent_dropped"),
            (.TooManyUnconfirmedAncestors, "wallet__send_error_unconfirmed_chain"),
            (.TransactionMayFundChannel, "wallet__send_retry_fee_fixed"),
            (.UneconomicalOutputs, "wallet__send_error_coins_not_worth_fee"),
        ]
        for (reason, key) in cases {
            let before = attempt()
            let (service, store) = try journal([before])
            let wallet = PreparedAttemptNodeMock()
            wallet.onPrepare = { throw reason }
            do {
                _ = try await service.retrySamePayment(
                    using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: original), satsPerVbyte: 3,
                    authorize: { _, _ in }
                )
                XCTFail("\(reason): retried")
            } catch let error as OnchainSendAttemptError {
                XCTAssertEqual(error.retryRefusal?.key, key, "\(reason)")
            }
            XCTAssertEqual(store.snapshot(), [before])
        }
    }

    func testARetryWhoseCoinsChangedSettlesFirst() async throws {
        let before = attempt()
        let (service, store) = try journal([before])
        let wallet = ChangedCoinsWallet(status: .accepted(txid: original, feeSats: 500))
        let outcome = try await service.retrySamePayment(
            using: wallet, context: .init(attemptId: before.id, walletId: walletId, txid: original), satsPerVbyte: 3, authorize: { _, _ in }
        )
        XCTAssertEqual(outcome, .accepted(txid: original), "The original confirmed, so there is nothing to retry")
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
    }

    // MARK: - Follow-up

    func testAWinnerWithoutAStoredFeeOrRateStillGetsItsFollowup() async throws {
        var accepted = attempt(.ordinary, .accepted, candidates: [original, second])
        accepted.recoveryContext?.candidateFeeRates = [original: 2]
        accepted.recoveryContext?.candidateFeeSats = [original: 500]
        let followup = RecordingFollowup()
        let (service, _) = try journal([accepted], followup: followup)
        _ = try? await service.resumeAcceptedOrdinarySend(walletId: walletId)
        let saved = try XCTUnwrap(followup.saved.first, "A missing fee or rate must not hold the follow-up back")
        XCTAssertEqual(saved.txid, second)
        XCTAssertEqual(saved.followupContext?.feeSats, 500, "The activity keeps what it has")
    }

    // MARK: - Boost

    func testATransactionOfTheOpenAttemptIsNotBoostedFromItsActivity() async throws {
        let (service, _) = try journal([attempt(.ordinary, .unknown, candidates: [original, second])])
        let open = await [service.isCandidateOfOpenAttempt(txid: original.uppercased()), service.isCandidateOfOpenAttempt(txid: second)]
        XCTAssertEqual(open, [true, true])
        let other = await service.isCandidateOfOpenAttempt(txid: third)
        XCTAssertFalse(other)

        let (settled, _) = try journal([attempt(.ordinary, .accepted)])
        let accepted = await settled.isCandidateOfOpenAttempt(txid: original)
        XCTAssertFalse(accepted, "An accepted payment is boosted as any other")
    }

    // MARK: - Every open attempt has a way out or is a named known case

    /// What a Spark exit says about a savings send to its funding address.
    enum Exit: CaseIterable {
        case none, needsIt, noLongerNeedsIt, unreadable
    }

    /// What the services outside the journal answer for one attempt. They are tested on their own; here each answer
    /// is given, the refusals included.
    struct Answers {
        var wallet: OnchainBroadcastStatus
        var spender: OnchainSpender?
        var requestEnded: Bool
        var exit: Exit
        /// The wallet builds the cancel. False for coins that are not worth its fee, and for a payment with a
        /// transaction that may have reached the network.
        var cancelBuilds: Bool
        /// The request's record carries a proof: the proof service refuses the retry.
        var recordHasProof: Bool
        /// The wallet builds the retry of a send max at its stored rate.
        var maxRetryBuilds: Bool
    }

    /// What ends the attempt: by itself, or by an action Send Pending offers that is not refused when it is tried.
    ///
    /// The journal's own rules are called: `isSpentWithoutPayment`, `paidSats`, `canBeAbandoned`, `isBlocktankFunding`,
    /// `mayFundSparkExit` and `SendPendingScreen.offersRetry`. Three rules of the proof service are assumed here as a
    /// table, and a change to them does not fail this test:
    /// - `ended`: what `onchainRequestHasEnded` answers (an order always, an exit funding when the exit no longer needs
    ///   it, a request when it ended or has no payer);
    /// - `cancelOffered`: `onchainCancelIsOffered`, which is `canBeAbandoned` and `ended`;
    /// - `retryRefused`: what `authorizeOnchainRecovery` and the retry refuse.
    /// `PaykitPaymentProofServiceTests` covers them against the service.
    @MainActor
    private func waysOut(_ attempt: OnchainSendAttempt, _ answers: Answers) async throws -> Set<String> {
        var ways: Set<String> = []
        let mock = PreparedAttemptNodeMock()
        mock.status = answers.wallet
        mock.spender = answers.spender
        if answers.spender?.paidSats(to: attempt.address) != nil {
            ways.insert("settles: another confirmed transaction paid the address")
        }
        if try await OnchainSendAttemptService.isSpentWithoutPayment(attempt, wallet: mock) {
            ways.insert("close: a confirmed transaction spent its coins elsewhere")
        }
        if case .unknown = answers.wallet {
            ways.insert("settles: the next syncs make the record accepted or dropped")
        }
        // A request without a payer or a record counts as ended; an order is never paid again
        let ended: Bool = if attempt.isBlocktankFunding {
            true
        } else if attempt.mayFundSparkExit {
            answers.exit == .noLongerNeedsIt
        } else {
            answers.requestEnded || attempt.recoveryContext?.paymentIdentity == nil
        }
        let cancelOffered = attempt.canBeAbandoned && ended
        if cancelOffered, answers.cancelBuilds {
            ways.insert("cancel")
        }
        let isExitFunding = attempt.mayFundSparkExit && answers.exit != .none
        // Refused when tried: an order, a request that ended or whose record has a proof, an exit whose record cannot
        // be read, a send max the wallet cannot build again
        let retryRefused = attempt.orderId != nil ||
            (attempt.requestId != nil && (answers.requestEnded || answers.recordHasProof)) ||
            (isExitFunding && answers.exit == .unreadable) ||
            (attempt.isMaxAmount && !answers.maxRetryBuilds)
        if !retryRefused, SendPendingScreen.offersRetry(attempt, isSparkExitFunding: isExitFunding, releaseOffered: cancelOffered) {
            ways.insert("retry")
        }
        return ways
    }

    /// The attempts that stay open with nothing to tap, each with what ends it.
    private enum Known {
        static let unreadableExit = "savings send to an exit whose record cannot be read: ends when the record is readable"
        static let cancelNotBuilt = "ended payment whose cancel the wallet does not build: ends when it builds, or a transaction confirms"
        static let proofOnRecord = "request whose record has a proof and that has not ended: ends when the request does, or a transaction confirms"
        static let maxNotRebuilt = "send max the wallet does not build again: ends when a transaction confirms"
    }

    @MainActor
    func testEveryOpenAttemptHasAWayOutOrIsANamedKnownCase() async throws {
        var checked = 0
        var known: Set<String> = []
        let spenders: [OnchainSpender?] = [nil, spender(pays: 1234), spender(pays: nil)]
        let flags = [false, true]
        for kind in Kind.allCases {
            for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
                for wallet in [OnchainBroadcastStatus.unknown, .dropped, .unlisted] {
                    for spender in spenders {
                        for exit in Exit.allCases {
                            for bits in 0 ..< 16 {
                                let answers = Answers(
                                    wallet: wallet, spender: spender, requestEnded: flags[bits & 1], exit: exit,
                                    cancelBuilds: flags[bits >> 1 & 1], recordHasProof: flags[bits >> 2 & 1],
                                    maxRetryBuilds: flags[bits >> 3 & 1]
                                )
                                let attempt = attempt(kind, status)
                                XCTAssertTrue(attempt.blocksNewSend)
                                let ways = try await waysOut(attempt, answers)
                                checked += 1
                                guard ways.isEmpty else { continue }
                                // Nothing settles it by itself, so no confirmed transaction spends its coins
                                XCTAssertNil(spender)
                                var building = answers
                                building.cancelBuilds = true
                                let cancelOffered = try await waysOut(attempt, building).contains("cancel")
                                if attempt.mayFundSparkExit, exit == .unreadable {
                                    known.insert(Known.unreadableExit)
                                } else if cancelOffered {
                                    XCTAssertFalse(answers.cancelBuilds)
                                    known.insert(Known.cancelNotBuilt)
                                } else if kind == .request, answers.recordHasProof, !answers.requestEnded {
                                    known.insert(Known.proofOnRecord)
                                } else if attempt.isMaxAmount, !answers.maxRetryBuilds {
                                    known.insert(Known.maxNotRebuilt)
                                } else {
                                    XCTFail("no way out: \(kind) \(status) \(answers)")
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 6 * 3 * 3 * 3 * 4 * 16)
        XCTAssertEqual(known, [Known.unreadableExit, Known.cancelNotBuilt, Known.proofOnRecord, Known.maxNotRebuilt])
    }
}

/// Records what the journal asks of the activity side.
final class RecordingFollowup: OnchainSendLocalFollowupHandling, @unchecked Sendable {
    private let lock = NSLock()
    private var stagedTxids: [String] = []
    private var unstagedTxids: [String] = []
    private var savedAttempts: [OnchainSendAttempt] = []

    var staged: [String] {
        lock.withLock { stagedTxids }
    }

    var unstaged: [String] {
        lock.withLock { unstagedTxids }
    }

    var saved: [OnchainSendAttempt] {
        lock.withLock { savedAttempts }
    }

    func stage(_ attempt: OnchainSendAttempt) async throws {
        lock.withLock { stagedTxids.append(attempt.txid ?? "") }
    }

    func unstage(txid: String) async {
        lock.withLock { unstagedTxids.append(txid) }
    }

    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        lock.withLock { savedAttempts.append(attempt) }
        throw OnchainSendAttemptError.localFollowupNotSaved
    }
}

/// Names a spender and records which transactions the journal told it to leave out.
private final class ExcludingWallet: TestSendWallet, @unchecked Sendable {
    let spender: OnchainSpender
    var excluded: Set<String> = []
    var currentWalletIndex = 0
    var sendingWallet: AnyObject? {
        nil
    }

    init(spender: OnchainSpender) {
        self.spender = spender
    }

    func confirmedSpender(of _: [OnchainOutpoint], notIn candidates: Set<String>) async throws -> OnchainSpender? {
        excluded = candidates
        return candidates.contains(spender.txid) ? nil : spender
    }
}

/// A wallet whose retry fails because a coin of the payment is gone.
private struct ChangedCoinsWallet: TestSendWallet {
    let status: OnchainBroadcastStatus
    var currentWalletIndex = 0
    var sendingWallet: AnyObject? {
        nil
    }

    func prepareRetry(_: OnchainSendAttempt, satsPerVByte _: UInt64, deadline _: PaykitPreciseInstant?) async throws -> Bitkit.PreparedOnchainSend {
        throw OnchainWalletError.InputsAlreadySpent
    }

    func broadcastStatus(txids _: [String]) async throws -> OnchainBroadcastStatus {
        status
    }
}

private final class CompleteFlag: @unchecked Sendable {
    var value = false
}
