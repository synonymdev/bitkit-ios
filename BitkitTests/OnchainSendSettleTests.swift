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
            inputs: [OnchainOutpoint(txid: parent, vout: 0)], satsPerVbyte: 2, paymentIdentity: kind == .request ? "payer" : nil,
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

    func testSettleDuringALiveSendWritesNothingAndTheSendRecordsItsOwnOutcome() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil })
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = original
        wallet.status = .accepted(txid: third, feeSats: 900)
        var settledInFlight: String?? = nil
        wallet.onBroadcast = { settledInFlight = try await service.settle(using: wallet) }
        let outcome = try await service.send(
            using: wallet, address: address, amountSats: wallet.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false
        )
        XCTAssertEqual(outcome, .unknown(txid: original))
        XCTAssertEqual(settledInFlight, .some(nil))
        let saved = try XCTUnwrap(store.snapshot().first)
        XCTAssertEqual(saved.status, .unknown)
        XCTAssertEqual(saved.txid, original)
        XCTAssertEqual(saved.recoveryContext?.candidateTxids, [original])
    }

    func testSettleDuringALiveRetryWritesNothing() async throws {
        let (service, store) = try journal([attempt()])
        let wallet = PreparedAttemptNodeMock()
        wallet.txid = second
        wallet.inputs = [OnchainOutpoint(txid: parent, vout: 0)]
        var settledInFlight: String?? = nil
        wallet.onBroadcast = {
            wallet.status = .accepted(txid: self.third, feeSats: 900)
            settledInFlight = try await service.settle(using: wallet)
        }
        let outcome = try await service.retrySamePayment(
            using: wallet, context: .init(attemptId: XCTUnwrap(store.snapshot().first).id, walletId: walletId, txid: original),
            satsPerVbyte: 3, authorize: { _, _ in }
        )
        XCTAssertEqual(outcome, .unknown(txid: second))
        XCTAssertEqual(settledInFlight, .some(nil))
        let saved = try XCTUnwrap(store.snapshot().first)
        XCTAssertEqual(saved.status, .unknown)
        XCTAssertEqual(saved.recoveryContext?.candidateTxids, [original, second])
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
                    XCTAssertEqual(saved.amountSats, paid, "the real value is stored for every kind")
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
        XCTAssertEqual(saved.paidShort, true)
        let proofTxid = try await service.acceptedTransactionId(for: XCTUnwrap(saved.requestId), paymentIdentity: "payer")
        XCTAssertNil(proofTxid, "No proof of payment may be written for less than the request asked")
        let owed = try await service.acceptedRequestAttempt()
        XCTAssertNil(owed)
        // Its follow-up is the ordinary one, so the attempt does not stay open for a proof that never comes
        _ = try? await service.resumeAcceptedOrdinarySend(walletId: walletId)
        XCTAssertEqual(followup.saved.first?.amountSats, 1000)
    }

    func testARequestPaidInFullKeepsItsProofPath() async throws {
        let (service, store) = try journal([attempt(.request)])
        let wallet = PreparedAttemptNodeMock()
        wallet.spender = spender(pays: 1300)
        _ = try await service.settle(using: wallet)
        let saved = try XCTUnwrap(store.snapshot().first)
        XCTAssertNil(saved.paidShort)
        let proofTxid = try await service.acceptedTransactionId(for: XCTUnwrap(saved.requestId), paymentIdentity: "payer")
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

    func testWithoutANamedSpenderNothingIsAcceptedOrClosed() async throws {
        let before = attempt()
        let (service, store) = try journal([before])
        let wallet = PreparedAttemptNodeMock()
        wallet.spendable = []
        wallet.spender = nil
        let settled = try await service.settle(using: wallet)
        XCTAssertNil(settled)
        let spent = try await OnchainSendAttemptService.isSpentWithoutPayment(before, wallet: wallet)
        XCTAssertFalse(spent, "A coin that is missing from the spendable coins proves nothing")
        XCTAssertEqual(store.snapshot(), [before])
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
            XCTAssertEqual(OnchainError.of(error)?.kind, .connection)
        }
        XCTAssertEqual(wallet.releases, [wallet.txid])
        XCTAssertTrue(store.snapshot().isEmpty)
        XCTAssertEqual(followup.unstaged, [wallet.txid])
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

    // MARK: - Every open attempt has a way out

    /// What a Spark exit says about a savings send to its funding address.
    enum Exit: CaseIterable {
        case none, needsIt, noLongerNeedsIt, unreadable
    }

    /// What ends the attempt: by itself, or by an action Send Pending offers. Built from the app's own rules; what the
    /// request and the exit say is given, as the services that read them are tested on their own.
    private func waysOut(
        _ attempt: OnchainSendAttempt, wallet: OnchainBroadcastStatus, spender: OnchainSpender?, requestEnded: Bool, exit: Exit
    ) async throws -> Set<String> {
        var ways: Set<String> = []
        let mock = PreparedAttemptNodeMock()
        mock.status = wallet
        mock.spender = spender
        if spender?.paidSats(to: attempt.address) != nil {
            ways.insert("settles: another confirmed transaction paid the address")
        }
        if try await OnchainSendAttemptService.isSpentWithoutPayment(attempt, wallet: mock) {
            ways.insert("close: a confirmed transaction spent its coins elsewhere")
        }
        if case .unknown = wallet {
            ways.insert("settles: the next syncs make the record accepted or dropped")
        }
        // A request without a payer or a record counts as ended; an order is never paid again
        let ended: Bool = if attempt.isBlocktankFunding {
            true
        } else if attempt.mayFundSparkExit {
            exit == .noLongerNeedsIt
        } else {
            requestEnded || attempt.recoveryContext?.paymentIdentity == nil
        }
        let cancelOffered = attempt.canBeAbandoned && ended
        if cancelOffered {
            ways.insert("cancel")
        }
        let isExitFunding = attempt.mayFundSparkExit && exit != .none
        // Refused when tried: an order, a request that ended, an exit whose record cannot be read
        let retryRefused = attempt.orderId != nil || (attempt.requestId != nil && requestEnded) || (isExitFunding && exit == .unreadable)
        if !retryRefused, SendPendingScreen.offersRetry(attempt, isSparkExitFunding: isExitFunding, releaseOffered: cancelOffered) {
            ways.insert("retry")
        }
        return ways
    }

    func testNoOpenAttemptIsWithoutAWayOutOrAStatedKnownCase() async throws {
        var checked = 0
        var known: Set<String> = []
        let spenders: [OnchainSpender?] = [nil, spender(pays: 1234), spender(pays: nil)]
        for kind in Kind.allCases {
            for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
                for wallet in [OnchainBroadcastStatus.unknown, .dropped, .unlisted] {
                    for spender in spenders {
                        for requestEnded in [false, true] {
                            for exit in Exit.allCases {
                                let attempt = attempt(kind, status)
                                XCTAssertTrue(attempt.blocksNewSend)
                                let ways = try await waysOut(attempt, wallet: wallet, spender: spender, requestEnded: requestEnded, exit: exit)
                                checked += 1
                                guard ways.isEmpty else { continue }
                                if attempt.mayFundSparkExit, exit == .unreadable {
                                    known.insert("savings send to an exit whose record cannot be read: ends when the record is readable")
                                } else {
                                    XCTFail("no way out: \(kind) \(status) \(wallet) spender \(spender != nil) ended \(requestEnded) \(exit)")
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 6 * 3 * 3 * 3 * 2 * 4)
        XCTAssertEqual(known, ["savings send to an exit whose record cannot be read: ends when the record is readable"])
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
