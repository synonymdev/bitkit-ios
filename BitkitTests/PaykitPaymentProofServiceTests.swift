@testable import Bitkit
import BitkitCore
import LDKNode
import Paykit
import XCTest

@MainActor
final class PaykitPaymentProofServiceTests: XCTestCase {
    private let identity = "pubky\(String(repeating: "z", count: 52))"
    private let counterparty = "pubky\(String(repeating: "y", count: 52))"
    private let paymentHash = "66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925"
    private let preimage = String(repeating: "00", count: 32)
    private let onchainAddress = "bcrt1qpaymentproof"

    private let hardwareWalletId = "trezor:original-ios-wallet"

    func testAcceptedOriginalRetryPrioritizesOnlyDurablyRetainedProof() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        for (walletIndex, failSave) in [(0, false), (0, true), (1, false)] {
            let record = try paymentRequestRecord(endpoints: [endpoint])
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let attemptsStore = MemoryAttemptStore()
            let attempts = OnchainSendAttemptService(store: attemptsStore, localFollowup: FailingShopActivityFollowup())
            let sender = PreparedAttemptNodeMock()
            sender.currentWalletIndex = walletIndex
            sender.amount = request.amount.atomic
            _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                        satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                        requestId: request.id, paymentIdentity: identity)
            let original = try XCTUnwrap(attemptsStore.snapshot().first)
            XCTAssertEqual(original.walletId, OnchainSendAttemptService.walletId(index: walletIndex))
            let context = OnchainSendPendingContext(attemptId: original.id, walletId: original.walletId, txid: original.txid)
            let proof = PendingPaykitPaymentProof(
                identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
                kind: .onchain, paymentStarted: true, paymentIdentifier: original.txid, proofData: nil,
                onchainAddress: onchainAddress, onchainAmountSats: request.amount.atomic, onchainWalletId: WalletScope.default
            )
            let store = PaymentProofMemoryStore()
            await store.seed([proof])
            let sdk = PaymentProofSdkMock(identity: identity, records: [record])
            let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
            sender.txid = String(repeating: "cd", count: 32)
            sender.result = .accepted(txid: sender.txid)
            var authorizations = 0
            let result = try await attempts.retrySamePayment(using: sender, context: context) { admitted, _ in
                XCTAssertEqual(admitted.id, original.id)
                XCTAssertEqual(admitted.recoveryContext?.paymentIdentity, self.identity)
                authorizations += 1
            }
            XCTAssertEqual(result, .accepted(txid: sender.txid))
            XCTAssertEqual(authorizations, 1)
            await sdk.suspendSubmission()
            if failSave {
                await store.failNextSave()
            }
            let resolution = await service.resolvedOnchainPayment(
                requestId: request.id, identity: identity, context: context, priority: .interactive
            )
            XCTAssertNil(resolution, "Failed local follow-up must keep the accepted operation guarded")
            if failSave {
                let retained = await store.snapshot()
                let priorities = await sdk.priorities()
                XCTAssertEqual(retained, [proof])
                XCTAssertTrue(priorities.submission.isEmpty)
                await service.reconcile()
            }
            await sdk.waitForSubmissionStart()
            let saved = await store.snapshot().first
            XCTAssertEqual(saved?.paymentIdentifier, sender.txid)
            XCTAssertEqual(saved?.proofData, sender.txid)
            XCTAssertEqual(saved?.onchainAcceptanceVerified, true)
            let lastSubmission = await sdk.lastSubmission()
            let submitted = try XCTUnwrap(lastSubmission)
            XCTAssertEqual(try proofValues(submitted.proof.exportText()), ["data": sender.txid, "type": PaykitPaymentProofKind.onchain.rawValue])
            await sdk.resumeSubmission()
            await sdk.waitForDelivery(count: 1)
            let priorities = await sdk.priorities()
            XCTAssertEqual(priorities.submission, [failSave || walletIndex != 0 ? .ordered : .interactive])
            XCTAssertEqual(priorities.delivery, [.background])
            XCTAssertEqual(sender.broadcasts, 2)
            XCTAssertEqual(attemptsStore.snapshot().first?.localFollowupComplete, false)
        }
    }

    func testSavedOnchainProofRequiresMatchingRecoveryContextForInteractivePriority() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let txid = String(repeating: "ab", count: 32)
        for contextMismatch in 0 ..< 8 {
            let record = try paymentRequestRecord(endpoints: [endpoint])
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let attemptsStore = MemoryAttemptStore()
            let attempts = OnchainSendAttemptService(store: attemptsStore, localFollowup: FailingShopActivityFollowup())
            let sender = PreparedAttemptNodeMock()
            sender.amount = request.amount.atomic
            sender.result = .accepted(txid: txid)
            _ = try await attempts.send(
                using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false, requestId: request.id,
                paymentIdentity: contextMismatch == 4 ? nil : contextMismatch == 5 ? counterparty : identity
            )
            let original = try XCTUnwrap(attemptsStore.snapshot().first)
            let context: OnchainSendPendingContext? = contextMismatch == 0 ? nil : .init(
                attemptId: contextMismatch == 1 ? UUID() : original.id,
                walletId: contextMismatch == 2 ? OnchainSendAttemptService.walletId(index: 1) : original.walletId,
                txid: contextMismatch == 3 ? String(repeating: "cd", count: 32) : txid
            )
            let proof = PendingPaykitPaymentProof(
                identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
                kind: .onchain, paymentStarted: true, paymentIdentifier: txid, proofData: txid,
                onchainWalletId: contextMismatch == 6 ? hardwareWalletId : WalletScope.default, onchainAcceptanceVerified: true
            )
            let store = PaymentProofMemoryStore()
            await store.seed([proof])
            let sdk = PaymentProofSdkMock(identity: contextMismatch == 7 ? counterparty : identity, records: [record])
            let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
            let resolution = await service.resolvedOnchainPayment(requestId: request.id, identity: identity, context: context, priority: .interactive)
            XCTAssertNil(resolution)
            if contextMismatch >= 6 {
                let saved = await store.snapshot()
                let priorities = await sdk.priorities()
                XCTAssertEqual(saved, [proof])
                XCTAssertTrue(priorities.submission.isEmpty)
                XCTAssertTrue(priorities.delivery.isEmpty)
                continue
            }
            await sdk.waitForDelivery(count: 1)
            let priorities = await sdk.priorities()
            XCTAssertEqual(priorities.submission, [.ordered])
            XCTAssertEqual(priorities.delivery, [.background])
        }
    }

    func testReplacementWinnerBindsOnlyOriginalUnverifiedStartedProof() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        for mismatch in 0 ..< 6 {
            let record = try paymentRequestRecord(endpoints: [endpoint])
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let attemptsStore = MemoryAttemptStore()
            let attempts = OnchainSendAttemptService(store: attemptsStore, localFollowup: FailingShopActivityFollowup())
            let sender = PreparedAttemptNodeMock()
            sender.amount = request.amount.atomic
            _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                        satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                        requestId: request.id, paymentIdentity: identity)
            let original = try XCTUnwrap(attemptsStore.snapshot().first)
            let originalId = try XCTUnwrap(original.txid)
            sender.txid = String(repeating: "cd", count: 32)
            sender.result = .accepted(txid: sender.txid)
            _ = try await attempts.retrySamePayment(
                using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: originalId),
                authorize: { admitted, feeRate in
                    XCTAssertEqual(feeRate, 2)
                    XCTAssertEqual(admitted.requestId, request.id)
                    XCTAssertEqual(admitted.recoveryContext?.paymentIdentity, self.identity)
                    XCTAssertEqual(admitted.address, self.onchainAddress)
                    XCTAssertEqual(admitted.amountSats, request.amount.atomic)
                }
            )
            let proof = PendingPaykitPaymentProof(
                identity: mismatch == 1 ? "pubky" + String(repeating: "x", count: 52) : identity,
                requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain,
                paymentStarted: true, paymentIdentifier: mismatch == 2 ? String(repeating: "ef", count: 32) : originalId,
                proofData: mismatch == 5 ? originalId : nil,
                onchainAddress: mismatch == 3 ? "different-address" : onchainAddress,
                onchainAmountSats: mismatch == 4 ? request.amount.atomic - 1 : request.amount.atomic,
                onchainAcceptanceVerified: mismatch == 5
            )
            let store = PaymentProofMemoryStore()
            await store.seed([proof])
            let sdk = PaymentProofSdkMock(identity: identity, records: [record])
            await sdk.setSubmissionFailure(true)
            let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
            let completed = await service.completeOnchainPayment(
                request,
                txid: sender.txid,
                paymentAppId: "bitkit",
                paymentEndpointIdentifier: endpoint
            )
            XCTAssertFalse(
                completed,
                "Local follow-up deliberately fails; proof binding alone cannot finish the send"
            )
            let saved = await store.snapshot()
            if mismatch == 0 {
                XCTAssertEqual(saved.first?.paymentIdentifier, sender.txid)
                XCTAssertEqual(saved.first?.proofData, sender.txid)
                XCTAssertEqual(saved.first?.onchainAcceptanceVerified, true)
            } else {
                XCTAssertEqual(saved, [proof], "Foreign/verified proof was overwritten")
            }
            XCTAssertEqual(sender.broadcasts, 2)
        }
    }

    func testSoftwareStartedProofRequiresCapturedPayerWhenProvided() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let other = "pubky" + String(repeating: "x", count: 52)
        let proofs = [identity, other].map {
            PendingPaykitPaymentProof(identity: $0, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
                                      kind: .onchain, paymentIdentifier: nil, proofData: nil)
        }
        let store = PaymentProofMemoryStore()
        await store.seed(proofs)
        let sdk = PaymentProofSdkMock(identity: other, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        do {
            try await service.markOnchainPaymentStarted(request, address: onchainAddress, paymentIdentity: identity)
            XCTFail("Profile switch marked another payer's proof")
        } catch {}
        let saved = await store.snapshot()
        XCTAssertEqual(saved, proofs)
    }

    func testRecoveryAuthorizationUsesOriginalStartedRequestWithoutProofMutationOrSubmission() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        for invalid in 0 ..< 8 {
            let record = try paymentRequestRecord(endpoints: [endpoint], state: .accepted)
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let attemptsStore = MemoryAttemptStore()
            let attempts = OnchainSendAttemptService(store: attemptsStore)
            let sender = PreparedAttemptNodeMock()
            sender.amount = request.amount.atomic
            _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                        satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                        requestId: request.id, paymentIdentity: identity)
            let original = try XCTUnwrap(attemptsStore.snapshot().first)
            let proof = PendingPaykitPaymentProof(
                identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain,
                paymentStarted: invalid < 4, paymentIdentifier: original.txid, proofData: nil,
                onchainAddress: invalid % 4 == 2 ? "foreign-address" : onchainAddress,
                onchainAmountSats: request.amount.atomic
            )
            let store = PaymentProofMemoryStore()
            await store.seed([proof])
            let sdk = PaymentProofSdkMock(identity: invalid % 4 == 1 ? counterparty : identity, records: invalid % 4 == 3 ? [] : [record])
            let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
            do {
                let authorized = try await service.authorizeOnchainRecovery(original, restoreStartedProof: false).request
                XCTAssertEqual(invalid % 4, 0)
                XCTAssertEqual(authorized.id, request.id)
                XCTAssertEqual(authorized.amount.atomic, request.amount.atomic)
            } catch { XCTAssertNotEqual(invalid % 4, 0) }
            let saved = await store.snapshot()
            let submissions = await sdk.submissionCount()
            XCTAssertEqual(saved, [proof])
            XCTAssertEqual(submissions, 0)
            XCTAssertEqual(sender.broadcasts, 1)
        }
    }

    private func unknownRequestPayment(
        state: PaymentRequestLifecycleState, records: Bool = true, proofSubmitted: Bool = false, seedProof: Bool = true,
        payer: Bool = true
    ) async throws -> (PaykitPaymentProofService, MemoryAttemptStore, PaymentProofMemoryStore, OnchainSendAttempt) {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let open = try paymentRequestRecord(endpoints: [endpoint], state: .accepted)
        let request = try XCTUnwrap(PaykitPaymentRequest(record: open, now: Date()))
        let record = try paymentRequestRecord(endpoints: [endpoint], state: proofSubmitted ? .proofSubmitted : state)
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: request.id, paymentIdentity: payer ? identity : nil)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        XCTAssertEqual(attempt.status, .unknown)
        let store = PaymentProofMemoryStore()
        if seedProof {
            await store.seed([PendingPaykitPaymentProof(
                identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain,
                paymentStarted: true, paymentIdentifier: attempt.txid, proofData: nil,
                onchainAddress: onchainAddress, onchainAmountSats: request.amount.atomic
            )])
        }
        let sdk = PaymentProofSdkMock(identity: identity, records: records ? [record] : [])
        return (paymentProofService(sdk: sdk, store: store, attemptService: attempts), attemptsStore, store, attempt)
    }

    private func context(_ attempt: OnchainSendAttempt) -> OnchainSendPendingContext {
        .init(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
    }

    func testEndedRequestReleasesPaymentThatNeverReachedTheNetwork() async throws {
        for state in [PaymentRequestLifecycleState.canceled, .proposalExpired, .rejected] {
            let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: state)
            let wallet = ReleaseWalletMock()
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTAssertEqual(wallet.broadcasts, 1)
            XCTAssertTrue(attempts.snapshot().isEmpty)
            let saved = await proofs.snapshot()
            XCTAssertTrue(saved.isEmpty)
        }
    }

    func testPaymentThatMayStillConfirmOrWhoseRequestIsOpenIsKept() async throws {
        let cases: [(PaymentRequestLifecycleState, Bool, Bool, Bool)] = [
            (.accepted, true, false, true),
            (.canceled, true, true, true),
            (.canceled, true, false, false),
        ]
        for (state, hasRecord, proofSubmitted, neverReached) in cases {
            let (service, attempts, proofs, attempt) = try await unknownRequestPayment(
                state: state, records: hasRecord, proofSubmitted: proofSubmitted
            )
            let before = await proofs.snapshot()
            do {
                let wallet = ReleaseWalletMock()
                wallet.neverReached = neverReached
                try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
                XCTFail("Released a payment that must stay pending")
            } catch let error as OnchainSendAbandonError {
                XCTAssertEqual(error, neverReached ? .requestOpen : .mayStillConfirm)
            }
            XCTAssertEqual(attempts.snapshot(), [attempt])
            let after = await proofs.snapshot()
            XCTAssertEqual(after, before)
        }
    }

    func testARequestWithoutARecordIsCancelledAndItsProofRemoved() async throws {
        for state in [PaymentRequestLifecycleState.accepted, .canceled] {
            let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: state, records: false)
            let offered = await service.onchainCancelIsOffered(attempt, coinsSpentElsewhere: false)
            XCTAssertTrue(offered)
            let wallet = ReleaseWalletMock()
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTAssertEqual(wallet.broadcasts, 1)
            XCTAssertTrue(attempts.snapshot().isEmpty)
            let saved = await proofs.snapshot()
            XCTAssertTrue(saved.isEmpty)
        }
    }

    func testARequestWithoutAPayerIsCancelledWithoutAProofStep() async throws {
        for records in [true, false] {
            let (service, attempts, proofs, attempt) = try await unknownRequestPayment(
                state: .accepted, records: records, seedProof: false, payer: false
            )
            XCTAssertNil(attempt.recoveryContext?.paymentIdentity)
            let offered = await service.onchainCancelIsOffered(attempt, coinsSpentElsewhere: false)
            XCTAssertTrue(offered)
            // The proof of another payer for the same request is none of this attempt's
            let foreign = try PendingPaykitPaymentProof(
                identity: counterparty, requestId: XCTUnwrap(attempt.requestId), paymentAppId: "bitkit",
                paymentEndpointIdentifier: PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue, kind: .onchain,
                paymentStarted: true, paymentIdentifier: attempt.txid, proofData: nil,
                onchainAddress: onchainAddress, onchainAmountSats: attempt.amountSats
            )
            await proofs.seed([foreign])
            let wallet = ReleaseWalletMock()
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTAssertEqual(wallet.broadcasts, 1)
            XCTAssertTrue(attempts.snapshot().isEmpty, "The cancel must finish after its release went out")
            let saved = await proofs.snapshot()
            XCTAssertEqual(saved, [foreign])
        }
    }

    func testAPaymentTheWalletKnowsIsSettledAndNeverCancelled() async throws {
        let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .canceled)
        let before = await proofs.snapshot()
        let wallet = ReleaseWalletMock()
        wallet.status = try .accepted(txid: XCTUnwrap(attempt.txid), feeSats: 500)
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("Cancelled a payment that was made")
        } catch let error as OnchainSendAbandonError {
            XCTAssertEqual(error, .mayStillConfirm)
        }
        XCTAssertEqual(wallet.prepared, 0)
        XCTAssertEqual(attempts.snapshot().first?.status, .accepted)
        let after = await proofs.snapshot()
        XCTAssertEqual(after, before)
    }

    func testACancelDuringAScanSaysSoAndChangesNothing() async throws {
        let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .canceled)
        let before = await proofs.snapshot()
        let wallet = ReleaseWalletMock()
        wallet.judgeError = OnchainScanRunning()
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("Cancelled during a scan")
        } catch {
            XCTAssertTrue(error is OnchainScanRunning, "\(error)")
        }
        XCTAssertEqual(wallet.prepared, 0)
        XCTAssertEqual(attempts.snapshot(), [attempt])
        let after = await proofs.snapshot()
        XCTAssertEqual(after, before)
    }

    func testACancelThatIsNotSentFreesItsCoins() async throws {
        for exit in ["declined", "not submitted"] {
            let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .canceled)
            let before = await proofs.snapshot()
            let wallet = ReleaseWalletMock()
            if exit == "not submitted" {
                wallet.broadcastError = PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.Connection(reason: "down"))
            }
            do {
                try await service.abandonUnbroadcastOnchainPayment(
                    context: context(attempt), wallet: wallet,
                    approveRelease: {
                        _ in if exit == "declined" {
                            throw CancellationError()
                        }
                    }
                )
                XCTFail("\(exit): cancelled")
            } catch {}
            XCTAssertEqual(wallet.releases, 1, exit)
            XCTAssertEqual(attempts.snapshot().first?.id, attempt.id, "The payment stays guarded")
            let after = await proofs.snapshot()
            XCTAssertEqual(after, before)
        }
    }

    func testACancelWhoseBroadcastHasNoKnownOutcomeKeepsItsCoinsAndFinishesLater() async throws {
        let (service, attempts, _, attempt) = try await unknownRequestPayment(state: .canceled)
        let wallet = ReleaseWalletMock()
        wallet.broadcastError = OnchainWalletError.Timeout
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("Finished without a known outcome")
        } catch let error as OnchainSendAbandonError {
            XCTAssertEqual(error, .releasePending)
        }
        XCTAssertEqual(wallet.releases, 0, "A release that may be out is never freed")
        let pending = try XCTUnwrap(attempts.snapshot().first)
        XCTAssertEqual(pending.releaseTxid, wallet.releaseTxid)
        // The wallet lists the release later: the cancel finishes without another transaction
        wallet.knownTxids = [wallet.releaseTxid]
        try await service.abandonUnbroadcastOnchainPayment(context: context(pending), wallet: wallet, approveRelease: { _ in })
        XCTAssertEqual(wallet.prepared, 1)
        XCTAssertTrue(attempts.snapshot().isEmpty)
    }

    func testTheCancelOfferFollowsTheWalletAndTheRequest() async throws {
        for (state, later) in [(PaymentRequestLifecycleState.accepted, nil), (.canceled, OnchainCancelOffer.requestEnded)] {
            let (service, _, _, attempt) = try await unknownRequestPayment(state: state)
            let wallet = ReleaseWalletMock()
            wallet.canCancelWithRest = true
            var offer = await service.onchainCancelOffer(attempt, coinsSpentElsewhere: false, wallet: wallet)
            XCTAssertEqual(offer, .coinMissing)
            // The coin is back: only a request that ended still offers the cancel
            wallet.canCancelWithRest = false
            offer = await service.onchainCancelOffer(attempt, coinsSpentElsewhere: false, wallet: wallet)
            XCTAssertEqual(offer, later)
            wallet.canCancelWithRest = true
            offer = await service.onchainCancelOffer(attempt, coinsSpentElsewhere: true, wallet: wallet)
            XCTAssertEqual(offer, .coinsSpentElsewhere)
        }
    }

    func testAnOfferedCancelIsReadAgainOnlyWhileSavingsAreReady() {
        let ready = OnchainReadiness(state: .ready)
        XCTAssertTrue(SendPendingScreen.readsOfferAgain(isOffered: true, readiness: ready))
        XCTAssertFalse(SendPendingScreen.readsOfferAgain(isOffered: false, readiness: ready))
        XCTAssertFalse(SendPendingScreen.readsOfferAgain(isOffered: true, readiness: OnchainReadiness(state: .catchingUp)))
        XCTAssertFalse(SendPendingScreen.readsOfferAgain(isOffered: true, readiness: OnchainReadiness(state: .ready, scanRunning: true)))
    }

    func testAnOfferedRemovalGoesOnlyWhenACompleteViewTellsThatTheCoinsAreBack() {
        var readiness = OnchainReadiness.ready
        readiness.lastSyncAt = Date()
        XCTAssertFalse(SendPendingScreen.keepsRemoval(isOffered: true, isSpent: false, readiness: readiness))
        XCTAssertTrue(SendPendingScreen.keepsRemoval(isOffered: true, isSpent: nil, readiness: readiness), "The look failed")
        XCTAssertFalse(SendPendingScreen.keepsRemoval(isOffered: true, isSpent: true, readiness: readiness), "The look offers it anew")

        var scanning = readiness
        scanning.scanRunning = true
        var failed = readiness
        failed.lastSyncFailed = true
        for incomplete in [scanning, failed, .ready] {
            XCTAssertTrue(SendPendingScreen.keepsRemoval(isOffered: true, isSpent: false, readiness: incomplete))
            XCTAssertFalse(SendPendingScreen.keepsRemoval(isOffered: false, isSpent: false, readiness: incomplete))
        }
    }

    func testACancelWithRemainingCoinsKeepsTheOpenRequestsPaymentAndProofUntilItIsInABlock() async throws {
        let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .accepted)
        let before = await proofs.snapshot()
        let wallet = ReleaseWalletMock()
        wallet.canCancelWithRest = true
        try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
        XCTAssertEqual(wallet.restSyncs, [false, true], "a sync comes before the cancel is built")
        XCTAssertEqual(wallet.broadcasts, 1)
        let waiting = try XCTUnwrap(attempts.snapshot().first)
        XCTAssertEqual(waiting.releaseTxid, wallet.releaseTxid)
        XCTAssertEqual(waiting.releaseWaitsForBlock, true)
        XCTAssertNil(waiting.releaseApproved)
        XCTAssertEqual(waiting.status, .unknown)
        var saved = await proofs.snapshot()
        XCTAssertEqual(saved, before)

        // A second tap builds nothing while the first cancel is out
        wallet.knownTxids = [wallet.releaseTxid]
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("cancelled twice")
        } catch let error as OnchainSendAbandonError {
            XCTAssertEqual(error, .releasePending)
        }
        XCTAssertEqual(wallet.prepared, 1)
        var isEnded = await service.endConfirmedCancel(wallet: wallet)
        XCTAssertFalse(isEnded)
        XCTAssertEqual(attempts.snapshot(), [waiting])

        wallet.spender = OnchainSpender(txid: wallet.releaseTxid, feeSats: 900, outputs: [.init(address: "bcrt1qown", sats: 700)])
        isEnded = await service.endConfirmedCancel(wallet: wallet)
        XCTAssertTrue(isEnded)
        XCTAssertTrue(attempts.snapshot().isEmpty)
        saved = await proofs.snapshot()
        XCTAssertTrue(saved.isEmpty)
    }

    func testACancelWithRemainingCoinsThatWasNotSentLeavesThePaymentAsItWas() async throws {
        for exit in ["declined", "not submitted", "rejected", "changed after the sync"] {
            let (service, attempts, _, attempt) = try await unknownRequestPayment(state: .accepted)
            let wallet = ReleaseWalletMock()
            wallet.canCancelWithRest = true
            switch exit {
            case "not submitted": wallet.broadcastError = PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.Connection(reason: "down"))
            case "rejected": wallet.result = .rejected(txid: wallet.releaseTxid, reason: "refused")
            case "changed after the sync": wallet.canCancelWithRestAfterSync = false
            default: break
            }
            do {
                try await service.abandonUnbroadcastOnchainPayment(
                    context: context(attempt), wallet: wallet,
                    approveRelease: { _ in
                        if exit == "declined" {
                            throw CancellationError()
                        }
                    }
                )
                XCTFail("\(exit): cancelled")
            } catch {
                XCTAssertEqual(error as? OnchainSendAbandonError, exit == "declined" ? nil : .mayStillConfirm, exit)
            }
            XCTAssertEqual(attempts.snapshot(), [attempt], exit)
        }
    }

    func testACancelWithRemainingCoinsOfUnknownOutcomeIsWaitedFor() async throws {
        let (service, attempts, _, attempt) = try await unknownRequestPayment(state: .accepted)
        let wallet = ReleaseWalletMock()
        wallet.canCancelWithRest = true
        wallet.broadcastError = OnchainWalletError.Timeout
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("finished")
        } catch let error as OnchainSendAbandonError {
            XCTAssertEqual(error, .releasePending)
        }
        XCTAssertEqual(wallet.releases, 0)
        XCTAssertEqual(attempts.snapshot().first?.releaseWaitsForBlock, true)
    }

    func testOnlyACancelThatWaitsForItsBlockEndsByItself() async throws {
        let (service, attempts, _, attempt) = try await unknownRequestPayment(state: .accepted)
        let wallet = ReleaseWalletMock()
        wallet.spender = OnchainSpender(txid: wallet.releaseTxid, feeSats: 900, outputs: [.init(address: "bcrt1qown", sats: 700)])
        let isEnded = await service.endConfirmedCancel(wallet: wallet)
        XCTAssertFalse(isEnded)
        XCTAssertEqual(attempts.snapshot(), [attempt])
    }

    func testARemovalThatCannotTellWhetherACoinIsGoneLeavesPaymentAndProof() async throws {
        let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .canceled)
        let before = await proofs.snapshot()
        XCTAssertFalse(before.isEmpty)
        let wallet = ReleaseWalletMock()
        wallet.goneError = OnchainWalletError.Timeout
        // It would cancel the payment if the failure read as "not gone"
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("removed")
        } catch {
            XCTAssertTrue(error is OnchainWalletError, "\(error)")
        }
        var saved = await proofs.snapshot()
        XCTAssertEqual(saved, before)
        XCTAssertEqual(attempts.snapshot(), [attempt])
        XCTAssertEqual(wallet.prepared, 0)

        // The next try reads the wallet again
        wallet.goneError = nil
        wallet.isGone = true
        try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
        XCTAssertTrue(attempts.snapshot().isEmpty)
        saved = await proofs.snapshot()
        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(wallet.prepared, 0, "nothing is sent")
    }

    func testAWaitingCancelStaysWhenTheWalletCannotTellWhetherACoinIsGone() async throws {
        let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .accepted)
        let before = await proofs.snapshot()
        let wallet = ReleaseWalletMock()
        wallet.canCancelWithRest = true
        try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
        let waiting = attempts.snapshot()
        XCTAssertEqual(waiting.first?.releaseWaitsForBlock, true)

        wallet.goneError = OnchainWalletError.Timeout
        var isEnded = await service.endConfirmedCancel(wallet: wallet)
        XCTAssertFalse(isEnded)
        XCTAssertEqual(attempts.snapshot(), waiting)
        let saved = await proofs.snapshot()
        XCTAssertEqual(saved, before)

        wallet.goneError = nil
        wallet.isGone = true
        isEnded = await service.endConfirmedCancel(wallet: wallet)
        XCTAssertTrue(isEnded, "the next sync asks again")
        XCTAssertTrue(attempts.snapshot().isEmpty)
    }

    func testASecondCancelWhileTheFirstIsAtTheNetworkFreesNothing() async throws {
        let (service, attempts, _, attempt) = try await unknownRequestPayment(state: .canceled)
        let wallet = ReleaseWalletMock()
        var second: [String] = []
        let pending = context(attempt)
        wallet.onBroadcast = {
            wallet.onBroadcast = nil
            do {
                try await service.abandonUnbroadcastOnchainPayment(context: pending, wallet: wallet, approveRelease: { _ in })
                second.append("finished")
            } catch {
                second.append("refused")
            }
            second.append("releases \(wallet.releases)")
            second.append(attempts.snapshot().first?.releaseTxid == wallet.releaseTxid ? "record kept" : "record changed")
        }
        try await service.abandonUnbroadcastOnchainPayment(context: pending, wallet: wallet, approveRelease: { _ in })
        XCTAssertEqual(second, ["refused", "releases 0", "record kept"])
        XCTAssertEqual(wallet.broadcasts, 1)
        XCTAssertEqual(wallet.releases, 0, "The release on its way keeps its coins")
        XCTAssertTrue(attempts.snapshot().isEmpty)
    }

    func testReleaseFinishesWhenTheProofWasAlreadyRemoved() async throws {
        let (service, attempts, _, attempt) = try await unknownRequestPayment(state: .canceled, seedProof: false)
        try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: ReleaseWalletMock(), approveRelease: { _ in })
        XCTAssertTrue(attempts.snapshot().isEmpty)
    }

    func testEndedSubscriptionPeriodCountsOnlyWithoutItsOwnProof() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: "2026-10-01T08:00:00Z", anchor: "2026-10-01T08:00:00Z", endsAt: nil
        )
        let active = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: active))
        let request = try XCTUnwrap(subscription.requests(through: Date(), acceptedAt: PaykitPreciseInstant(date: Date())).last)
        let period = try XCTUnwrap(request.billingPeriod)
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: request.id, paymentIdentity: identity)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        let store = PaymentProofMemoryStore()
        await store.seed([PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
            kind: .onchain, billingPeriod: period, paymentStarted: true,
            paymentIdentifier: attempt.txid, proofData: nil, onchainAddress: onchainAddress, onchainAmountSats: request.amount.atomic
        )])
        let thisPeriod = BillingPeriod(startsAt: period.sdkValue.startsAt, endsAt: period.sdkValue.endsAt)
        let olderPeriod = BillingPeriod(startsAt: "2026-09-01T08:00:00Z", endsAt: "2026-10-01T08:00:00Z")
        for (proofPeriod, ended) in [(olderPeriod, true), (thisPeriod, false)] {
            var canceled = try paymentRequestRecord(endpoints: [endpoint], state: .canceled, recurrence: recurrence)
            canceled.paymentProofs = try [paymentProofRecord(endpoint: endpoint, kind: .onchain, data: "older", billingPeriod: proofPeriod)]
            let service = paymentProofService(
                sdk: PaymentProofSdkMock(identity: identity, records: [canceled]), store: store, attemptService: attempts
            )
            let result = try await service.onchainRequestHasEnded(attempt)
            XCTAssertEqual(result, ended)
        }
    }

    func testRejectedOrUnknownReleaseKeepsTheGuardAndProof() async throws {
        for result in ["rejected", "unknown"] {
            let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .canceled)
            let before = await proofs.snapshot()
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
            let after = await proofs.snapshot()
            XCTAssertEqual(after, before)

            // Once a sync puts the release in the wallet, a later cancel finishes without a second release.
            wallet.knownTxids = [wallet.releaseTxid]
            try await service.abandonUnbroadcastOnchainPayment(context: context(pending), wallet: wallet, approveRelease: { _ in })
            XCTAssertEqual(wallet.prepared, 1)
            XCTAssertTrue(attempts.snapshot().isEmpty)
            let finished = await proofs.snapshot()
            XCTAssertTrue(finished.isEmpty)
        }
    }

    func testACoinAlreadySpentElsewhereFinishesTheCancelWithoutAnotherRelease() async throws {
        let (service, attempts, proofs, attempt) = try await unknownRequestPayment(state: .canceled)
        let wallet = ReleaseWalletMock()
        wallet.spender = OnchainSpender(
            txid: String(repeating: "99", count: 32), feeSats: 300, outputs: [.init(address: "bcrt1qelsewhere", sats: 5000)]
        )
        try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
        XCTAssertEqual(wallet.prepared, 0)
        XCTAssertTrue(attempts.snapshot().isEmpty)
        let saved = await proofs.snapshot()
        XCTAssertTrue(saved.isEmpty)
    }

    func testSpentElsewhereCancelCutShortAfterItsProofWasRemovedCanFinish() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let month = currentMonth()
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: month.startsAt, anchor: month.startsAt, endsAt: nil
        )
        var record = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        record.terms?.conversion = .perPeriod
        let quotePeriod = BillingPeriod(startsAt: recurrence.startsAt, endsAt: month.endsAt)
        record.conversionQuotes = [PaymentConversionQuoteRecord(
            eventId: "original", billingPeriod: quotePeriod,
            rates: [ConversionRate(asset: "usdt", value: "100000")], validFrom: recurrence.startsAt,
            expiresAt: PaykitPreciseInstant(date: Date().addingTimeInterval(-60)).timestamp, outboundStatus: nil
        )]
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.requests(through: Date(), acceptedAt: PaykitPreciseInstant(date: Date())).first)
        let period = try XCTUnwrap(request.billingPeriod)
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: request.id, paymentIdentity: identity)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        var proof = PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
            kind: .onchain, billingPeriod: period, paymentStarted: true,
            paymentIdentifier: attempt.txid, proofData: nil, onchainAddress: onchainAddress, onchainAmountSats: request.amount.atomic
        )
        proof.conversionQuoteId = "original"
        // The app dies right after the proof removal: the attempt deletion never runs.
        let store = PaymentProofMemoryStore(onSave: { saved in
            if saved.isEmpty {
                attemptsStore.failSave = true
            }
        })
        await store.seed([proof])
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store, attemptService: attempts
        )
        let wallet = ReleaseWalletMock()
        wallet.spender = OnchainSpender(
            txid: String(repeating: "99", count: 32), feeSats: 300, outputs: [.init(address: "bcrt1qelsewhere", sats: 5000)]
        )
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(attempt), wallet: wallet, approveRelease: { _ in })
            XCTFail("The attempt deletion was expected to fail")
        } catch {}
        await store.seed([])
        attemptsStore.failSave = false
        let leftover = try XCTUnwrap(attemptsStore.snapshot().first)
        do {
            try await service.abandonUnbroadcastOnchainPayment(context: context(leftover), wallet: wallet, approveRelease: { _ in })
        } catch {
            XCTFail("A later cancel must finish once the proof is gone, got \(error)")
        }
        XCTAssertTrue(attemptsStore.snapshot().isEmpty, "The send block stayed after the proof was removed")
    }

    func testReleaseMustSpendAnOriginalCoinAndOutbidEveryCandidate() async throws {
        let (_, _, _, attempt) = try await unknownRequestPayment(state: .canceled)
        let inputs = try XCTUnwrap(attempt.recoveryContext?.inputs)
        let candidateFee = try XCTUnwrap(attempt.recoveryContext?.candidateFeeSats?.values.max() ?? attempt.followupContext?.feeSats)
        func release(_ inputs: [OnchainOutpoint], fee: UInt64) -> Bitkit.PreparedOnchainSend {
            .init(txid: String(repeating: "77", count: 32), inputs: inputs, recipientAmountSats: 500, miningFeeSats: fee,
                  broadcast: { .accepted(txid: String(repeating: "77", count: 32)) })
        }
        XCTAssertTrue(OnchainSendAttemptService.releaseOutbids(release(inputs, fee: candidateFee + 1), attempt))
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(release(inputs, fee: candidateFee), attempt))
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(
            release([OnchainOutpoint(txid: String(repeating: "99", count: 32), vout: 7)], fee: candidateFee + 1), attempt
        ))
    }

    func testApprovedReleaseFinishesAfterItsProofWasRemoved() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: "2026-10-01T08:00:00Z", anchor: "2026-10-01T08:00:00Z", endsAt: nil
        )
        let record = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.requests(through: Date(), acceptedAt: PaykitPreciseInstant(date: Date())).last)
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: request.id, paymentIdentity: identity)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        // The app stopped after the approval and the proof removal, before the attempt was deleted.
        let approved = try await attempts.approveRelease(attempt)
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: PaymentProofMemoryStore(), attemptService: attempts
        )
        let hasEnded = try await service.onchainRequestHasEnded(approved)
        XCTAssertTrue(hasEnded)
        try await service.abandonUnbroadcastOnchainPayment(context: .init(attemptId: approved.id, walletId: approved.walletId,
                                                                          txid: approved.txid),
                                                           wallet: ReleaseWalletMock(), approveRelease: { _ in })
        XCTAssertTrue(attemptsStore.snapshot().isEmpty)
    }

    func testCanceledSubscriptionReleasesAfterItsProofWasRemoved() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: "2026-10-01T08:00:00Z", anchor: "2026-10-01T08:00:00Z", endsAt: nil
        )
        let active = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: active))
        let request = try XCTUnwrap(subscription.requests(through: Date(), acceptedAt: PaykitPreciseInstant(date: Date())).last)
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: request.id, paymentIdentity: identity)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        let canceled = try paymentRequestRecord(endpoints: [endpoint], state: .canceled, recurrence: recurrence)
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [canceled]), store: PaymentProofMemoryStore(), attemptService: attempts
        )
        try await service.abandonUnbroadcastOnchainPayment(context: .init(attemptId: attempt.id, walletId: attempt.walletId,
                                                                          txid: attempt.txid),
                                                           wallet: ReleaseWalletMock(), approveRelease: { _ in })
        XCTAssertTrue(attemptsStore.snapshot().isEmpty)
    }

    func testExpiredQuoteEndsAnActiveSubscriptionPeriod() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let month = currentMonth()
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: month.startsAt, anchor: month.startsAt, endsAt: nil
        )
        var record = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        record.terms?.conversion = .perPeriod
        let quotePeriod = BillingPeriod(startsAt: recurrence.startsAt, endsAt: month.endsAt)
        let quote = { (expiresAt: Date) in PaymentConversionQuoteRecord(
            eventId: "original", billingPeriod: quotePeriod,
            rates: [ConversionRate(asset: "usdt", value: "100000")], validFrom: recurrence.startsAt,
            expiresAt: PaykitPreciseInstant(date: expiresAt).timestamp, outboundStatus: nil
        ) }
        record.conversionQuotes = [quote(Date().addingTimeInterval(3600))]
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.requests(through: Date(), acceptedAt: PaykitPreciseInstant(date: Date())).first)
        let period = try XCTUnwrap(request.billingPeriod)
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: request.id, paymentIdentity: identity)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        var proof = PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
            kind: .onchain, billingPeriod: period, paymentStarted: true,
            paymentIdentifier: attempt.txid, proofData: nil, onchainAddress: onchainAddress, onchainAmountSats: request.amount.atomic
        )
        proof.conversionQuoteId = "original"
        for (expiresAt, ended) in [(Date().addingTimeInterval(3600), false), (Date().addingTimeInterval(-60), true)] {
            record.conversionQuotes = [quote(expiresAt)]
            let store = PaymentProofMemoryStore()
            await store.seed([proof])
            let service = paymentProofService(
                sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store, attemptService: attempts
            )
            let result = try await service.onchainRequestHasEnded(attempt)
            XCTAssertEqual(result, ended)
        }
    }

    func testRecurringRecoveryKeepsOriginalUnpaidBillingPeriod() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let month = currentMonth()
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: month.startsAt, anchor: month.startsAt, endsAt: nil
        )
        var record = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        let quoteExpiry = PaykitPreciseInstant(date: Date().addingTimeInterval(3600))
        record.terms?.conversion = .perPeriod
        record.conversionQuotes = [PaymentConversionQuoteRecord(
            eventId: "original", billingPeriod: BillingPeriod(startsAt: recurrence.startsAt, endsAt: month.endsAt),
            rates: [ConversionRate(asset: "usdt", value: "100000")], validFrom: recurrence.startsAt,
            expiresAt: quoteExpiry.timestamp, outboundStatus: nil
        )]
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.requests(through: Date(), acceptedAt: PaykitPreciseInstant(date: Date())).first)
        let period = try XCTUnwrap(request.billingPeriod)
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        _ = try await attempts.send(using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                    requestId: request.id, paymentIdentity: identity)
        let original = try XCTUnwrap(attemptsStore.snapshot().first)
        var proof = PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
            kind: .onchain, billingPeriod: period, paymentStarted: true,
            paymentIdentifier: original.txid, proofData: nil, onchainAddress: onchainAddress, onchainAmountSats: request.amount.atomic
        )
        proof.conversionQuoteId = "original"
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
        let authorization = try await service.authorizeOnchainRecovery(original, restoreStartedProof: false)
        XCTAssertEqual(authorization.paymentDeadline, quoteExpiry)
        let authorized = authorization.request
        XCTAssertEqual(authorized.id, request.id)
        XCTAssertEqual(authorized.billingPeriod, period)
        XCTAssertEqual(authorized.amount.atomic, original.amountSats)
        let saved = await store.snapshot()
        let submissions = await sdk.submissionCount()
        XCTAssertEqual(saved, [proof])
        XCTAssertEqual(submissions, 0)
        XCTAssertEqual(sender.broadcasts, 1)
        let settledProof = try paymentProofRecord(endpoint: endpoint, kind: .onchain,
                                                  data: XCTUnwrap(original.txid), billingPeriod: period.sdkValue)
        let invalidRecords = try [
            paymentRequestRecord(endpoints: [endpoint], paymentProofs: [settledProof], state: .activeRecurring, recurrence: recurrence),
            paymentRequestRecord(endpoints: [endpoint], state: .canceled, recurrence: recurrence),
            paymentRequestRecord(endpoints: [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue],
                                 state: .activeRecurring, recurrence: recurrence),
        ]
        for invalid in invalidRecords {
            let invalidSdk = PaymentProofSdkMock(identity: identity, records: [invalid])
            let invalidService = paymentProofService(sdk: invalidSdk, store: store, attemptService: attempts)
            do {
                _ = try await invalidService.authorizeOnchainRecovery(original, restoreStartedProof: false)
                XCTFail("Authorized a settled, canceled or changed-endpoint recurring payment")
            } catch {}
            let unchanged = await store.snapshot()
            let invalidSubmissions = await invalidSdk.submissionCount()
            XCTAssertEqual(unchanged, [proof])
            XCTAssertEqual(invalidSubmissions, 0)
        }
        XCTAssertEqual(sender.broadcasts, 1)
    }

    func testHardwarePredispatchReleaseMatchesOnlyOriginalProofAndFailsClosedOnSave() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let otherIdentity = "pubky" + String(repeating: "x", count: 52)
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: otherIdentity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        func proof(payer: String, wallet: String, txid: String? = nil, verified: Bool = false,
                   requestId: PaykitPaymentRequest.ID? = nil) -> PendingPaykitPaymentProof
        {
            PendingPaykitPaymentProof(
                identity: payer,
                requestId: requestId ?? request.id,
                paymentAppId: "bitkit",
                paymentEndpointIdentifier: endpoint,
                kind: .onchain,
                paymentStarted: true,
                paymentIdentifier: txid,
                proofData: verified ? txid : nil,
                onchainWalletId: wallet,
                onchainAcceptanceVerified: verified
            )
        }
        let otherRequest = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(
            endpoints: [endpoint], paymentRequestId: UUID().uuidString
        ), now: Date()))
        let original = proof(payer: identity, wallet: hardwareWalletId)
        let retained = [proof(payer: otherIdentity, wallet: hardwareWalletId),
                        proof(payer: identity, wallet: "trezor:other-wallet"),
                        proof(payer: identity, wallet: hardwareWalletId, requestId: otherRequest.id),
                        proof(payer: identity, wallet: hardwareWalletId, verified: true),
                        proof(payer: identity, wallet: hardwareWalletId, txid: String(repeating: "ab", count: 32)),
                        proof(payer: identity, wallet: hardwareWalletId, txid: String(repeating: "cd", count: 32), verified: true)]
        await store.seed([original] + retained)
        await service.cancelHardwarePaymentBeforeDispatch(request, paymentIdentity: identity, walletId: "missing-wallet")
        let unchanged = await store.snapshot()
        XCTAssertEqual(unchanged, [original] + retained)
        await store.failNextSave()
        await service.cancelHardwarePaymentBeforeDispatch(request, paymentIdentity: identity, walletId: hardwareWalletId)
        let failedClear = await store.snapshot()
        XCTAssertEqual(failedClear, [original] + retained, "Failed durable clear must preserve every original guard")
        await service.cancelHardwarePaymentBeforeDispatch(request, paymentIdentity: identity, walletId: hardwareWalletId)
        let afterClear = await store.snapshot()
        XCTAssertEqual(
            afterClear,
            retained,
            "Current profile must not replace the captured payer; candidate/verified/other wallet proofs stay guarded"
        )
    }

    func testHardwareCompletionRetainsCapturedPayerAfterProfileSwitch() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint], paymentRequestId: UUID().uuidString)
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let otherIdentity = "pubky" + String(repeating: "x", count: 52)
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setSubmissionFailure(true)
        let lookup = PaymentProofHardwareLookup(result: .success(hardwareTransaction(txid: txid)))
        let service = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        func pending(_ payer: String) -> PendingPaykitPaymentProof {
            PendingPaykitPaymentProof(
                identity: payer, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain,
                paymentStarted: true, paymentIdentifier: nil, proofData: nil, onchainAddress: onchainAddress,
                onchainAmountSats: 1000, onchainWalletId: hardwareWalletId
            )
        }
        await store.seed([pending(identity), pending(otherIdentity)])
        await sdk.setIdentity(otherIdentity)
        var resolutions: [PaykitOnchainPaymentResolution] = []
        let subscription = PaykitPaymentProofService.onchainPaymentResolutionPublisher.sink { resolution in
            if resolution.requestId == request.id {
                resolutions.append(resolution)
            }
        }
        defer { subscription.cancel() }

        _ = await service.completeHardwareOnchainPayment(request, paymentIdentity: identity, walletId: hardwareWalletId, txid: txid)

        let proofs = await store.snapshot()
        let original = proofs.first { PubkyPublicKeyFormat.matches($0.identity, identity) }
        let other = proofs.first { PubkyPublicKeyFormat.matches($0.identity, otherIdentity) }
        XCTAssertEqual(original?.paymentIdentifier, txid)
        XCTAssertEqual(original?.proofData, txid)
        XCTAssertEqual(original?.onchainAcceptanceVerified, true)
        XCTAssertNil(other?.paymentIdentifier)
        XCTAssertNil(other?.proofData)
        XCTAssertEqual(other?.onchainAcceptanceVerified, false)
        let originalResolution = PaykitOnchainPaymentResolution(
            identity: identity, requestId: request.id, transactionId: txid, walletId: hardwareWalletId
        )
        XCTAssertEqual(resolutions, [originalResolution])
        await service.consumeOnchainPaymentResolution(originalResolution, activeIdentity: sdk.identityStatus()?.publicKey)
        // Recreate the service to discard every process-local replay marker.
        let reopened = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        await sdk.setIdentity(identity)
        await sdk.setSubmissionFailure(false)
        await reopened.reconcile()
        XCTAssertEqual(
            resolutions,
            [originalResolution, originalResolution],
            "Returning to the original payer must resume its already verified local result"
        )
        let awaitingConsumption = await store.snapshot().first { PubkyPublicKeyFormat.matches($0.identity, identity) }
        XCTAssertEqual(awaitingConsumption?.onchainResolutionAwaitingConsumption, true,
                       "Proof delivery must retain the original local result until its payer consumes it")
        await reopened.consumeOnchainPaymentResolution(originalResolution, activeIdentity: sdk.identityStatus()?.publicKey)
        await reopened.reconcile()
        XCTAssertEqual(resolutions, [originalResolution, originalResolution], "Returning-payer replay occurs once")
        let lookups = await lookup.calls()
        XCTAssertEqual(lookups.count, 1, "Already verified original follow-up must not repeat payment or observation")
    }

    func testHardwareReconciliationPublishesDurableResolutionBeforeProofDelivery() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint], paymentRequestId: UUID().uuidString)
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setSubmissionFailure(true)
        await sdk.suspendSubmission()
        await store.seed([PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
            kind: .onchain, paymentStarted: true, paymentIdentifier: txid, proofData: nil,
            onchainAddress: onchainAddress, onchainAmountSats: 1000, onchainWalletId: hardwareWalletId
        )])
        let lookup = PaymentProofHardwareLookup(result: .success(hardwareTransaction(txid: txid)))
        let service = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        let resolution = PaykitOnchainPaymentResolution(identity: identity, requestId: request.id, transactionId: txid, walletId: hardwareWalletId)
        var resolutions: [PaykitOnchainPaymentResolution] = []
        let subscription = PaykitPaymentProofService.onchainPaymentResolutionPublisher.sink {
            if $0.requestId == request.id {
                resolutions.append($0)
            }
        }
        defer { subscription.cancel() }
        let reconciliation = Task { await service.reconcile() }
        for _ in 0 ..< 100 {
            if await sdk.submissionCount() > 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let startedSubmissions = await sdk.submissionCount()
        XCTAssertEqual(startedSubmissions, 1)
        try? await Task.sleep(for: .milliseconds(250))
        let saved = await store.snapshot().first
        XCTAssertEqual(saved?.proofData, txid)
        XCTAssertEqual(saved?.onchainAcceptanceVerified, true)
        XCTAssertEqual(saved?.onchainLocalFollowupComplete, true)
        XCTAssertEqual(saved?.onchainResolutionAwaitingConsumption, true)
        XCTAssertEqual(resolutions, [resolution], "Durable local completion must not await remote proof delivery")
        await sdk.resumeSubmission()
        await reconciliation.value
        let retained = await store.snapshot().first
        XCTAssertEqual(retained, saved, "Failed delivery must retain the exact durable proof")

        await service.consumeOnchainPaymentResolution(resolution, activeIdentity: nil)
        let restarted = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        await sdk.setSubmissionFailure(false)
        await restarted.reconcile()
        XCTAssertEqual(resolutions, [resolution, resolution], "Unacknowledged completion must survive restart")
        await restarted.consumeOnchainPaymentResolution(resolution, activeIdentity: identity)
        await restarted.reconcile()
        let remaining = await store.snapshot()
        let observations = await lookup.calls()
        let submissions = await sdk.submissionCount()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(observations.count, 1)
        XCTAssertEqual(submissions, 2, "Restart retries proof delivery, not the payment")
        XCTAssertEqual(resolutions.count, 2)
    }

    func testOverlappingHardwareReconciliationCompletesFollowupAndPublishesOnce() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setSubmissionFailure(true)
        let began = expectation(description: "Hardware local follow-up suspended")
        let followup = SuspendedHardwareShopFollowup { began.fulfill() }
        let service = paymentProofService(
            sdk: sdk, store: store,
            hardwareLookup: PaymentProofHardwareLookup(result: .success(hardwareTransaction(txid: txid))),
            hardwareFollowup: { _, _ in await followup.save() }
        )
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, hardwareWalletId: hardwareWalletId, paymentIdentity: identity)
        var observing = false
        var resolutions: [PaykitOnchainPaymentResolution] = []
        let subscription = PaykitPaymentProofService.onchainPaymentResolutionPublisher.sink { resolution in
            if observing, resolution.requestId == request.id {
                resolutions.append(resolution)
            }
        }
        observing = true
        defer { subscription.cancel() }
        let first = Task { await service.completeHardwareOnchainPayment(
            request,
            paymentIdentity: self.identity,
            walletId: self.hardwareWalletId,
            txid: txid
        ) }
        await fulfillment(of: [began], timeout: 2)
        await service.reconcile()
        await followup.resume()
        let completed = await first.value
        XCTAssertTrue(completed)
        await sdk.waitForSubmissionStart()
        let saves = await followup.saveCount()
        let submissions = await sdk.submissionCount()
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(resolutions.map(\.transactionId), [txid])
        await service.reconcile()
        let retrySaves = await followup.saveCount()
        let retriedSubmissions = await sdk.submissionCount()
        XCTAssertEqual(retrySaves, 1)
        XCTAssertEqual(retriedSubmissions, 2, "Failed proof delivery retries without repeating local completion")
        XCTAssertEqual(resolutions.count, 1)
    }

    func testHardwareShopProofRequiresExactFreshOriginalWalletObservation() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setSubmissionFailure(true)
        let lookup = PaymentProofHardwareLookup(result: .success(hardwareTransaction(txid: txid)))
        let service = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, hardwareWalletId: hardwareWalletId, paymentIdentity: identity)

        let completed = await service.completeHardwareOnchainPayment(request, paymentIdentity: identity, walletId: hardwareWalletId, txid: txid)

        XCTAssertTrue(completed)
        let proof = await store.snapshot().first
        XCTAssertEqual(proof?.paymentIdentifier, txid)
        XCTAssertEqual(proof?.proofData, txid)
        XCTAssertEqual(proof?.onchainAcceptanceVerified, true)
        XCTAssertEqual(proof?.onchainWalletId, hardwareWalletId)
        let observed = await lookup.calls()
        XCTAssertEqual(observed, [.init(walletId: hardwareWalletId, txid: txid)])
        let nativeAttempt = try await serviceAttempts[ObjectIdentifier(service)]?.unresolvedAttempt(walletId: WalletScope.default)
        XCTAssertNil(nativeAttempt)
        if completed {
            await sdk.waitForSubmissionStart()
        }
        let submissionCount = await sdk.submissionCount()
        XCTAssertEqual(submissionCount, 1)

        await sdk.setSubmissionFailure(false)
        let restarted = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        await restarted.reconcile()
        let deliveredProofs = await store.snapshot()
        XCTAssertEqual(deliveredProofs.first?.onchainResolutionAwaitingConsumption, true)
        await restarted.consumeOnchainPaymentResolution(
            .init(identity: identity, requestId: request.id, transactionId: txid, walletId: hardwareWalletId),
            activeIdentity: identity
        )
        await restarted.reconcile()
        let remainingProofs = await store.snapshot()
        XCTAssertTrue(remainingProofs.isEmpty)
        let submitted = await sdk.lastSubmission()
        XCTAssertEqual(try submitted.map { try proofValues($0.proof.exportText()) }, ["type": PaykitPaymentProofKind.onchain.rawValue, "data": txid])
        let observationsAfterDelivery = await lookup.calls()
        XCTAssertEqual(observationsAfterDelivery.count, 1, "Verified proof delivery needs no second lookup or payment")
    }

    func testHardwareMissingMismatchedOrInboundObservationStaysPendingAndRestartUsesOriginalContext() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let failures: [Result<TransactionDetail, Error>] = [
            .failure(AccountInfoError.TransactionNotFound(errorDetails: "not observed")),
            .failure(PaymentProofStoreMockError.load),
            .success(hardwareTransaction(txid: String(repeating: "cd", count: 32))),
            .success(hardwareTransaction(txid: txid, sent: 0)),
        ]
        for result in failures {
            let store = PaymentProofMemoryStore()
            let sdk = PaymentProofSdkMock(identity: identity, records: [record])
            await sdk.setSubmissionFailure(true)
            let lookup = PaymentProofHardwareLookup(result: result)
            let service = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
            try await service.markOnchainPaymentStarted(
                request,
                address: onchainAddress,
                hardwareWalletId: hardwareWalletId,
                paymentIdentity: identity
            )

            let completed = await service.completeHardwareOnchainPayment(request, paymentIdentity: identity, walletId: hardwareWalletId, txid: txid)
            XCTAssertFalse(completed)
            let pending = await store.snapshot()
            XCTAssertEqual(pending.first?.paymentIdentifier, txid)
            XCTAssertNil(pending.first?.proofData)
            XCTAssertEqual(pending.first?.onchainAcceptanceVerified, false)
            XCTAssertEqual(pending.first?.paymentStarted, true)
            let submissions = await sdk.submissionCount()
            XCTAssertEqual(submissions, 0)
            do {
                try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
                XCTFail("Original hardware payment must prevent a second payment")
            } catch { XCTAssertEqual(error as? PaykitPaymentRequestError, .operationInProgress) }

            let backup = try JSONDecoder().decode(
                [PaykitPaymentStateBackup.Proof].self,
                from: JSONEncoder().encode(pending.map(PaykitPaymentStateBackup.Proof.init))
            )
            let restartedLookup = PaymentProofHardwareLookup(result: .success(hardwareTransaction(txid: txid)))
            let restarted = paymentProofService(sdk: sdk, store: store, hardwareLookup: restartedLookup)
            try await restarted.restoreBackup(backup)
            await restarted.reconcile()
            let recovered = await store.snapshot().first
            XCTAssertEqual(recovered?.proofData, txid)
            XCTAssertEqual(recovered?.onchainAcceptanceVerified, true)
            let observed = await restartedLookup.calls()
            XCTAssertEqual(observed, [.init(walletId: hardwareWalletId, txid: txid)])
            let nativeAttempt = try await serviceAttempts[ObjectIdentifier(restarted)]?.unresolvedAttempt(walletId: WalletScope.default)
            XCTAssertNil(nativeAttempt)
        }
    }

    func testExactHardwareCandidateReleaseRequiresDurableClear() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        let signed = "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300"
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, hardwareWalletId: hardwareWalletId, paymentIdentity: identity)
        try await service.retainHardwareOnchainCandidate(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic, serializedTx: signed
        )
        await store.failNextSave()
        let failed = await service.clearHardwareCandidateBeforeDispatch(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId, serializedTx: signed
        )
        XCTAssertFalse(failed)
        let retained = await store.snapshot()
        XCTAssertEqual(retained.count, 1)
        let foreign = await service.clearHardwareCandidateBeforeDispatch(
            requestId: request.id, paymentIdentity: identity, walletId: "trezor:other-wallet", serializedTx: signed
        )
        XCTAssertFalse(foreign)
        let cleared = await service.clearHardwareCandidateBeforeDispatch(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId, serializedTx: signed
        )
        XCTAssertTrue(cleared)
        let remaining = await store.snapshot()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testHardwareRetrySkipsIdentityWithoutSignedReceiptForRequest() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let softwareProof = PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint, kind: .onchain, paymentStarted: true,
            paymentIdentifier: nil, proofData: nil,
            onchainWalletId: WalletScope.default
        )
        let unrelated = [
            PaykitPaymentRequest.ID(paymentRequestId: "other-request", counterparty: request.counterparty),
            PaykitPaymentRequest.ID(
                paymentRequestId: request.paymentRequestId, counterparty: request.counterparty,
                billingPeriodStartsAt: Date(timeIntervalSince1970: 1_893_456_000)
            ),
        ].map { id in
            var proof = PendingPaykitPaymentProof(
                identity: identity, requestId: id, paymentAppId: "bitkit",
                paymentEndpointIdentifier: endpoint, kind: .onchain, paymentIdentifier: nil, proofData: nil
            )
            proof.hardwareSignedTransaction = "retained"
            return proof
        }
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setIdentityAvailable(false)
        let service = paymentProofService(sdk: sdk, store: store)

        for proofs in [[], [softwareProof], unrelated + [softwareProof]] {
            await store.seed(proofs)
            let retained = try await service.retainedHardwarePaymentForRetry(request: request)
            XCTAssertNil(retained)
            let saved = await store.snapshot()
            XCTAssertEqual(saved, proofs)
        }
        await store.failNextLoad()
        do {
            _ = try await service.retainedHardwarePaymentForRetry(request: request)
            XCTFail("Unreadable local state must not be treated as an absent receipt")
        } catch PaymentProofStoreMockError.load {}

        let captured = expectation(description: "Captured local proof snapshot")
        await store.pauseNextLoad { captured.fulfill() }
        let cancelled = Task { try await service.retainedHardwarePaymentForRetry(request: request) }
        await fulfillment(of: [captured], timeout: 1)
        cancelled.cancel()
        await store.resumePausedLoad()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled lookup must not continue preparation")
        } catch is CancellationError {}
        let identityReads = await sdk.identityStatusCallCount()
        XCTAssertEqual(identityReads, 0)
    }

    func testHardwareStartAtomicallyRetainsReceiptAcrossAuthorizationBackup() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        let serializedTx = "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300"
        let receipt = HwFundingSignedTx(serializedTx: serializedTx, miningFeeSats: 141, feeRate: 2, totalSpent: request.amount.atomic + 141)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        await store.failNextSave()
        do {
            try await service.markOnchainPaymentStarted(
                request, address: onchainAddress, hardwareWalletId: hardwareWalletId,
                paymentIdentity: identity, signedTx: receipt
            )
            XCTFail("Failed atomic receipt save must stop preparation")
        } catch {}
        let unsaved = await store.snapshot().first
        XCTAssertEqual(unsaved?.paymentStarted, false)
        XCTAssertNil(unsaved?.hardwareSignedTransaction)
        try await service.markOnchainPaymentStarted(
            request, address: onchainAddress, hardwareWalletId: hardwareWalletId,
            paymentIdentity: identity, signedTx: receipt
        )
        let started = await store.snapshot().first
        XCTAssertEqual(started?.hardwareSignedTransaction, serializedTx)
        XCTAssertEqual(started?.paymentIdentifier, try SignedTransactionId.fromHex(serializedTx))
        XCTAssertEqual(started?.paymentStarted, true)
        XCTAssertNil(started?.proofData)
        let snapshot = try await service.backupSnapshot()
        let encoded = try JSONEncoder().encode(snapshot)
        await store.clear()
        let reopened = paymentProofService(sdk: sdk, store: store)
        try await reopened.restoreBackup(JSONDecoder().decode([PaykitPaymentStateBackup.Proof].self, from: encoded))
        let restored = await store.snapshot().first
        XCTAssertEqual(restored?.hardwareSignedTransaction, serializedTx)
        XCTAssertEqual(restored?.paymentIdentifier, started?.paymentIdentifier)
        let retained = try await reopened.retainedHardwareOnchainPayment(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic
        )
        XCTAssertEqual(retained?.signedTx, receipt)
        XCTAssertEqual(retained?.hasAttemptedBroadcast, false)
        let wrongAmount = try await reopened.retainedHardwareOnchainPayment(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic + 1
        )
        XCTAssertNil(wrongAmount)
        await reopened.cancelHardwarePaymentBeforeDispatch(request, paymentIdentity: identity, walletId: hardwareWalletId)
        let cleared = await store.snapshot()
        XCTAssertTrue(cleared.isEmpty, "Known pre-dispatch receipt must be removed")
        try await reopened.restoreBackup(JSONDecoder().decode([PaykitPaymentStateBackup.Proof].self, from: encoded))
        try await reopened.retainHardwareOnchainCandidate(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic, serializedTx: serializedTx
        )
        let attemptedBackup = try await reopened.backupSnapshot()
        let attemptedEncoded = try JSONEncoder().encode(attemptedBackup)
        await store.clear()
        try await reopened.restoreBackup(JSONDecoder().decode([PaykitPaymentStateBackup.Proof].self, from: attemptedEncoded))
        let attempted = try await reopened.retainedHardwareOnchainPayment(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic
        )
        XCTAssertEqual(attempted?.hasAttemptedBroadcast, true)
        try await reopened.markHardwareCandidateRefused(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            serializedTx: serializedTx, refused: true
        )
        let localSnapshot = await store.snapshot()
        let localProof = try XCTUnwrap(localSnapshot.first)
        let localRoundtrip = try JSONDecoder().decode(PendingPaykitPaymentProof.self, from: JSONEncoder().encode(localProof))
        XCTAssertEqual(localRoundtrip.hardwareRefusedForNavigation, true)
        let localReopened = paymentProofService(sdk: sdk, store: store)
        let refused = try await localReopened.retainedHardwareOnchainPayment(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic
        )
        XCTAssertEqual(refused?.isRefusedForNavigation, true)
        XCTAssertEqual(refused?.signedTx, receipt)
        let retryable = await localReopened.retainedHardwarePaymentsForRetry(identity: identity)
        XCTAssertEqual(retryable[request.id]?.hardwareSignedTransaction, serializedTx)
        let retainedRetry = try await localReopened.retainedHardwarePaymentForRetry(request: request)
        XCTAssertEqual(retainedRetry, localProof)
        for removeReceipt in [false, true] {
            let identityRead = expectation(description: "Reading current payer")
            await sdk.suspendIdentityStatus { identityRead.fulfill() }
            let lookup = Task { try await localReopened.retainedHardwarePaymentForRetry(request: request) }
            await fulfillment(of: [identityRead], timeout: 1)
            if removeReceipt {
                await store.clear()
            } else {
                await sdk.setIdentity(counterparty)
            }
            await sdk.resumeIdentityStatus()
            let stale = try await lookup.value
            XCTAssertNil(stale)
            let remaining = await store.snapshot()
            XCTAssertEqual(remaining, removeReceipt ? [] : localSnapshot)
            await sdk.setIdentity(identity)
            await store.seed(localSnapshot)
        }
        let stillGuarded = await localReopened.inFlightRequestIds(identity: identity)
        XCTAssertTrue(stillGuarded.contains(request.id), "Manual reopening must not release the in-flight guard")
        let foreignRetries = await localReopened.retainedHardwarePaymentsForRetry(identity: "pubky" + String(repeating: "y", count: 52))
        XCTAssertTrue(foreignRetries.isEmpty)
        try await localReopened.retainHardwareOnchainCandidate(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic, serializedTx: serializedTx
        )
        let retainedSnapshot = await store.snapshot()
        XCTAssertEqual(retainedSnapshot.first?.hardwareRefusedForNavigation, true, "Retention is not dispatch")
        let refusedBackup = try await localReopened.backupSnapshot()
        let refusedEncoded = try JSONEncoder().encode(refusedBackup)
        XCTAssertFalse(String(decoding: refusedEncoded, as: UTF8.self).contains("hardwareRefusedForNavigation"))
        try await localReopened.markHardwareCandidateRefused(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            serializedTx: serializedTx, refused: false
        )
        let dispatchedSnapshot = await store.snapshot()
        XCTAssertEqual(dispatchedSnapshot.first?.hardwareRefusedForNavigation, false)
        let dispatchedRetries = await localReopened.retainedHardwarePaymentsForRetry(identity: identity)
        XCTAssertTrue(dispatchedRetries.isEmpty, "Unknown dispatch must not be offered as a refused retry")
        await store.clear()
        try await localReopened.restoreBackup(JSONDecoder().decode([PaykitPaymentStateBackup.Proof].self, from: refusedEncoded))
        let conservative = try await localReopened.retainedHardwareOnchainPayment(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic
        )
        XCTAssertEqual(conservative?.hasAttemptedBroadcast, true)
        XCTAssertEqual(conservative?.isRefusedForNavigation, false)

        await reopened.cancelHardwarePaymentBeforeDispatch(request, paymentIdentity: identity, walletId: hardwareWalletId)
        let guarded = await store.snapshot()
        XCTAssertEqual(guarded.count, 1)
    }

    func testHardwareTransactionIdMatchesBackendAndRejectsInvalidReceipt() throws {
        let signed = "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300"
        let legacy = "0200000001f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa724c0300"
        let expected = "605fe246a6d51450ecff51ac3d0415f8824964e06a60ed6e186fa163cf1e9d4e"
        XCTAssertEqual(try SignedTransactionId.fromHex(signed), expected)
        XCTAssertEqual(try SignedTransactionId.fromHex(legacy), expected)
        XCTAssertThrowsError(try SignedTransactionId.fromHex(String(signed.dropLast(2))))
        XCTAssertThrowsError(try SignedTransactionId.fromHex(signed + "00"))
        XCTAssertThrowsError(try SignedTransactionId.fromHex("not-a-transaction"))
    }

    func testHardwareRestartWithoutBroadcastReturnObservesOriginalCandidate() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = "605fe246a6d51450ecff51ac3d0415f8824964e06a60ed6e186fa163cf1e9d4e"
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setSubmissionFailure(true)
        let lookup = PaymentProofHardwareLookup(result: .success(hardwareTransaction(txid: txid)))
        let service = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        let serializedTx = "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300"
        // The first-broadcast coordinator persists the full signed receipt before dispatch.
        let signedTx = HwFundingSignedTx(serializedTx: serializedTx, miningFeeSats: 120, feeRate: 2, totalSpent: request.amount.atomic + 120)
        try await service.markOnchainPaymentStarted(
            request, address: onchainAddress, hardwareWalletId: hardwareWalletId,
            paymentIdentity: identity, signedTx: signedTx
        )
        await store.failNextSave()
        do {
            try await service.retainHardwareOnchainCandidate(
                requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
                address: onchainAddress, amountSats: request.amount.atomic, serializedTx: serializedTx
            )
            XCTFail("Failed receipt persistence must stop dispatch")
        } catch {}
        let unsaved = await store.snapshot().first
        XCTAssertEqual(unsaved?.paymentIdentifier, txid)
        XCTAssertEqual(unsaved?.hardwareDispatchAttempted, false)
        try await service.retainHardwareOnchainCandidate(
            requestId: request.id, paymentIdentity: identity, walletId: hardwareWalletId,
            address: onchainAddress, amountSats: request.amount.atomic, serializedTx: serializedTx
        )
        let retained = await store.snapshot().first
        XCTAssertEqual(retained?.paymentIdentifier, txid)
        XCTAssertNil(retained?.proofData)
        XCTAssertEqual(retained?.onchainAcceptanceVerified, false)
        do {
            try await service.retainHardwareOnchainCandidate(
                requestId: request.id, paymentIdentity: identity, walletId: "trezor:other-wallet",
                address: onchainAddress, amountSats: request.amount.atomic, serializedTx: serializedTx
            )
            XCTFail("Another wallet cannot replace the original hardware receipt")
        } catch {}
        // The native dispatch has no return value: recreate the service from its durable backup.
        let snapshot = try await service.backupSnapshot()
        let backup = try JSONDecoder().decode([PaykitPaymentStateBackup.Proof].self, from: JSONEncoder().encode(snapshot))
        await store.clear()
        let restarted = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        try await restarted.restoreBackup(backup)
        await restarted.reconcile()
        let observed = await lookup.calls()
        XCTAssertEqual(observed, [.init(walletId: hardwareWalletId, txid: txid)])
        let restored = await store.snapshot().first
        XCTAssertEqual(restored?.hardwareSignedTransaction, serializedTx)
        XCTAssertEqual(restored?.hardwareMiningFeeSats, signedTx.miningFeeSats)
        XCTAssertEqual(restored?.hardwareFeeRate, UInt64(signedTx.feeRate))
        XCTAssertEqual(restored?.hardwareTotalSpent, signedTx.totalSpent)
        XCTAssertEqual(restored?.paymentIdentifier, txid)
        XCTAssertEqual(restored?.onchainAcceptanceVerified, true)
    }

    func testHardwareCandidateCannotBeReplacedByDifferentWalletRequestOrTxid() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let otherRecord = try paymentRequestRecord(endpoints: [endpoint], paymentRequestId: UUID().uuidString)
        let otherRequest = try XCTUnwrap(PaykitPaymentRequest(record: otherRecord, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record, otherRecord])
        let lookup = PaymentProofHardwareLookup(result: .failure(PaymentProofStoreMockError.load))
        let service = paymentProofService(sdk: sdk, store: store, hardwareLookup: lookup)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, hardwareWalletId: hardwareWalletId, paymentIdentity: identity)
        _ = await service.completeHardwareOnchainPayment(request, paymentIdentity: identity, walletId: hardwareWalletId, txid: txid)

        let wrongWallet = await service.completeHardwareOnchainPayment(request, paymentIdentity: identity, walletId: "trezor:new-wallet", txid: txid)
        let wrongRequest = await service.completeHardwareOnchainPayment(
            otherRequest,
            paymentIdentity: identity,
            walletId: hardwareWalletId,
            txid: txid
        )
        let wrongTxid = await service.completeHardwareOnchainPayment(request, paymentIdentity: identity, walletId: hardwareWalletId,
                                                                     txid: String(repeating: "cd", count: 32))
        XCTAssertFalse(wrongWallet)
        XCTAssertFalse(wrongRequest)
        XCTAssertFalse(wrongTxid)
        let proof = await store.snapshot().first
        XCTAssertEqual(proof?.paymentIdentifier, txid)
        XCTAssertEqual(proof?.onchainWalletId, hardwareWalletId)
        let observed = await lookup.calls()
        XCTAssertEqual(observed.count, 1)
    }

    func testLightningCompletionCannotOverwriteConcurrentOnchainStart() async throws {
        let onchainEndpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [onchainEndpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let started = PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: onchainEndpoint,
            kind: .onchain, paymentIdentifier: nil, proofData: nil, onchainAmountSats: request.amount.atomic
        )
        let lightningId = PaykitPaymentRequest.ID(
            paymentRequestId: UUID().uuidString, counterparty: counterparty, billingPeriodStartsAt: nil
        )
        let lightning = PendingPaykitPaymentProof(
            identity: identity, requestId: lightningId,
            paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: nil
        )
        let store = SuspendedProofSaveStore(proofs: [started, lightning])
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setSubmissionFailure(true)
        let service = PaykitPaymentProofService(
            sdk: sdk, store: store, attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()),
            logInfo: { _ in }, logWarning: { _ in }
        )
        let completion = Task { await service.completeLightningPayment(paymentHash: paymentHash, preimage: preimage) }
        await store.waitForSuspendedSave()
        let marking = Task { try await service.markOnchainPaymentStarted(request, address: onchainAddress) }
        try await Task.sleep(nanoseconds: 100_000_000)
        await store.resumeSave()
        await completion.value
        try await marking.value
        let proofs = await store.load()
        XCTAssertEqual(proofs.first(where: { $0.requestId == request.id })?.paymentStarted, true)
        XCTAssertEqual(proofs.first(where: { $0.requestId == lightningId })?.proofData, preimage)
    }

    private func hardwareTransaction(txid: String, sent: UInt64 = 1200) -> TransactionDetail {
        TransactionDetail(
            txid: txid, received: 100, sent: sent, net: -1100, amount: 1000, fee: 100,
            direction: sent > 0 ? .sent : .received, blockHeight: nil, timestamp: nil, confirmations: 0,
            inputs: [], outputs: [], size: 112, vsize: 112, weight: 448, feeRate: 1
        )
    }

    func testSubscriptionHistoryKeepsPaymentProofKind() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let billingPeriod = BillingPeriod(
            startsAt: "2027-01-01T08:00:00.000Z",
            endsAt: "2027-02-01T08:00:00.000Z"
        )
        let acceptedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T08:00:00Z"))
        let through = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let cases: [(PublicPaykitService.MethodId, PaykitPaymentProofKind)] = [
            (.bitcoinLightningBolt11, .lightning),
            (.regtestOnchainP2wpkh, .onchain),
        ]

        for (method, proofKind) in cases {
            let proof = try paymentProofRecord(
                endpoint: method.rawValue,
                kind: proofKind,
                data: String(repeating: "01", count: 32),
                billingPeriod: billingPeriod
            )
            let record = try paymentRequestRecord(
                endpoints: [method.rawValue],
                paymentProofs: [proof],
                state: .activeRecurring,
                recurrence: recurrence
            )
            let subscription = try XCTUnwrap(PaykitSubscription(record: record))
            let request = try XCTUnwrap(
                subscription.requests(through: through, acceptedAt: PaykitPreciseInstant(date: acceptedAt)).first
            )

            XCTAssertEqual(request.lifecycleState, .proofSubmitted)
            XCTAssertEqual(request.paymentProofKind, proofKind)
        }
    }

    func testDurableLightningProofDoesNotWaitForRemoteEnqueueOrTransport() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let proofRemoved = expectation(description: "Local proof removed after durable submission")
        let store = PaymentProofMemoryStore { proofs in
            if proofs.isEmpty {
                proofRemoved.fulfill()
            }
        }
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        await store.seed([PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: nil
        )])
        await sdk.suspendSubmission()
        await sdk.suspendDelivery()
        let completed = expectation(description: "Durable proof releases completion before remote enqueue")
        let task = Task {
            await service.completeLightningPayment(paymentHash: paymentHash, preimage: preimage, priority: .interactive)
            completed.fulfill()
        }
        await sdk.waitForSubmissionStart()
        await fulfillment(of: [completed], timeout: 1)
        let snapshot = try await service.backupSnapshot()
        XCTAssertEqual(try snapshot.map { try $0.restored() }.first?.proofData, preimage)
        await sdk.resumeSubmission()
        await sdk.waitForDelivery(count: 1)
        await fulfillment(of: [proofRemoved], timeout: 1)
        let submissions = await sdk.submissionCount()
        XCTAssertEqual(submissions, 1)
        let remaining = await store.snapshot()
        XCTAssertTrue(remaining.isEmpty)
        await sdk.resumeDelivery()
        await task.value
        let priorities = await sdk.priorities()
        XCTAssertEqual(priorities.submission, [.interactive])
        XCTAssertEqual(priorities.delivery, [.background])
    }

    func testLightningPersistenceFailureKeepsOrderedImmediateFallback() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        await store.seed([PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: nil
        )])
        await store.failNextSave()
        await service.completeLightningPayment(paymentHash: paymentHash, preimage: preimage, priority: .interactive)
        await sdk.waitForDelivery(count: 1)
        let priorities = await sdk.priorities()
        XCTAssertEqual(priorities.submission, [.ordered])
        XCTAssertEqual(priorities.delivery, [.background])
        let remaining = await store.snapshot()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testCompletedLightningPaymentRetriesAfterRestartPastPaymentDeadline() async throws {
        var record = try paymentRequestRecord()
        let deadline = Date().addingTimeInterval(-60)
        record.terms?.paymentDeadline = .at(timestamp: ISO8601DateFormatter().string(from: deadline))
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: deadline.addingTimeInterval(-1)))
        XCTAssertTrue(request.isPaymentDeadlineExpired(at: Date()))
        let proofRemoved = expectation(description: "Local proof removed after durable submission")
        let store = PaymentProofMemoryStore { proofs in
            if proofs.isEmpty {
                proofRemoved.fulfill()
            }
        }
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        await sdk.setSubmissionFailure(true)

        let service = paymentProofService(sdk: sdk, store: store)
        try await store.save([PendingPaykitPaymentProof(
            identity: identity, requestId: request.id, paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: nil
        )])
        await service.completeLightningPayment(paymentHash: paymentHash, preimage: preimage, priority: .interactive)
        await sdk.waitForSubmissionStart()

        let failedSubmissionCount = await sdk.submissionCount()
        let persistedProof = await store.snapshot().first
        let completedProofKinds = await service.completedRequestProofKindsAwaitingSubmission(identity: identity)
        XCTAssertEqual(failedSubmissionCount, 1)
        XCTAssertEqual(persistedProof?.proofData, preimage)
        XCTAssertEqual(completedProofKinds, [request.id: .lightning])

        await sdk.setSubmissionFailure(false)
        let restartedService = paymentProofService(
            sdk: sdk,
            store: store,
            lightningStatus: .succeeded(preimage: preimage)
        )
        await restartedService.reconcile()
        await sdk.waitForDelivery(count: 1)
        await fulfillment(of: [proofRemoved], timeout: 1)

        let submittedProof = await sdk.lastSubmission()
        let submission = try XCTUnwrap(submittedProof)
        XCTAssertNil(submission.billingPeriod)
        XCTAssertEqual(submission.paymentEndpointIdentifier, PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue)
        XCTAssertEqual(
            try proofValues(submission.proof.exportText()),
            ["data": preimage, "type": PaykitPaymentProofKind.lightning.rawValue]
        )
        let remainingProofs = await store.snapshot()
        await sdk.waitForDelivery(count: 1)
        let processCallCount = await sdk.processCallCount()
        XCTAssertTrue(remainingProofs.isEmpty)
        XCTAssertEqual(processCallCount, 1)
        let priorities = await sdk.priorities()
        XCTAssertEqual(priorities.submission, [.interactive, .ordered])
        XCTAssertEqual(priorities.delivery, [.background])
    }

    func testPreparationAcceptsAProofThatFillsOneMessageExactly() async throws {
        for (kind, endpoint) in proofSizeCases {
            let reference = try paymentReference(fillingProofOf: kind, endpoint: endpoint, extraBytes: 0)
            let record = try paymentRequestRecord(endpoints: [endpoint], paymentReference: reference)
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let store = PaymentProofMemoryStore()
            let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: kind)

            let prepared = await store.snapshot()
            XCTAssertEqual(prepared.map(\.requestId), [request.id], "\(kind)")
        }
    }

    func testPreparationRefusesARequestWhoseProofCannotFitOneMessage() async throws {
        for (kind, endpoint) in proofSizeCases {
            let reference = try paymentReference(fillingProofOf: kind, endpoint: endpoint, extraBytes: 1)
            let record = try paymentRequestRecord(endpoints: [endpoint], paymentReference: reference)
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let store = PaymentProofMemoryStore()
            let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

            do {
                try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: kind)
                XCTFail("A request whose proof cannot be delivered must not be paid: \(kind)")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
            }

            let prepared = await store.snapshot()
            XCTAssertTrue(prepared.isEmpty, "\(kind)")
        }
    }

    func testPreparationMeasuresTheAllowanceIdTheProofWillCarry() async throws {
        let endpoint = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
        let reference = try paymentReference(fillingProofOf: .lightning, endpoint: endpoint, extraBytes: 0)
        let record = try paymentRequestRecord(endpoints: [endpoint], paymentReference: reference)
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

        do {
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .lightning,
                                      allowanceId: "30000000-0000-4000-8000-000000000000")
            XCTFail("The Allowance ID makes this proof too long for one message")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }

        let prepared = await store.snapshot()
        XCTAssertTrue(prepared.isEmpty)
    }

    func testMismatchedLightningPreimageIsNotSubmitted() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        try await service.associateLightningPayment(request, paymentHash: paymentHash)
        await service.completeLightningPayment(paymentHash: paymentHash, preimage: String(repeating: "01", count: 32))

        let submissionCount = await sdk.submissionCount()
        let persistedProof = await store.snapshot().first
        XCTAssertEqual(submissionCount, 0)
        XCTAssertNil(persistedProof?.proofData)
    }

    func testExistingProofSuppressesDuplicateSubmission() async throws {
        let proof = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            data: preimage
        )
        let record = try paymentRequestRecord(paymentProofs: [proof])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        await store.seed([PendingPaykitPaymentProof(
            identity: identity, requestId: request.id,
            paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: preimage
        )])
        await sdk.setDeliveryFailure(true)
        await service.reconcile()
        await sdk.waitForDelivery(count: 1)
        await sdk.setDeliveryFailure(false)
        // A recovered local record must retry the durable SDK queue without submitting again.
        await store.seed([PendingPaykitPaymentProof(
            identity: identity, requestId: request.id,
            paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: preimage
        )])
        await service.reconcile()

        let submissionCount = await sdk.submissionCount()
        let remainingProofs = await store.snapshot()
        await sdk.waitForDelivery(count: 2)
        let recipients = await sdk.deliveryRecipients()
        XCTAssertEqual(recipients, [counterparty, counterparty])
        XCTAssertEqual(submissionCount, 0)
        XCTAssertTrue(remainingProofs.isEmpty)
    }

    func testFailedLightningPaymentClearsCorrelation() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        try await service.associateLightningPayment(request, paymentHash: paymentHash)
        await service.failLightningPayment(paymentHash: paymentHash)

        let remainingProofs = await store.snapshot()
        let submissionCount = await sdk.submissionCount()
        XCTAssertTrue(remainingProofs.isEmpty)
        XCTAssertEqual(submissionCount, 0)
    }

    func testFailedLightningPaymentOfOneRequestKeepsAnotherRequestsProofOfTheSameInvoice() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let otherRequestId = PaykitPaymentRequest.ID(paymentRequestId: "other-request", counterparty: request.id.counterparty)
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)
        let otherProof = PendingPaykitPaymentProof(
            identity: identity, requestId: otherRequestId,
            paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: nil
        )
        let otherIdentityProof = PendingPaykitPaymentProof(
            identity: "pubky" + String(repeating: "y", count: 52), requestId: request.id,
            paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: nil
        )
        await store.seed([
            otherIdentityProof,
            PendingPaykitPaymentProof(
                identity: identity, requestId: request.id,
                paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning, paymentStarted: true, paymentIdentifier: paymentHash, proofData: nil
            ),
            otherProof,
        ])

        let removed = await service.failLightningPayment(paymentHash: paymentHash, requestId: request.id, identity: identity)

        XCTAssertTrue(removed)
        let remainingProofs = await store.snapshot()
        XCTAssertEqual(remainingProofs, [otherIdentityProof, otherProof])
    }

    func testCanceledLightningWaitPreservesCorrelationForLaterSettlement() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let proofRemoved = expectation(description: "Local proof removed after durable submission")
        let store = PaymentProofMemoryStore { proofs in
            if proofs.isEmpty {
                proofRemoved.fulfill()
            }
        }
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        try await service.associateLightningPayment(request, paymentHash: paymentHash)
        await service.cancelPreparation(request)

        let correlatedProof = await store.snapshot().first
        XCTAssertEqual(correlatedProof?.paymentIdentifier, paymentHash)

        await service.completeLightningPayment(paymentHash: paymentHash, preimage: preimage)
        await sdk.waitForDelivery(count: 1)
        await fulfillment(of: [proofRemoved], timeout: 1)

        let submissionCount = await sdk.submissionCount()
        let remainingProofs = await store.snapshot()
        XCTAssertEqual(submissionCount, 1)
        XCTAssertTrue(remainingProofs.isEmpty)
    }

    func testUncertainLightningSubmissionPreservesProofUntilSettlement() async throws {
        let errors: [Error] = [
            NodeError.PersistenceFailed(message: "io"),
            Bitkit.AppError(error: NodeError.PersistenceFailed(message: "io")),
            NodeError.DuplicatePayment(message: "pending"),
            NSError(domain: "payment", code: 1),
        ]
        for error in errors {
            let record = try paymentRequestRecord()
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let proofRemoved = expectation(description: "Local proof removed after durable submission")
            let store = PaymentProofMemoryStore { proofs in
                if proofs.isEmpty {
                    proofRemoved.fulfill()
                }
            }
            let sdk = PaymentProofSdkMock(identity: identity, records: [record])
            let service = paymentProofService(sdk: sdk, store: store)
            try await service.prepare(
                request: request,
                paymentAppId: "bitkit",
                paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning
            )
            try await service.associateLightningPayment(request, paymentHash: paymentHash)

            let failed = await service.failLightningPayment(paymentHash: paymentHash, submissionError: error)
            await service.cancelPreparation(request)
            let restartedService = paymentProofService(sdk: sdk, store: store)
            await restartedService.reconcile()

            let inFlight = await restartedService.inFlightRequestIds(identity: identity)
            XCTAssertFalse(failed)
            XCTAssertEqual(inFlight, [request.id])
            let proof = await store.snapshot().first
            XCTAssertEqual(proof?.paymentIdentifier, paymentHash)

            await restartedService.completeLightningPayment(paymentHash: paymentHash, preimage: preimage)
            await sdk.waitForDelivery(count: 1)
            await fulfillment(of: [proofRemoved], timeout: 1)
            let remainingProofs = await store.snapshot()
            let submissionCount = await sdk.submissionCount()
            XCTAssertTrue(remainingProofs.isEmpty)
            XCTAssertEqual(submissionCount, 1)
        }
    }

    func testDefiniteLightningSubmissionFailureClearsProof() async throws {
        let errors: [Error] = [
            PaykitPaymentRequestError.requestExpired,
            Bitkit.AppError(error: PaykitPaymentRequestError.requestExpired),
            PaykitPaymentRequestError.requestUnavailable,
            Bitkit.CustomServiceError.nodeNotSetup,
            Bitkit.AppError(serviceError: .nodeNotStarted),
            NodeError.NotRunning(message: "stopped"),
            NodeError.InvalidInvoice(message: "invalid"),
            NodeError.InvalidAmount(message: "invalid"),
            Bitkit.InvalidBolt11(),
            Bitkit.AppError(error: Bitkit.InvalidBolt11()),
            Bitkit.AppError(error: NodeError.PaymentSendingFailed(message: "no route")),
            Bitkit.ChannelFreeRailSendRefused(reason: "Spark routing fee exceeds the limit"),
            Bitkit.AppError(error: Bitkit.ChannelFreeRailSendRefused(reason: "Spark could not prepare the payment")),
        ]
        for error in errors {
            let record = try paymentRequestRecord()
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let store = PaymentProofMemoryStore()
            let sdk = PaymentProofSdkMock(identity: identity, records: [record])
            let service = paymentProofService(sdk: sdk, store: store)
            try await service.prepare(
                request: request,
                paymentAppId: "bitkit",
                paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning
            )
            try await service.associateLightningPayment(request, paymentHash: paymentHash)

            let failed = await service.failLightningPayment(paymentHash: paymentHash, submissionError: error)

            let remainingProofs = await store.snapshot()
            XCTAssertTrue(failed, "\(error)")
            XCTAssertTrue(remainingProofs.isEmpty, "\(error)")
        }
    }

    func testUnstartedSubscriptionPreparationIsDiscardedBeforeCancellation() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.paymentDueOnAcceptance(at: now))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]),
            store: store
        )

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )

        let protectedRequestIds = try await service.protectedRequestIdsForSubscriptionCancellation(
            identity: identity,
            subscriptionId: subscription.id
        )
        XCTAssertTrue(protectedRequestIds.isEmpty)
        let remainingProofs = await store.snapshot()
        XCTAssertTrue(remainingProofs.isEmpty)
    }

    func testStartedSubscriptionPaymentIsProtectedFromCancellation() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.paymentDueOnAcceptance(at: now))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]),
            store: store
        )
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)

        let protectedRequestIds = try await service.protectedRequestIdsForSubscriptionCancellation(
            identity: identity,
            subscriptionId: subscription.id
        )

        XCTAssertEqual(protectedRequestIds, [request.id])
        let remainingProofs = await store.snapshot()
        XCTAssertEqual(remainingProofs.map(\.requestId), [request.id])
    }

    func testCancelPreparationDoesNotRemoveAnotherIdentityProof() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let otherIdentityProof = PendingPaykitPaymentProof(
            identity: "pubky\(String(repeating: "x", count: 52))",
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            paymentIdentifier: nil,
            proofData: nil
        )
        await store.seed([otherIdentityProof])
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]),
            store: store
        )

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        await service.cancelPreparation(request)

        let remainingProofs = await store.snapshot()
        XCTAssertEqual(remainingProofs, [otherIdentityProof])
    }

    func testOnchainPaymentSubmitsTransactionIdForSelectedEndpoint() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let proofRemoved = expectation(description: "On-chain proof removed after submission")
        let store = PaymentProofMemoryStore { proofs in
            if proofs.isEmpty {
                proofRemoved.fulfill()
            }
        }
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        let txid = String(repeating: "ab", count: 32)

        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        let inFlightRequestIds = await service.inFlightRequestIds(identity: identity)
        XCTAssertEqual(inFlightRequestIds, [request.id])
        try await recordAcceptedAttempt(service: service, request: request, txid: String(repeating: "ab", count: 32))
        await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        await sdk.waitForSubmissionStart()
        await fulfillment(of: [proofRemoved], timeout: 1)

        let submittedProof = await sdk.lastSubmission()
        let submission = try XCTUnwrap(submittedProof)
        XCTAssertEqual(submission.paymentAppId, "paykit-server")
        XCTAssertEqual(submission.paymentEndpointIdentifier, endpoint)
        XCTAssertEqual(
            try proofValues(submission.proof.exportText()),
            ["data": txid, "type": PaykitPaymentProofKind.onchain.rawValue]
        )
        let remainingProofs = await store.snapshot()
        XCTAssertTrue(remainingProofs.isEmpty)
    }

    func testSparkWithdrawalSubmitsItsTransactionIdAsTheOnchainProof() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let proofRemoved = expectation(description: "On-chain proof removed after submission")
        let store = PaymentProofMemoryStore { proofs in
            if proofs.isEmpty {
                proofRemoved.fulfill()
            }
        }
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        let txid = String(repeating: "cd", count: 32)

        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, sparkWithdrawal: true)
        let completed = await service.completeSparkOnchainPayment(requestId: request.id, identity: identity, txid: txid)
        await sdk.waitForSubmissionStart()
        await fulfillment(of: [proofRemoved], timeout: 1)

        XCTAssertTrue(completed, "Spark's withdrawal is no node send attempt, yet its txid completes the proof")
        let retried = await service.completeSparkOnchainPayment(requestId: request.id, identity: identity, txid: txid)
        XCTAssertTrue(retried, "A journal retry after the proof was saved must not keep the withdrawal open forever")
        let lastSubmission = await sdk.lastSubmission()
        let submission = try XCTUnwrap(lastSubmission)
        XCTAssertEqual(submission.paymentEndpointIdentifier, endpoint)
        XCTAssertEqual(
            try proofValues(submission.proof.exportText()),
            ["data": txid, "type": PaykitPaymentProofKind.onchain.rawValue]
        )
    }

    func testSparkWithdrawalThatNeverWentOutDropsItsStartedProof() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, sparkWithdrawal: true)
        await service.failSparkOnchainPayment(requestId: request.id, identity: identity)

        let remaining = await store.snapshot()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAnUnsentSparkWithdrawalKeepsItsProofUntilItsAllowanceAttemptIsSettled() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)
        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, sparkWithdrawal: true)

        let unsettled = await service.failSparkOnchainPayment(requestId: request.id, identity: identity, settleAllowance: { false })
        XCTAssertEqual(unsettled, .failed, "A failed allowance write keeps the journal open for a retry")
        let kept = await store.snapshot()
        XCTAssertEqual(kept.count, 1, "The proof stays until its allowance attempt is settled, so a restart still settles it")

        var proofsWhileSettling: Int?
        let released = await service.failSparkOnchainPayment(requestId: request.id, identity: identity, settleAllowance: {
            proofsWhileSettling = await store.snapshot().count
            return true
        })
        XCTAssertEqual(released, .released)
        XCTAssertEqual(proofsWhileSettling, 1, "The allowance attempt is settled before its proof is removed")
        let remaining = await store.snapshot()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAnUnstartedSparkWithdrawalSettlesNoAllowanceAttempt() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: PaymentProofMemoryStore())
        var settled = false

        let release = await service.failSparkOnchainPayment(requestId: request.id, identity: identity, settleAllowance: {
            settled = true
            return true
        })

        XCTAssertEqual(release, .nothingStarted)
        XCTAssertFalse(settled, "Only a started Spark proof has an allowance attempt to settle")
    }

    func testClosingASparkJournalLeavesADirectOnchainProofForTheSameRequest() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

        // A kill left the Spark journal open with only a prepared proof, and the request was then paid directly.
        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await service.failSparkOnchainPayment(requestId: request.id, identity: identity)

        let remaining = await store.snapshot()
        XCTAssertEqual(remaining.count, 1, "The direct send's proof is not the Spark withdrawal's to drop")
    }

    func testAnUnsentSparkWithdrawalProofThatCantBeDroppedSaysSo() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress, sparkWithdrawal: true)
        await store.failNextSave()
        let failed = await service.failSparkOnchainPayment(requestId: request.id, identity: identity)

        XCTAssertEqual(failed, .failed, "The journal stays open only when the caller learns the proof is still there")
        let remaining = await store.snapshot()
        XCTAssertEqual(remaining.count, 1)
        let retried = await service.failSparkOnchainPayment(requestId: request.id, identity: identity)
        XCTAssertEqual(retried, .released)
        let afterRetry = await store.snapshot()
        XCTAssertTrue(afterRetry.isEmpty)
    }

    func testAnUnsentSparkWithdrawalGivesBackItsPrivateListAfterARelaunch() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let privatePaykit = PrivatePaykitService()
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: sdk, store: store)
        try await privatePaykit.consumePrivatePaymentList(publicKey: request.counterparty, context: listContext(version: 6), attemptId: UUID())
        try await privatePaykit.consumePrivatePaymentList(publicKey: request.counterparty, context: listContext(version: 7), attemptId: UUID())

        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(
            request, address: onchainAddress, privatePaymentListVersion: 7, previousPrivatePaymentListVersion: 6, sparkWithdrawal: true
        )
        // Spark's journal closes the withdrawal as never sent after the app restarted.
        let relaunched = paymentProofService(sdk: sdk, store: store)
        await relaunched.failSparkOnchainPayment(requestId: request.id, identity: identity, privatePaykitService: privatePaykit)

        let remaining = await store.snapshot()
        XCTAssertTrue(remaining.isEmpty)
        let released = await privatePaykit.consumedPaymentListVersion(publicKey: request.counterparty)
        XCTAssertEqual(released, 6)
        try await privatePaykit.consumePrivatePaymentList(publicKey: request.counterparty, context: listContext(version: 7), attemptId: UUID())
    }

    func testAKillBeforeTheSparkProofStartsGivesBackTheListAfterARelaunch() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let privatePaykit = PrivatePaykitService()
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: sdk, store: store)
        try await privatePaykit.consumePrivatePaymentList(publicKey: request.counterparty, context: listContext(version: 6), attemptId: UUID())
        try await privatePaykit.consumePrivatePaymentList(publicKey: request.counterparty, context: listContext(version: 7), attemptId: UUID())
        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)

        // Killed after the journal was written, before the proof was marked started: only the journal knows the list.
        let relaunched = paymentProofService(sdk: sdk, store: store)
        let release = await relaunched.failSparkOnchainPayment(
            requestId: request.id,
            identity: identity,
            unstartedPaymentList: SparkContactWithdrawal.PaymentList(version: 7, previousVersion: 6),
            privatePaykitService: privatePaykit
        )

        XCTAssertEqual(release, .nothingStarted)
        let released = await privatePaykit.consumedPaymentListVersion(publicKey: request.counterparty)
        XCTAssertEqual(released, 6, "The unsent request can be paid from its private list again")
    }

    func testAnUnsentSparkWithdrawalLeavesAListAnotherPaymentConsumedSince() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let privatePaykit = PrivatePaykitService()
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)
        try await privatePaykit.consumePrivatePaymentList(publicKey: request.counterparty, context: listContext(version: 7), attemptId: UUID())

        try await service.prepare(request: request, paymentAppId: "paykit-server", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(
            request, address: onchainAddress, privatePaymentListVersion: 7, previousPrivatePaymentListVersion: nil, sparkWithdrawal: true
        )
        try await privatePaykit.consumePrivatePaymentList(publicKey: request.counterparty, context: listContext(version: 8), attemptId: UUID())
        await service.failSparkOnchainPayment(requestId: request.id, identity: identity, privatePaykitService: privatePaykit)

        let remaining = await store.snapshot()
        XCTAssertTrue(remaining.isEmpty)
        let consumed = await privatePaykit.consumedPaymentListVersion(publicKey: request.counterparty)
        XCTAssertEqual(consumed, 8)
    }

    func testOnchainCompletionDoesNotWaitForProofDelivery() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let duplicateSubmission = expectation(description: "No overlapping proof submission")
        duplicateSubmission.isInverted = true
        let sdk = PaymentProofSdkMock(identity: identity, records: [record]) { count in
            if count > 1 {
                duplicateSubmission.fulfill()
            }
        }
        let service = paymentProofService(sdk: sdk, store: store)
        let txid = String(repeating: "ab", count: 32)
        let completion = expectation(description: "On-chain proof state persisted")

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        try await recordAcceptedAttempt(service: service, request: request, txid: String(repeating: "ab", count: 32))
        await sdk.suspendSubmission()
        let completionTask = Task {
            await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
            completion.fulfill()
        }

        await fulfillment(of: [completion], timeout: 1)
        await sdk.waitForSubmissionStart()

        let persistedProof = await store.snapshot().first
        XCTAssertEqual(persistedProof?.paymentIdentifier, txid)
        XCTAssertEqual(persistedProof?.proofData, txid)
        XCTAssertEqual(persistedProof?.onchainAcceptanceVerified, true)
        let identityReadsBeforeReconciliation = await sdk.identityStatusCallCount()
        let requestReadsBeforeReconciliation = await sdk.paymentRequestCallCount()
        let reconciliationStarted = expectation(description: "Reconciliation loaded the persisted proof")
        await store.pauseNextLoad { reconciliationStarted.fulfill() }
        let reconciliation = Task { await service.reconcile() }
        await fulfillment(of: [reconciliationStarted], timeout: 1)
        await store.resumePausedLoad()
        await fulfillment(of: [duplicateSubmission], timeout: 0.5)
        let countDuringSubmission = await sdk.submissionCount()
        XCTAssertEqual(countDuringSubmission, 1)

        await sdk.resumeSubmission()
        await completionTask.value
        await reconciliation.value
        let countAfterReconciliation = await sdk.submissionCount()
        XCTAssertEqual(countAfterReconciliation, 1)
        let identityReadsAfterReconciliation = await sdk.identityStatusCallCount()
        let requestReadsAfterReconciliation = await sdk.paymentRequestCallCount()
        XCTAssertEqual(identityReadsAfterReconciliation, identityReadsBeforeReconciliation + 1)
        XCTAssertEqual(requestReadsAfterReconciliation, requestReadsBeforeReconciliation)
        await sdk.waitForDelivery(count: 1)
        let deliveryCount = await sdk.processCallCount()
        XCTAssertEqual(deliveryCount, 1)
        let priorities = await sdk.priorities()
        XCTAssertEqual(priorities.submission, [.interactive])
        XCTAssertEqual(priorities.delivery, [.background])
    }

    func testAcceptedOnchainCompletionWaitsForOriginalIdentityBeforeProofDelivery() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        let txid = String(repeating: "ab", count: 32)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        try await recordAcceptedAttempt(service: service, request: request, txid: txid)
        await sdk.setIdentityAvailable(false)

        let completed = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        XCTAssertFalse(completed)
        let waitingProof = await store.snapshot().first
        XCTAssertEqual(waitingProof?.paymentStarted, true)
        XCTAssertNil(waitingProof?.proofData)
        let attempts = try XCTUnwrap(serviceAttempts[ObjectIdentifier(service)])
        let acceptedTxid = try await attempts.acceptedTransactionId(for: request.id)
        XCTAssertEqual(acceptedTxid, txid)
        await sdk.suspendSubmission()
        await sdk.setIdentityAvailable(true)
        await service.reconcile()

        let proof = await store.snapshot().first
        XCTAssertEqual(proof?.paymentIdentifier, txid)
        XCTAssertEqual(proof?.proofData, txid)
        await sdk.resumeSubmission()
    }

    func testStartedOnchainPaymentSurvivesPreparationCancellation() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await service.cancelPreparation(request)

        let storedProofs = await store.snapshot()
        let proof = try XCTUnwrap(storedProofs.first)
        XCTAssertTrue(proof.paymentStarted)
    }

    func testUncertainOnchainPaymentDoesNotReconcileByDestinationAndAmount() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(
            endpoints: [endpoint],
            paymentRequestId: "550e8400-e29b-41d4-a716-446655440099"
        )
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await service.reconcile()
        let submissionCount = await sdk.submissionCount()
        let remainingProofs = await store.snapshot()
        XCTAssertEqual(submissionCount, 0)
        XCTAssertEqual(remainingProofs.first?.paymentStarted, true)
        XCTAssertNil(remainingProofs.first?.proofData)
    }

    func testUncertainOnchainPaymentDoesNotReuseTransactionFromBeforeAttempt() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await service.reconcile()

        let submissionCount = await sdk.submissionCount()
        let storedProofs = await store.snapshot()
        let storedProof = try XCTUnwrap(storedProofs.first)
        XCTAssertEqual(submissionCount, 0)
        XCTAssertNil(storedProof.proofData)
        XCTAssertNil(storedProof.onchainMatchingTransactionIdsBeforeAttempt)
    }

    func testAcceptedAttemptReconcilesExactTransactionId() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
        let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
        let txid = String(repeating: "ab", count: 32)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        let attemptId = try await attempts.admit(
            walletId: "node-0", requestId: request.id, orderId: nil,
            address: onchainAddress, amountSats: request.amount.atomic, isMaxAmount: false
        )
        try await attempts.record(.accepted(txid: txid), attemptId: attemptId)
        await service.reconcile()
        await sdk.waitForSubmissionStart()

        let submittedProof = await sdk.lastSubmission()
        let submission = try XCTUnwrap(submittedProof)
        XCTAssertEqual(
            try proofValues(submission.proof.exportText()),
            ["data": txid, "type": PaykitPaymentProofKind.onchain.rawValue]
        )
        let priorities = await sdk.priorities()
        XCTAssertEqual(priorities.submission, [.ordered])
    }

    func testSavedAcceptedShopProofSubmitsAfterCurrentGuardIsReplaced() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let attemptStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptStore, localFollowup: FailingShopActivityFollowup())
        let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
        let txid = String(repeating: "ab", count: 32)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        let id = try await attempts.admit(
            walletId: "node-0", requestId: request.id, orderId: nil,
            address: onchainAddress, amountSats: request.amount.atomic, isMaxAmount: false
        )
        try await attempts.record(.accepted(txid: txid), attemptId: id)
        await sdk.setSubmissionFailure(true)
        let completed = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        XCTAssertFalse(completed, "No local follow-up receipt exists until the explicit acknowledgement below")
        await sdk.waitForSubmissionStart()
        await sdk.setIdentityAvailable(false)
        try await attempts.acknowledgeLocalFollowup(txid: txid)
        let laterSender = PreparedAttemptNodeMock()
        laterSender.amount = 9000
        _ = try await attempts.send(using: laterSender, address: "bcrt1qnew", amountSats: 9000,
                                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
        let countBefore = await sdk.submissionCount()
        await sdk.setIdentityAvailable(true)
        await sdk.setSubmissionFailure(false)
        let restarted = paymentProofService(
            sdk: sdk, store: store, attemptService: OnchainSendAttemptService(store: attemptStore)
        )
        await restarted.reconcile()
        let countAfter = await sdk.submissionCount()
        let submitted = await sdk.lastSubmission()
        XCTAssertGreaterThan(countAfter, countBefore)
        XCTAssertEqual(try proofValues(XCTUnwrap(submitted).proof.exportText()), ["data": txid, "type": PaykitPaymentProofKind.onchain.rawValue])
        XCTAssertEqual(attemptStore.snapshot().first?.status, .unknown, "Earlier paid proof mutated the later send guard")
    }

    func testOnchainProofWriterRequiresExactPositiveAttemptEvidence() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        for result in [OnchainSendOutcome.unknown(txid: txid), .rejected(txid: txid, reason: "fixture refusal"),
                       .accepted(txid: String(repeating: "cd", count: 32))]
        {
            let store = PaymentProofMemoryStore()
            let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
            let sdk = PaymentProofSdkMock(identity: identity, records: [record])
            let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
            try await service.markOnchainPaymentStarted(request, address: onchainAddress)
            let id = try await attempts.admit(
                walletId: "node-0", requestId: request.id, orderId: nil,
                address: onchainAddress, amountSats: request.amount.atomic, isMaxAmount: false
            )
            try await attempts.record(result, attemptId: id)
            let completed = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
            XCTAssertFalse(completed, "A bare txid became acceptance evidence")
            let proof = await store.snapshot().first
            XCTAssertNotEqual(proof?.onchainAcceptanceVerified, true)
            XCTAssertNil(proof?.proofData)
            let count = await sdk.submissionCount()
            XCTAssertEqual(count, 0)
        }
    }

    func testUnmarkedOnchainProofUpgradesOnlyFromExactCurrentPositiveAttempt() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        for observed in [false, true] {
            let store = PaymentProofMemoryStore()
            await store.seed([PendingPaykitPaymentProof(
                identity: identity, requestId: request.id, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
                kind: .onchain, paymentStarted: true, paymentIdentifier: txid, proofData: txid,
                onchainAcceptanceVerified: nil
            )])
            let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
            let id = try await attempts.admit(
                walletId: OnchainSendAttemptService.walletId(index: 0), requestId: request.id, orderId: nil,
                address: onchainAddress, amountSats: request.amount.atomic, isMaxAmount: false
            )
            try await attempts.record(observed ? .unknown(txid: txid) : .accepted(txid: txid), attemptId: id)
            let sdk = PaymentProofSdkMock(identity: identity, records: [record])
            await sdk.setSubmissionFailure(true)
            let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
            if observed {
                await service.reconcile()
                let unmarked = await store.snapshot().first
                XCTAssertNotEqual(unmarked?.onchainAcceptanceVerified, true)
                let count = await sdk.submissionCount()
                XCTAssertEqual(count, 0)
                _ = try await attempts.observeConfirmedTransaction(txid: txid.uppercased())
            }
            await service.reconcile()
            let upgraded = await store.snapshot().first
            XCTAssertEqual(upgraded?.onchainAcceptanceVerified, true)
            XCTAssertEqual(upgraded?.paymentIdentifier, txid)
            let kinds = await service.completedRequestProofKindsAwaitingSubmission(identity: identity)
            XCTAssertEqual(kinds[request.id], .onchain)
        }
    }

    func testAcceptedShopProofFailureRestartsOriginalActivityAndDurableAck() async throws {
        let dbPath = FileManager.default.temporaryDirectory.appendingPathComponent("ShopAcceptedResume-\(UUID())")
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(at: dbPath, withIntermediateDirectories: true)
        _ = try initDb(basePath: dbPath.path)
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let proofDelivered = expectation(description: "Original positive proof moved to durable SDK request store")
        let store = PaymentProofMemoryStore { proofs in
            if proofs.isEmpty {
                proofDelivered.fulfill()
            }
        }
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let attemptStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptStore)
        let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
        let txid = String(repeating: "ab", count: 32)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        _ = try await attempts.send(
            using: node, address: onchainAddress, amountSats: request.amount.atomic,
            satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false, requestId: request.id,
            followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: ["original"], contact: nil, createdAt: 100)
        ) { try await service.markOnchainPaymentStarted(request, address: self.onchainAddress) }
        await store.failNextSave()
        let completed = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        XCTAssertFalse(completed)
        XCTAssertEqual(attemptStore.snapshot().first?.localFollowupComplete, false)
        let failedActivityRestart = paymentProofService(
            sdk: sdk, store: store,
            attemptService: OnchainSendAttemptService(store: attemptStore, localFollowup: FailingShopActivityFollowup())
        )
        await failedActivityRestart.reconcile()
        await fulfillment(of: [proofDelivered], timeout: 2)
        let deliveredProofs = await store.snapshot()
        XCTAssertTrue(deliveredProofs.isEmpty)
        XCTAssertEqual(attemptStore.snapshot().first?.localFollowupComplete, false)
        var isObservingResolutions = false
        var resolutions: [PaykitOnchainPaymentResolution] = []
        let subscription = PaykitPaymentProofService.onchainPaymentResolutionPublisher.sink { resolution in
            if isObservingResolutions, resolution.requestId == request.id {
                resolutions.append(resolution)
            }
        }
        isObservingResolutions = true
        defer { subscription.cancel() }
        let restarted = paymentProofService(
            sdk: sdk, store: store, attemptService: OnchainSendAttemptService(store: attemptStore)
        )
        await restarted.reconcile()
        XCTAssertEqual(attemptStore.snapshot().first?.localFollowupComplete, true)
        XCTAssertEqual(resolutions.map(\.transactionId), [txid])
        XCTAssertEqual(resolutions.first?.identity, identity)
        await restarted.reconcile()
        XCTAssertEqual(resolutions.count, 1)
        let saved = try await Bitkit.CoreService.shared.activity.getOnchainActivityByTxId(txid: txid)
        XCTAssertEqual(saved?.value, request.amount.atomic)
        XCTAssertEqual(saved?.address, onchainAddress)
        XCTAssertEqual(saved?.fee, 123)
        XCTAssertEqual(node.calls, 1)
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(at: dbPath)
    }

    func testBackupDefersStartedProofWhenOriginalAttemptClearsDuringCapture() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store, attemptService: attempts
        )
        let wallet = PaykitPaymentStateBackupTests.goldenWallet(index: 0)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        let id = try await attempts.admit(
            walletId: XCTUnwrap(wallet.originalWalletId), requestId: request.id, orderId: nil,
            address: onchainAddress, amountSats: request.amount.atomic, isMaxAmount: false
        )
        let captured = expectation(description: "Backup captured the original started proof")
        await store.pauseNextLoad { captured.fulfill() }
        let backup = Task { try await service.backupSnapshot(wallet: wallet) }
        await fulfillment(of: [captured], timeout: 2)
        try await attempts.clearBeforeDispatch(attemptId: id)
        await store.seed([])
        await store.resumePausedLoad()
        do {
            _ = try await backup.value
            XCTFail("Backup must defer rather than upload an orphaned started proof")
        } catch { XCTAssertTrue(error is PaymentProofsUnsettled, "The backup must be tried again: \(error)") }
        let settled = try await service.backupSnapshot(wallet: wallet)
        XCTAssertTrue(settled.pendingProofs.isEmpty)
        XCTAssertNil(settled.activeOnchainAttempt)
    }

    func testOverlappingReconciliationCompletesOriginalShopFollowupOnlyOnce() async throws {
        let dbPath = FileManager.default.temporaryDirectory.appendingPathComponent("ShopOverlap-\(UUID())")
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(at: dbPath, withIntermediateDirectories: true)
        _ = try initDb(basePath: dbPath.path)
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let txid = String(repeating: "ab", count: 32)
        let proof = try paymentProofRecord(endpoint: endpoint, kind: .onchain, data: txid)
        let record = try paymentRequestRecord(endpoints: [endpoint], paymentProofs: [proof])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let firstSaveStarted = expectation(description: "Original local completion suspended")
        let followup = SuspendedShopActivityFollowup { firstSaveStarted.fulfill() }
        let attemptStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptStore, localFollowup: followup)
        _ = try await attempts.send(
            using: AttemptNodeMock(result: .accepted(txid: txid)), address: onchainAddress,
            amountSats: request.amount.atomic, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false, requestId: request.id,
            followupContext: .init(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100)
        )
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: PaymentProofMemoryStore(), attemptService: attempts
        )
        var isObservingResolutions = false
        var resolutions: [PaykitOnchainPaymentResolution] = []
        let subscription = PaykitPaymentProofService.onchainPaymentResolutionPublisher.sink { resolution in
            if isObservingResolutions, resolution.requestId == request.id {
                resolutions.append(resolution)
            }
        }
        isObservingResolutions = true
        defer { subscription.cancel() }
        let first = Task { await service.reconcile() }
        await fulfillment(of: [firstSaveStarted], timeout: 2)
        await service.reconcile()
        await followup.resumeFirstSave()
        await first.value
        let saves = await followup.saveCount()
        XCTAssertEqual(saves, 1, "Overlapping reconciliation must not repeat the original activity write")
        XCTAssertEqual(resolutions.map(\.transactionId), [txid])
        XCTAssertEqual(attemptStore.snapshot().first?.localFollowupComplete, true)
        await service.reconcile()
        XCTAssertEqual(resolutions.count, 1)
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(at: dbPath)
    }

    func testAcceptedShopResolutionWaitsForDurableLocalFollowup() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let attemptStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptStore, localFollowup: FailingShopActivityFollowup())
        let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
        let txid = String(repeating: "ab", count: 32)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        _ = try await attempts.send(
            using: AttemptNodeMock(result: .accepted(txid: txid)), address: onchainAddress, amountSats: request.amount.atomic,
            satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false, requestId: request.id,
            followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100)
        ) { try await service.markOnchainPaymentStarted(request, address: self.onchainAddress) }
        var isObservingResolutions = false
        var resolutions: [PaykitOnchainPaymentResolution] = []
        let subscription = PaykitPaymentProofService.onchainPaymentResolutionPublisher.sink { resolution in
            if isObservingResolutions, resolution.requestId == request.id {
                resolutions.append(resolution)
            }
        }
        isObservingResolutions = true
        defer { subscription.cancel() }
        let completed = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        XCTAssertFalse(completed)
        XCTAssertTrue(resolutions.isEmpty)
        XCTAssertEqual(attemptStore.snapshot().first?.localFollowupComplete, false)
    }

    func testAcceptedResultStorageFailureStillCompletesProofWithExactTxid() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let attemptStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptStore)
        let proofStore = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: proofStore, attemptService: attempts)
        let txid = String(repeating: "ab", count: 32)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        _ = try await attempts.send(
            using: node, address: onchainAddress, amountSats: request.amount.atomic,
            satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false, requestId: request.id
        ) {
            try await service.markOnchainPaymentStarted(request, address: self.onchainAddress)
            attemptStore.failSave = true
        }
        await service.reconcile()
        await sdk.waitForSubmissionStart()
        let submitted = await sdk.lastSubmission()
        XCTAssertEqual(try proofValues(XCTUnwrap(submitted).proof.exportText()), ["data": txid, "type": PaykitPaymentProofKind.onchain.rawValue])
        XCTAssertEqual(node.calls, 1)
        XCTAssertEqual(attemptStore.snapshot().first?.status, .pending)
        XCTAssertEqual(attemptStore.snapshot().first?.txid, txid, "Pre-dispatch receipt remains durable even when the acceptance update fails")
        attemptStore.failSave = false
        let restarted = OnchainSendAttemptService(store: attemptStore)
        let knownAfterRestart = try await restarted.acceptedTransactionId(for: request.id)
        XCTAssertNil(knownAfterRestart)
        do {
            _ = try await restarted.send(
                using: node, address: onchainAddress, amountSats: request.amount.atomic,
                satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false, requestId: request.id
            )
            XCTFail("Restart repaid accepted request after result save failure")
        } catch {}
        XCTAssertEqual(node.calls, 1)
    }

    func testFailedProofPersistenceRetainsAcceptedPriorResultForLocalRetry() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let attemptStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptStore, localFollowup: FailingShopActivityFollowup())
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store, attemptService: attempts)
        let txid = String(repeating: "ab", count: 32)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        _ = try await attempts.send(
            using: node, address: onchainAddress, amountSats: request.amount.atomic,
            satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: true, requestId: request.id
        ) { try await service.markOnchainPaymentStarted(request, address: self.onchainAddress) }
        await store.failNextSave()
        let saved = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        XCTAssertFalse(saved)
        XCTAssertEqual(attemptStore.snapshot().first?.status, .accepted)
        XCTAssertEqual(attemptStore.snapshot().first?.localFollowupComplete, false)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        let resumed = try await attempts.send(
            using: node, address: onchainAddress, amountSats: request.amount.atomic,
            satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: true, requestId: request.id
        )
        XCTAssertEqual(resumed, .accepted(txid: txid))
        let retrySaved = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        XCTAssertFalse(retrySaved)
        XCTAssertEqual(attemptStore.snapshot().first?.localFollowupComplete, false)
        await sdk.waitForSubmissionStart()
        let submitted = await sdk.lastSubmission()
        XCTAssertEqual(try proofValues(XCTUnwrap(submitted).proof.exportText()), ["data": txid, "type": PaykitPaymentProofKind.onchain.rawValue])
        try await attempts.acknowledgeLocalFollowup(txid: txid)
        let completed = await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        XCTAssertTrue(completed)
        XCTAssertEqual(node.calls, 1)
    }

    func testOlderPaidRequestCannotSwitchMethodAfterGuardIsReplaced() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let txid = String(repeating: "ab", count: 32)
        let remoteProof = try paymentProofRecord(endpoint: endpoint, kind: .onchain, data: txid)
        let paidRecord = try paymentRequestRecord(
            endpoints: [endpoint, PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue],
            paymentProofs: [remoteProof],
            state: .proofSubmitted
        )
        let request = try XCTUnwrap(PaykitPaymentRequest(
            record: paymentRequestRecord(endpoints: [endpoint, PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue]),
            now: Date()
        ))
        let attemptStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptStore)
        let id = try await attempts.admit(
            walletId: "node-0",
            requestId: request.id,
            orderId: nil,
            address: onchainAddress,
            amountSats: request.amount.atomic,
            isMaxAmount: false
        )
        try await attempts.record(.accepted(txid: txid), attemptId: id)
        try await attempts.acknowledgeLocalFollowup(txid: txid)
        _ = try await attempts.admit(walletId: "node-0", requestId: nil, orderId: nil, address: onchainAddress, amountSats: 1000, isMaxAmount: false)
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [paidRecord]),
            store: PaymentProofMemoryStore(),
            attemptService: attempts
        )
        do {
            try await service.prepare(
                request: request,
                paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning
            )
            XCTFail("Older paid request bypassed existing SDK record")
        } catch let error as PaykitPaymentRequestError {
            XCTAssertEqual(error, .operationInProgress)
        }
        XCTAssertEqual(attemptStore.snapshot().count, 1)
    }

    func testUndecodableProofStoreIsPreservedAndBlocksDispatch() async throws {
        guard Env.isUnitTest else { throw XCTSkip("Requires isolated unit-test Keychain namespace") }
        let key = KeychainEntryType.paykitPendingPaymentProofs
        let original = try Keychain.load(key: key)
        defer {
            if let original {
                try? Keychain.upsert(key: key, data: original)
            } else {
                try? Keychain.delete(key: key)
            }
        }
        let corrupt = Data("{broken proof state".utf8)
        try Keychain.upsert(key: key, data: corrupt)
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
        let service = PaykitPaymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]),
            store: PaykitPaymentProofStore(),
            attemptService: attempts,
            logInfo: { _ in },
            logWarning: { _ in }
        )
        do { _ = try await PaykitPaymentProofStore().load(); XCTFail("Corrupt proofs decoded as empty") } catch {}
        do {
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
            XCTFail("Corrupt proof state allowed preparation")
        } catch {}
        let node = AttemptNodeMock(result: .accepted(txid: String(repeating: "ab", count: 32)))
        do {
            _ = try await attempts.send(
                using: node,
                address: onchainAddress,
                amountSats: 1000,
                satsPerVbyte: 1,
                utxosToSpend: nil,
                isMaxAmount: false,
                requestId: request.id
            ) {
                try await service.markOnchainPaymentStarted(request, address: self.onchainAddress)
            }
            XCTFail("Corrupt proof state allowed dispatch")
        } catch {}
        XCTAssertEqual(node.calls, 0)
        XCTAssertEqual(try Keychain.load(key: key), corrupt)
    }

    func testLegacyOnchainTxidWithoutAcceptanceEvidenceIsNotSubmitted() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let legacyProof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: txid,
            proofData: txid,
            onchainAddress: onchainAddress,
            onchainAmountSats: request.amount.atomic,
            onchainMatchingTransactionIdsBeforeAttempt: []
        )
        let store = PaymentProofMemoryStore()
        await store.seed([legacyProof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        await service.reconcile()

        let submissionCount = await sdk.submissionCount()
        let storedProofs = await store.snapshot()
        XCTAssertEqual(submissionCount, 0)
        XCTAssertEqual(storedProofs, [legacyProof])
        let completedKinds = await service.completedRequestProofKindsAwaitingSubmission(identity: identity)
        XCTAssertTrue(completedKinds.isEmpty)
    }

    func testPendingOnchainAttemptBlocksLightningMethodSwitch() async throws {
        let onchainEndpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let lightningEndpoint = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
        let record = try paymentRequestRecord(endpoints: [onchainEndpoint, lightningEndpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]),
            store: PaymentProofMemoryStore(),
            attemptService: attempts
        )

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: onchainEndpoint, kind: .onchain)
        _ = try await attempts.admit(
            walletId: "node-0", requestId: request.id, orderId: nil,
            address: onchainAddress, amountSats: request.amount.atomic, isMaxAmount: false
        )
        do {
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: lightningEndpoint, kind: .lightning)
            XCTFail("Lightning method switch bypassed the on-chain attempt")
        } catch let error as PaykitPaymentRequestError {
            XCTAssertEqual(error, .operationInProgress)
        }
    }

    func testAttemptReadFailureBlocksShopPreparation() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let attemptStore = MemoryAttemptStore()
        attemptStore.failLoad = true
        let proofStore = PaymentProofMemoryStore()
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]),
            store: proofStore,
            attemptService: OnchainSendAttemptService(store: attemptStore)
        )

        do {
            try await service.prepare(
                request: request,
                paymentAppId: "bitkit", paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning
            )
            XCTFail("Shop preparation continued after an attempt-store read failure")
        } catch {}
        let proofs = await proofStore.snapshot()
        XCTAssertTrue(proofs.isEmpty)
    }

    func testForeignWalletOnchainProofStaysInertAndBlocksDuplicatePayment() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let proof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: nil,
            proofData: nil,
            onchainAddress: onchainAddress,
            onchainAmountSats: request.amount.atomic,
            onchainWalletId: "trezor:android",
            onchainMatchingTransactionIdsBeforeAttempt: []
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        await service.reconcile()
        await service.completeOnchainPayment(
            request,
            txid: String(repeating: "cd", count: 32),
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint
        )
        await service.failOnchainPayment(request)

        do {
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
            XCTFail("A foreign-wallet proof must keep duplicate-payment protection")
        } catch let error as PaykitPaymentRequestError {
            XCTAssertEqual(error, .operationInProgress)
        }

        let submissionCount = await sdk.submissionCount()
        let storedProofs = await store.snapshot()
        let inFlightRequestIds = await service.inFlightRequestIds(identity: identity)
        XCTAssertEqual(submissionCount, 0)
        XCTAssertEqual(storedProofs, [proof])
        XCTAssertEqual(inFlightRequestIds, [request.id])
    }

    func testForeignWalletOnchainProofClearsAfterMatchingRemoteSettlement() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let requestRecord = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: requestRecord, now: Date()))
        let transactionId = String(repeating: "ab", count: 32)
        let remoteProof = try paymentProofRecord(endpoint: endpoint, kind: .onchain, data: transactionId)
        let settledRecord = try paymentRequestRecord(
            endpoints: [endpoint],
            paymentProofs: [remoteProof],
            state: .proofSubmitted
        )
        let proof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: nil,
            proofData: nil,
            onchainAddress: onchainAddress,
            onchainAmountSats: request.amount.atomic,
            onchainWalletId: "trezor:android",
            onchainMatchingTransactionIdsBeforeAttempt: []
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [settledRecord])
        let service = paymentProofService(sdk: sdk, store: store)

        await service.reconcile()

        let storedProofs = await store.snapshot()
        let inFlightRequestIds = await service.inFlightRequestIds(identity: identity)
        let submissionCount = await sdk.submissionCount()
        XCTAssertTrue(storedProofs.isEmpty)
        XCTAssertTrue(inFlightRequestIds.isEmpty)
        XCTAssertEqual(submissionCount, 0)
    }

    func testForeignWalletCompletedProofRequiresMatchingRemoteTransaction() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let requestRecord = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: requestRecord, now: Date()))
        let localTransactionId = String(repeating: "ab", count: 32)
        let remoteProof = try paymentProofRecord(
            endpoint: endpoint,
            kind: .onchain,
            data: String(repeating: "cd", count: 32)
        )
        let settledRecord = try paymentRequestRecord(
            endpoints: [endpoint],
            paymentProofs: [remoteProof],
            state: .proofSubmitted
        )
        let proof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: localTransactionId,
            proofData: localTransactionId,
            onchainWalletId: "trezor:android"
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [settledRecord]),
            store: store
        )

        await service.reconcile()

        let storedProofs = await store.snapshot()
        XCTAssertEqual(storedProofs, [proof])
    }

    func testAHardwareProofMovesToItsWalletsNewId() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let request = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(endpoints: [endpoint]), now: Date()))
        let txid = String(repeating: "ab", count: 32)
        func proof(walletId: String) -> PendingPaykitPaymentProof {
            PendingPaykitPaymentProof(
                identity: identity,
                requestId: request.id,
                paymentAppId: "bitkit",
                paymentEndpointIdentifier: endpoint,
                kind: .onchain,
                paymentStarted: true,
                paymentIdentifier: txid,
                proofData: nil,
                onchainWalletId: walletId
            )
        }
        let store = PaymentProofMemoryStore()
        await store.seed([proof(walletId: "jade:older"), proof(walletId: "trezor:other")])
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: []), store: store)

        let before = await service.hardwareWalletIds()
        try await service.moveHardwareProofs(fromWalletId: "jade:older", toWalletId: "jade:current")

        XCTAssertEqual(before, ["jade:older", "trezor:other"])
        let stored = await store.snapshot()
        XCTAssertEqual(stored.map(\.onchainWalletId), ["jade:current", "trezor:other"])
    }

    func testForeignWalletRecurringProofRequiresExactRemoteBillingPeriod() async throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00.123456789Z",
            anchor: "2027-01-01T08:00:00.123456789Z",
            endsAt: nil
        )
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let exactPeriod = BillingPeriod(
            startsAt: "2027-01-01T08:00:00.123456789Z",
            endsAt: "2027-02-01T08:00:00.123456789Z"
        )
        let remoteProof = try paymentProofRecord(
            endpoint: endpoint,
            kind: .onchain,
            data: String(repeating: "ab", count: 32),
            billingPeriod: exactPeriod
        )
        let record = try paymentRequestRecord(
            endpoints: [endpoint],
            paymentProofs: [remoteProof],
            state: .activeRecurring,
            recurrence: recurrence
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let request = try XCTUnwrap(subscription.requests(through: date, acceptedAt: PaykitPreciseInstant(date: date)).first)
        let proof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            billingPeriod: request.billingPeriod,
            paymentStarted: true,
            paymentIdentifier: nil,
            proofData: nil,
            onchainWalletId: "trezor:android"
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

        await service.reconcile()

        let storedProofs = await store.snapshot()
        XCTAssertTrue(storedProofs.isEmpty)
    }

    func testConcurrentForeignWalletReplacementSurvivesRemoteSettlementCleanup() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let requestRecord = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: requestRecord, now: Date()))
        let remoteProof = try paymentProofRecord(
            endpoint: endpoint,
            kind: .onchain,
            data: String(repeating: "ab", count: 32)
        )
        let settledRecord = try paymentRequestRecord(
            endpoints: [endpoint],
            paymentProofs: [remoteProof],
            state: .proofSubmitted
        )
        let originalProof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: nil,
            proofData: nil,
            onchainWalletId: "trezor:android"
        )
        let replacementProof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: nil,
            proofData: nil,
            onchainWalletId: "trezor:replacement"
        )
        let store = PaymentProofMemoryStore()
        await store.seed([originalProof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [settledRecord])
        await sdk.suspendPaymentRequestFetch()
        let service = paymentProofService(sdk: sdk, store: store)

        let reconciliation = Task { await service.reconcile() }
        await sdk.waitForPaymentRequestFetchStart()
        await store.seed([replacementProof])
        await sdk.resumePaymentRequestFetch()
        await reconciliation.value

        let storedProofs = await store.snapshot()
        XCTAssertEqual(storedProofs, [replacementProof])
    }

    func testForeignWalletCompletedProofIsRetainedWithoutSubmission() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let txid = String(repeating: "ab", count: 32)
        let proof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: txid,
            proofData: txid,
            onchainAddress: onchainAddress,
            onchainAmountSats: request.amount.atomic,
            onchainWalletId: "trezor:android",
            onchainMatchingTransactionIdsBeforeAttempt: []
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        await service.reconcile()

        let submissionCount = await sdk.submissionCount()
        let storedProofs = await store.snapshot()
        let completedProofKinds = await service.completedRequestProofKindsAwaitingSubmission(identity: identity)
        XCTAssertEqual(submissionCount, 0)
        XCTAssertEqual(storedProofs, [proof])
        XCTAssertTrue(completedProofKinds.isEmpty)
    }

    func testForeignWalletUnstartedProofSurvivesCancellationCleanup() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint], state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.paymentDueOnAcceptance(at: now))
        let proof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            billingPeriod: request.billingPeriod,
            paymentStarted: false,
            paymentIdentifier: nil,
            proofData: nil,
            onchainWalletId: "trezor:android"
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let service = paymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]),
            store: store
        )

        await service.cancelPreparation(request)
        let protectedRequestIds = try await service.protectedRequestIdsForSubscriptionCancellation(
            identity: identity,
            subscriptionId: subscription.id
        )

        let storedProofs = await store.snapshot()
        XCTAssertTrue(protectedRequestIds.isEmpty)
        XCTAssertEqual(storedProofs, [proof])
    }

    func testLocalSubmissionCleanupRetainsForeignWalletProofForSameRequest() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let foreignProof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            kind: .onchain,
            paymentStarted: false,
            paymentIdentifier: nil,
            proofData: nil,
            onchainWalletId: "trezor:android"
        )
        let foreignProofRetained = expectation(description: "Foreign-wallet proof retained after local submission")
        let store = PaymentProofMemoryStore { proofs in
            if proofs == [foreignProof] {
                foreignProofRetained.fulfill()
            }
        }
        await store.seed([foreignProof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        try await recordAcceptedAttempt(service: service, request: request, txid: String(repeating: "ab", count: 32))
        await service.completeOnchainPayment(
            request,
            txid: String(repeating: "ab", count: 32),
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint
        )
        await sdk.waitForSubmissionStart()
        await fulfillment(of: [foreignProofRetained], timeout: 1)

        let storedProofs = await store.snapshot()
        XCTAssertEqual(storedProofs, [foreignProof])
    }

    func testReconcileContinuesAfterOnchainLookupFailure() async throws {
        let onchainEndpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let lightningEndpoint = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
        let onchainRecord = try paymentRequestRecord(
            endpoints: [onchainEndpoint],
            paymentRequestId: "550e8400-e29b-41d4-a716-446655440001"
        )
        let lightningRecord = try paymentRequestRecord(
            endpoints: [lightningEndpoint],
            paymentRequestId: "550e8400-e29b-41d4-a716-446655440002"
        )
        let onchainRequest = try XCTUnwrap(PaykitPaymentRequest(record: onchainRecord, now: Date()))
        let lightningRequest = try XCTUnwrap(PaykitPaymentRequest(record: lightningRecord, now: Date()))
        let onchainProof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: onchainRequest.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: onchainEndpoint,
            kind: .onchain,
            paymentStarted: true,
            paymentIdentifier: nil,
            proofData: nil,
            onchainAddress: onchainAddress,
            onchainAmountSats: onchainRequest.amount.atomic,
            onchainMatchingTransactionIdsBeforeAttempt: []
        )
        let lightningProof = PendingPaykitPaymentProof(
            identity: identity,
            requestId: lightningRequest.id,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: lightningEndpoint,
            kind: .lightning,
            paymentStarted: true,
            paymentIdentifier: paymentHash,
            proofData: nil
        )
        let proofRemoved = expectation(description: "Local proof removed after durable submission")
        let store = PaymentProofMemoryStore { proofs in
            if proofs.allSatisfy({ $0.kind == .onchain }) {
                proofRemoved.fulfill()
            }
        }
        await store.seed([onchainProof, lightningProof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [onchainRecord, lightningRecord])
        let service = paymentProofService(
            sdk: sdk,
            store: store,
            lightningStatus: .succeeded(preimage: preimage)
        )

        await service.reconcile()
        await sdk.waitForDelivery(count: 1)
        await fulfillment(of: [proofRemoved], timeout: 1)

        let submissionCount = await sdk.submissionCount()
        let submittedEndpoint = await sdk.lastSubmission()?.paymentEndpointIdentifier
        let remainingProofs = await store.snapshot()
        XCTAssertEqual(submissionCount, 1)
        XCTAssertEqual(submittedEndpoint, lightningEndpoint)
        XCTAssertEqual(remainingProofs, [onchainProof])
    }

    func testInitialQueuedExpiryRollsBackProofBeforeReleasingAttempt() async throws {
        for failCleanup in [false, true] {
            let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
            let record = try paymentRequestRecord(endpoints: [endpoint])
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let store = PaymentProofMemoryStore()
            let attemptsStore = MemoryAttemptStore()
            let attempts = OnchainSendAttemptService(store: attemptsStore)
            let sender = PreparedAttemptNodeMock()
            sender.amount = request.amount.atomic
            let service = paymentProofService(
                sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store, attemptService: attempts
            )
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
            let deadline = Date(timeIntervalSince1970: 1_800_000_000)
            sender.deadlineClock = { deadline.addingTimeInterval(-1) }
            sender.onNativeQueueDispatch = { sender.deadlineClock = { deadline.addingTimeInterval(1) } }
            do {
                _ = try await attempts.send(
                    using: sender, address: onchainAddress, amountSats: request.amount.atomic,
                    satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                    requestId: request.id, paymentIdentity: identity,
                    paymentDeadline: PaykitPreciseInstant(date: deadline),
                    beforeBroadcastAttempt: {
                        try await service.markOnchainPaymentStarted(request, address: self.onchainAddress, paymentIdentity: self.identity)
                        if failCleanup {
                            await store.failNextSave()
                        }
                    },
                    onPreDispatchFailure: { _ in
                        XCTAssertEqual(attemptsStore.snapshot().first?.requestId, request.id)
                        guard await service.failOnchainPayment(request, paymentIdentity: self.identity) else {
                            throw OnchainSendAttemptError.preDispatchCleanupFailed
                        }
                    }
                )
                XCTFail("Definitely unsent expiry must not become Unknown")
            } catch OnchainSendAttemptError.preDispatch {
                XCTAssertFalse(failCleanup)
            } catch OnchainSendAttemptError.unresolved {
                XCTAssertTrue(failCleanup)
            }
            let proofs = await store.snapshot()
            XCTAssertEqual(sender.broadcasts, 0)
            XCTAssertEqual(proofs.isEmpty, !failCleanup)
            XCTAssertEqual(attemptsStore.snapshot().isEmpty, !failCleanup)
            let restarted = OnchainSendAttemptService(store: attemptsStore)
            let stillBlocked = try await restarted.hasAttempt(for: request.id)
            XCTAssertEqual(stillBlocked, failCleanup)
        }
    }

    func testAuthorizationRollbackFailureKeepsMatchingAttemptWithoutBroadcast() async throws {
        // Refused up front, or at the recheck right before the broadcast, after the allowance attempt is marked sending.
        for refusedAtRecheck in [false, true] {
            var authorizations = 0
            let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
            let record = try paymentRequestRecord(endpoints: [endpoint])
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let store = PaymentProofMemoryStore()
            let attemptsStore = MemoryAttemptStore()
            let attempts = OnchainSendAttemptService(store: attemptsStore)
            let sender = PreparedAttemptNodeMock()
            sender.amount = request.amount.atomic
            let service = paymentProofService(
                sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store, attemptService: attempts
            )
            try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
            do {
                _ = try await SendConfirmationView.sendOnchainPayment(
                    request: request,
                    prepareBroadcast: { request in
                        try await service.markOnchainPaymentStarted(request, address: self.onchainAddress, paymentIdentity: self.identity)
                    },
                    authorize: { _ in
                        authorizations += 1
                        if refusedAtRecheck, authorizations == 1 {
                            return
                        }
                        await store.failNextSave()
                        throw CancellationError()
                    },
                    onAuthorizationFailure: { _ in
                        guard await service.failOnchainPayment(request, paymentIdentity: self.identity) else {
                            throw OnchainSendAttemptError.preDispatchCleanupFailed
                        }
                    },
                    onAuthorized: { _ in },
                    send: { beforeBroadcast in
                        try await attempts.send(
                            using: sender, address: self.onchainAddress, amountSats: request.amount.atomic,
                            satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                            requestId: request.id, paymentIdentity: self.identity, beforeBroadcastAttempt: beforeBroadcast
                        )
                    }
                )
                XCTFail("Cancelled authorization completed")
            } catch {}
            let proofs = await store.snapshot()
            XCTAssertEqual(proofs.first?.paymentStarted, true)
            XCTAssertNil(proofs.first?.paymentIdentifier)
            XCTAssertEqual(attemptsStore.snapshot().first?.requestId, request.id,
                           "Failed proof rollback must keep its matching recovery guard")
            XCTAssertEqual(sender.broadcasts, 0, "\(refusedAtRecheck)")
            let rolledBack = await service.failOnchainPayment(request, paymentIdentity: identity)
            XCTAssertTrue(rolledBack, "A later successful cleanup must remove the retained proof")
            let remainingProofs = await store.snapshot()
            XCTAssertTrue(remainingProofs.isEmpty)
        }
    }

    func testDefiniteOnchainFailureClearsStartedProof() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let service = paymentProofService(sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await service.failOnchainPayment(request)

        let storedProofs = await store.snapshot()
        XCTAssertTrue(storedProofs.isEmpty)
    }

    func testOnchainFailureClearsStartedProofWithoutLiveIdentity() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await sdk.setIdentityAvailable(false)

        await service.failOnchainPayment(request)

        let storedProofs = await store.snapshot()
        XCTAssertTrue(storedProofs.isEmpty)
    }

    func testCancelPreparationClearsProofWithoutLiveIdentity() async throws {
        let endpoint = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .lightning)
        await sdk.setIdentityAvailable(false)

        await service.cancelPreparation(request)

        let storedProofs = await store.snapshot()
        XCTAssertTrue(storedProofs.isEmpty)
    }

    func testRecurringPaymentSubmitsExactBillingPeriod() async throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let acceptedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let request = try XCTUnwrap(
            subscription.requests(through: acceptedAt, acceptedAt: PaykitPreciseInstant(date: acceptedAt)).first
        )
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        try await service.associateLightningPayment(request, paymentHash: paymentHash)
        await service.completeLightningPayment(paymentHash: paymentHash, preimage: preimage)
        await sdk.waitForDelivery(count: 1)

        let submittedProof = await sdk.lastSubmission()
        let submission = try XCTUnwrap(submittedProof)
        XCTAssertEqual(submission.billingPeriod?.startsAt, "2027-01-01T08:00:00Z")
        XCTAssertEqual(submission.billingPeriod?.endsAt, "2027-02-01T08:00:00Z")
    }

    func testProofFromEarlierBillingPeriodDoesNotSuppressRecurringPayment() async throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let previousProof = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            data: String(repeating: "01", count: 32),
            billingPeriod: BillingPeriod(startsAt: "2027-01-01T08:00:00.000Z", endsAt: "2027-02-01T08:00:00.000Z")
        )
        let record = try paymentRequestRecord(
            paymentProofs: [previousProof],
            state: .activeRecurring,
            recurrence: recurrence
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-15T08:00:00Z"))
        let request = try XCTUnwrap(subscription.requests(through: date, acceptedAt: PaykitPreciseInstant(date: date)).last)
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        try await service.associateLightningPayment(request, paymentHash: paymentHash)
        await service.completeLightningPayment(paymentHash: paymentHash, preimage: preimage)
        await sdk.waitForDelivery(count: 1)

        let submissionCount = await sdk.submissionCount()
        let submission = await sdk.lastSubmission()
        XCTAssertEqual(submissionCount, 1)
        XCTAssertEqual(submission?.billingPeriod?.startsAt, "2027-02-01T08:00:00Z")
    }

    func testLightningRetryIsRejectedWhileEarlierPaymentIsUnresolved() async throws {
        let record = try paymentRequestRecord()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        try await service.associateLightningPayment(request, paymentHash: paymentHash)
        do {
            try await service.prepare(
                request: request,
                paymentAppId: "bitkit",
                paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning
            )
            XCTFail("Expected a second unresolved payment attempt to be rejected")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .operationInProgress)
        }

        let remainingProofs = await store.snapshot()
        XCTAssertEqual(remainingProofs.count, 1)
        XCTAssertEqual(remainingProofs.first?.paymentIdentifier, paymentHash)

        await service.failLightningPayment(paymentHash: paymentHash)
        try await service.prepare(
            request: request,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        let retryProofs = await store.snapshot()
        XCTAssertEqual(retryProofs.count, 1)
    }

    func testClearedStoreDoesNotRestoreCachedProofs() async throws {
        let firstRecord = try paymentRequestRecord()
        let firstRequest = try XCTUnwrap(PaykitPaymentRequest(record: firstRecord, now: Date()))
        let secondRequestId = "550e8400-e29b-41d4-a716-446655440001"
        let secondRecord = try paymentRequestRecord(paymentRequestId: secondRequestId)
        let secondRequest = try XCTUnwrap(PaykitPaymentRequest(record: secondRecord, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [firstRecord, secondRecord])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(
            request: firstRequest,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )
        await store.clear()
        try await service.prepare(
            request: secondRequest,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning
        )

        let remainingProofs = await store.snapshot()
        XCTAssertEqual(remainingProofs.count, 1)
        XCTAssertEqual(remainingProofs.first?.requestId.paymentRequestId, secondRequestId)
    }

    func testOnchainPaymentKeepsStartedProofWhenCompletionCannotBePersisted() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await store.failNextSave()
        try await recordAcceptedAttempt(service: service, request: request, txid: String(repeating: "ab", count: 32))
        await service.completeOnchainPayment(
            request,
            txid: String(repeating: "ab", count: 32),
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint
        )
        let submissionCount = await sdk.submissionCount()
        let remainingProofs = await store.snapshot()
        XCTAssertEqual(submissionCount, 0)
        XCTAssertEqual(remainingProofs.first?.paymentStarted, true)
        XCTAssertNil(remainingProofs.first?.proofData)
    }

    func testFailedOnchainProofPersistenceKeepsStartedMarker() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        let txid = String(repeating: "ab", count: 32)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await store.failNextSave()
        try await recordAcceptedAttempt(service: service, request: request, txid: String(repeating: "ab", count: 32))
        await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        let storedProofs = await store.snapshot()
        let proof = try XCTUnwrap(storedProofs.first)
        XCTAssertNil(proof.proofData)
        let submissionCount = await sdk.submissionCount()
        XCTAssertEqual(submissionCount, 0)
    }

    func testOnchainPaymentKeepsStartedProofWhenPreparedProofCannotBeLoaded() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [record])
        let service = paymentProofService(sdk: sdk, store: store)
        let txid = String(repeating: "ab", count: 32)

        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        try await service.markOnchainPaymentStarted(request, address: onchainAddress)
        await store.failNextLoad()
        try await recordAcceptedAttempt(service: service, request: request, txid: String(repeating: "ab", count: 32))
        await service.completeOnchainPayment(request, txid: txid, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint)
        let submissionCount = await sdk.submissionCount()
        let remainingProofs = await store.snapshot()
        XCTAssertEqual(submissionCount, 0)
        XCTAssertEqual(remainingProofs.first?.paymentStarted, true)
        XCTAssertNil(remainingProofs.first?.proofData)
    }

    func testReconcileWithoutPendingProofsSkipsSdk() async {
        let store = PaymentProofMemoryStore()
        let sdk = PaymentProofSdkMock(identity: identity, records: [])
        let service = paymentProofService(sdk: sdk, store: store)

        await service.reconcile()

        let identityStatusCallCount = await sdk.identityStatusCallCount()
        XCTAssertEqual(identityStatusCallCount, 0)
    }

    private var serviceAttempts: [ObjectIdentifier: OnchainSendAttemptService] = [:]

    private func recordAcceptedAttempt(service: PaykitPaymentProofService, request: PaykitPaymentRequest, txid: String) async throws {
        let attempts = try XCTUnwrap(serviceAttempts[ObjectIdentifier(service)])
        let id = try await attempts.admit(
            walletId: "node-0", requestId: request.id, orderId: nil,
            address: onchainAddress, amountSats: request.amount.atomic, isMaxAmount: false
        )
        try await attempts.record(.accepted(txid: txid), attemptId: id)
    }

    /// The current UTC month as a billing period, so a test's first period always holds now.
    private func currentMonth() -> (startsAt: String, endsAt: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let start = calendar.dateComponents([.year, .month], from: Date())
        let end = calendar.dateComponents([.year, .month], from: calendar.date(byAdding: .month, value: 1, to: calendar.date(from: start)!)!)
        let format = { (month: DateComponents) in String(format: "%04d-%02d-01T00:00:00.123456789Z", month.year!, month.month!) }
        return (format(start), format(end))
    }

    private func listContext(version: UInt64) -> PrivatePaykitPaymentContext {
        PrivatePaykitPaymentContext(paymentAppsByEndpoint: [:], paymentListVersion: version)
    }

    private func paymentProofService(
        sdk: PaymentProofSdkMock,
        store: PaymentProofMemoryStore,
        lightningStatus: PaykitLightningPaymentProofStatus = .unknown,
        hardwareLookup: any PaykitHardwareTransactionLookingUp = PaymentProofHardwareLookup(result: .failure(PaymentProofStoreMockError.load)),
        attemptService: OnchainSendAttemptService = OnchainSendAttemptService(store: MemoryAttemptStore()),
        hardwareFollowup: @escaping @Sendable (PendingPaykitPaymentProof, TransactionDetail?) async throws -> Void = { _, _ in }
    ) -> PaykitPaymentProofService {
        let service = PaykitPaymentProofService(
            sdk: sdk,
            store: store,
            lightningPaymentLookup: PaymentProofLightningLookup(status: lightningStatus),
            hardwareTransactionLookup: hardwareLookup,
            hardwareFollowup: hardwareFollowup,
            attemptService: attemptService,
            logInfo: { _ in },
            logWarning: { _ in }
        )
        serviceAttempts[ObjectIdentifier(service)] = attemptService
        return service
    }

    private var proofSizeCases: [(PaykitPaymentProofKind, String)] {
        [
            (.lightning, PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue),
            (.onchain, PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue),
        ]
    }

    /// A Payment Reference that makes the Payment Proof Event Message of `kind` exactly `1000 + extraBytes` bytes long.
    private func paymentReference(fillingProofOf kind: PaykitPaymentProofKind, endpoint: String, extraBytes: Int) throws -> String {
        let baseLength = try Paykit.paymentProofEventLen(
            localAppId: "bitkit",
            paymentReference: PaymentReference(text: "a"),
            submission: PaymentProofSubmission(
                billingPeriod: nil, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, allowanceId: nil,
                conversionQuoteId: nil, proof: PrivateJsonObject(text: PaykitPaymentProofSize.placeholderProof(for: kind))
            )
        )
        let referenceBytes = PaykitSdkService.maximumMessageBytes - (Int(baseLength) - 1) + extraBytes
        let wideCharacters = referenceBytes / 4
        return String(repeating: "💜", count: wideCharacters) + String(repeating: "a", count: referenceBytes - wideCharacters * 4)
    }

    private func paymentRequestRecord(
        endpoints: [String] = [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue],
        paymentProofs: [PaymentProofRecord] = [],
        paymentRequestId: String = "550e8400-e29b-41d4-a716-446655440000",
        state: PaymentRequestLifecycleState = .proposed,
        recurrence: PaymentRequestRecurrence? = nil,
        paymentReference: String = "invoice-123"
    ) throws -> PaymentRequestRecord {
        try PaymentRequestRecord(
            counterparty: counterparty,
            paymentRequestId: paymentRequestId,
            localRole: .payer,
            state: state,
            proposalStreamItemId: 1,
            proposalOutboundMessageId: nil,
            proposalOutboundStatus: nil,
            proposalEventId: "650e8400-e29b-41d4-a716-446655440000",
            proposalAppId: "bitkit",
            proposalRecordedAt: nil,
            payerAppId: nil,
            executionClaimAppId: nil,
            terms: PaymentRequestTerms(
                amount: PaymentRequestAmount(value: "0.00001", asset: "btc"),
                paymentReference: PaymentReference(text: paymentReference),
                proposalExpiresAt: nil,
                recurrence: recurrence,
                acceptedPaymentEndpointIdentifiers: endpoints,
                paymentEndpoints: nil,
                requiredAppId: "bitkit",
                conversion: nil,
                paymentDeadline: nil,
                metadata: PrivateJsonObject(text: "{}")
            ),
            acceptedEventId: nil,
            acceptedOutboundStatus: nil,
            acceptanceRecordedAt: nil,
            rejectedEventId: nil,
            rejectedOutboundStatus: nil,
            canceledEventId: nil,
            canceledOutboundStatus: nil,
            conversionQuotes: [],
            paymentProofs: paymentProofs,
            lastStreamItemId: 1,
            lastOutboundMessageId: nil,
            lastOutboundStatus: nil,
            lastEventAt: "2027-01-15T08:00:00Z",
            invalidReason: nil
        )
    }

    private func paymentProofRecord(
        endpoint: String,
        kind: PaykitPaymentProofKind,
        data: String,
        billingPeriod: BillingPeriod? = nil
    ) throws -> PaymentProofRecord {
        try PaymentProofRecord(
            eventId: "750e8400-e29b-41d4-a716-446655440000",
            outboundMessageId: nil,
            outboundStatus: nil,
            streamItemId: 2,
            paymentReference: PaymentReference(text: "invoice-123"),
            billingPeriod: billingPeriod,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            allowanceId: nil,
            conversionQuoteId: nil,
            proof: PrivateJsonObject(text: "{\"data\":\"\(data)\",\"type\":\"\(kind.rawValue)\"}"),
            recordedAt: "2027-01-15T08:01:00Z"
        )
    }

    private func proofValues(_ text: String) throws -> [String: String] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    }
}

private actor SuspendedShopActivityFollowup: OnchainSendLocalFollowupHandling {
    private let onFirstSave: @Sendable () -> Void
    private var saves = 0
    private var firstContinuation: CheckedContinuation<Void, Never>?

    init(onFirstSave: @escaping @Sendable () -> Void) {
        self.onFirstSave = onFirstSave
    }

    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        saves += 1
        if saves == 1 {
            await withCheckedContinuation { continuation in
                firstContinuation = continuation
                onFirstSave()
            }
        }
        return try await OnchainSendLocalFollowup().save(attempt)
    }

    func resumeFirstSave() {
        firstContinuation?.resume()
        firstContinuation = nil
    }

    func saveCount() -> Int {
        saves
    }
}

private struct FailingShopActivityFollowup: OnchainSendLocalFollowupHandling {
    func save(_: OnchainSendAttempt) async throws -> OnchainActivity {
        throw OnchainSendAttemptError.localFollowupNotSaved
    }
}

actor PaymentProofMemoryStore: PaykitPaymentProofStoring {
    private var proofs: [PendingPaykitPaymentProof] = []
    private var shouldFailNextLoad = false
    private var shouldFailNextSave = false
    private let onSave: @Sendable ([PendingPaykitPaymentProof]) -> Void
    private var pausedLoad: CheckedContinuation<Void, Never>?
    private var onPausedLoad: (@Sendable () -> Void)?

    init(onSave: @escaping @Sendable ([PendingPaykitPaymentProof]) -> Void = { _ in }) {
        self.onSave = onSave
    }

    func load() async throws -> [PendingPaykitPaymentProof] {
        if shouldFailNextLoad {
            shouldFailNextLoad = false
            throw PaymentProofStoreMockError.load
        }
        let snapshot = proofs
        if let onPausedLoad {
            self.onPausedLoad = nil
            await withCheckedContinuation { continuation in
                pausedLoad = continuation
                onPausedLoad()
            }
        }
        return snapshot
    }

    func pauseNextLoad(onCaptured: @escaping @Sendable () -> Void) {
        onPausedLoad = onCaptured
    }

    func resumePausedLoad() {
        pausedLoad?.resume()
        pausedLoad = nil
    }

    func save(_ proofs: [PendingPaykitPaymentProof]) throws {
        if shouldFailNextSave {
            shouldFailNextSave = false
            throw PaymentProofStoreMockError.save
        }
        self.proofs = proofs
        onSave(proofs)
    }

    func clear() {
        proofs = []
    }

    func failNextSave() {
        shouldFailNextSave = true
    }

    func failNextLoad() {
        shouldFailNextLoad = true
    }

    func snapshot() -> [PendingPaykitPaymentProof] {
        proofs
    }

    func seed(_ proofs: [PendingPaykitPaymentProof]) {
        self.proofs = proofs
    }
}

private struct PaymentProofLightningLookup: PaykitLightningPaymentProofLookingUp {
    let status: PaykitLightningPaymentProofStatus

    func status(paymentHash _: String) async -> PaykitLightningPaymentProofStatus {
        status
    }
}

actor PaymentProofHardwareLookup: PaykitHardwareTransactionLookingUp {
    struct Call: Equatable {
        let walletId: String
        let txid: String
    }

    let result: Result<TransactionDetail, Error>
    private var observed: [Call] = []

    init(result: Result<TransactionDetail, Error>) {
        self.result = result
    }

    nonisolated func hasWallet(walletId: String) -> Bool {
        walletId == "trezor:original-ios-wallet"
    }

    func transactionDetail(walletId: String, txid: String) throws -> TransactionDetail {
        observed.append(Call(walletId: walletId, txid: txid))
        return try result.get()
    }

    func calls() -> [Call] {
        observed
    }
}

actor PaymentProofSdkMock: PaykitPaymentProofSdkHandling {
    private var identity: String
    private var records: [PaymentRequestRecord]
    private var submissions: [PaymentProofSubmission] = []
    private var submissionPriorities: [PaykitSdkOperationLock.Priority] = []
    private var deliveryPriorities: [PaykitSdkOperationLock.Priority] = []
    private let onSubmission: @Sendable (Int) -> Void
    private var shouldFailSubmission = false
    private var privateMessageProcessCallCount = 0
    private var shouldFailDelivery = false
    private var deliveredCounterparties: [String] = []
    private var deliveryWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var shouldSuspendDelivery = false
    private var deliveryContinuation: CheckedContinuation<Void, Never>?
    private var identityStatusCalls = 0
    private var paymentRequestCalls = 0
    private var isIdentityAvailable = true
    private var shouldSuspendIdentityStatus = false
    private var onIdentityStatusStarted: (@Sendable () -> Void)?
    private var identityStatusContinuations: [CheckedContinuation<Void, Never>] = []
    private var shouldSuspendSubmission = false
    private var submissionContinuation: CheckedContinuation<Void, Never>?
    private var submissionStartContinuations: [CheckedContinuation<Void, Never>] = []
    private var shouldSuspendPaymentRequestFetch = false
    private var paymentRequestFetchStarted = false
    private var paymentRequestFetchContinuation: CheckedContinuation<Void, Never>?
    private var paymentRequestFetchStartContinuations: [CheckedContinuation<Void, Never>] = []

    init(identity: String, records: [PaymentRequestRecord], onSubmission: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.identity = identity
        self.records = records
        self.onSubmission = onSubmission
    }

    func identityStatus() async -> IdentityStatus? {
        identityStatusCalls += 1
        if shouldSuspendIdentityStatus {
            await withCheckedContinuation {
                identityStatusContinuations.append($0)
                onIdentityStatusStarted?()
            }
        }
        guard isIdentityAvailable else { return nil }
        return IdentityStatus(publicKey: identity, capability: .privateLinkCapable)
    }

    func readPaymentRequests(counterparty: String, expectedIdentity: String?) async -> PaymentRequestRead {
        let status = await identityStatus()
        guard status?.capability == .privateLinkCapable,
              expectedIdentity == nil || PubkyPublicKeyFormat.matches(status?.publicKey, expectedIdentity)
        else { return PaymentRequestRead(identityStatus: status, paymentRequests: []) }
        let records = await paymentRequests().filter { PubkyPublicKeyFormat.matches($0.counterparty, counterparty) }
        return PaymentRequestRead(identityStatus: status, paymentRequests: records)
    }

    func suspendIdentityStatus(onStarted: (@Sendable () -> Void)? = nil) {
        shouldSuspendIdentityStatus = true
        onIdentityStatusStarted = onStarted
    }

    func resumeIdentityStatus() {
        shouldSuspendIdentityStatus = false
        identityStatusContinuations.forEach { $0.resume() }
        identityStatusContinuations.removeAll()
    }

    func setIdentity(_ identity: String) {
        self.identity = identity
    }

    func setIdentityAvailable(_ isAvailable: Bool) {
        isIdentityAvailable = isAvailable
    }

    func paymentRequests() async -> [PaymentRequestRecord] {
        paymentRequestCalls += 1
        paymentRequestFetchStarted = true
        paymentRequestFetchStartContinuations.forEach { $0.resume() }
        paymentRequestFetchStartContinuations.removeAll()
        if shouldSuspendPaymentRequestFetch {
            await withCheckedContinuation { continuation in
                paymentRequestFetchContinuation = continuation
            }
        }
        return records
    }

    func suspendPaymentRequestFetch() {
        shouldSuspendPaymentRequestFetch = true
    }

    func waitForPaymentRequestFetchStart() async {
        guard !paymentRequestFetchStarted else { return }
        await withCheckedContinuation { continuation in
            paymentRequestFetchStartContinuations.append(continuation)
        }
    }

    func resumePaymentRequestFetch() {
        shouldSuspendPaymentRequestFetch = false
        paymentRequestFetchContinuation?.resume()
        paymentRequestFetchContinuation = nil
    }

    func processOutboundPrivateMessages(
        counterparty: String, priority: PaykitSdkOperationLock.Priority, expectedIdentity: String?
    ) async throws -> OutboundPrivateSendReport {
        guard PubkyPublicKeyFormat.matches(identity, expectedIdentity) else { throw PubkyServiceError.identityChanged }
        privateMessageProcessCallCount += 1
        deliveryPriorities.append(priority)
        deliveredCounterparties.append(counterparty)
        let completedWaiters = deliveryWaiters.filter { $0.0 <= privateMessageProcessCallCount }
        deliveryWaiters.removeAll { $0.0 <= privateMessageProcessCallCount }
        completedWaiters.forEach { $0.1.resume() }
        if shouldSuspendDelivery {
            await withCheckedContinuation { deliveryContinuation = $0 }
        }
        if shouldFailDelivery {
            throw PaymentProofSdkMockError.submission
        }
        return OutboundPrivateSendReport(attempted: [], sent: [], failed: [], reservationCleanupFailures: [], recoveryMarkerFailures: [])
    }

    func waitForDelivery(count: Int) async {
        guard privateMessageProcessCallCount < count else { return }
        await withCheckedContinuation { deliveryWaiters.append((count, $0)) }
    }

    func suspendDelivery() {
        shouldSuspendDelivery = true
    }

    func resumeDelivery() {
        shouldSuspendDelivery = false
        deliveryContinuation?.resume()
        deliveryContinuation = nil
    }

    func setDeliveryFailure(_ value: Bool) {
        shouldFailDelivery = value
    }

    func deliveryRecipients() -> [String] {
        deliveredCounterparties
    }

    func submitPaymentProof(
        counterparty: String,
        paymentRequestId: String,
        proof: PaymentProofSubmission,
        priority: PaykitSdkOperationLock.Priority
    ) async throws -> PaymentRequestRecord {
        submissions.append(proof)
        submissionPriorities.append(priority)
        onSubmission(submissions.count)
        submissionStartContinuations.forEach { $0.resume() }
        submissionStartContinuations.removeAll()
        if shouldSuspendSubmission, submissions.count == 1 {
            await withCheckedContinuation { continuation in
                submissionContinuation = continuation
            }
        }
        if shouldFailSubmission {
            throw PaymentProofSdkMockError.submission
        }

        guard let index = records.firstIndex(where: {
            $0.counterparty == counterparty &&
                $0.paymentRequestId == paymentRequestId
        }), let paymentReference = records[index].terms?.paymentReference else {
            throw PaymentProofSdkMockError.requestMissing
        }
        records[index].paymentProofs.append(PaymentProofRecord(
            eventId: UUID().uuidString,
            outboundMessageId: 1,
            outboundStatus: .pending,
            streamItemId: nil,
            paymentReference: paymentReference,
            billingPeriod: proof.billingPeriod,
            paymentAppId: proof.paymentAppId,
            paymentEndpointIdentifier: proof.paymentEndpointIdentifier,
            allowanceId: proof.allowanceId,
            conversionQuoteId: nil,
            proof: proof.proof,
            recordedAt: "2027-01-15T08:01:00Z"
        ))
        return records[index]
    }

    func setSubmissionFailure(_ value: Bool) {
        shouldFailSubmission = value
    }

    func suspendSubmission() {
        shouldSuspendSubmission = true
    }

    func resumeSubmission() {
        shouldSuspendSubmission = false
        submissionContinuation?.resume()
        submissionContinuation = nil
    }

    func waitForSubmissionStart() async {
        guard submissions.isEmpty else { return }
        await withCheckedContinuation { continuation in
            submissionStartContinuations.append(continuation)
        }
    }

    func priorities() -> (submission: [PaykitSdkOperationLock.Priority], delivery: [PaykitSdkOperationLock.Priority]) {
        (submissionPriorities, deliveryPriorities)
    }

    func submissionCount() -> Int {
        submissions.count
    }

    func lastSubmission() -> PaymentProofSubmission? {
        submissions.last
    }

    func processCallCount() -> Int {
        privateMessageProcessCallCount
    }

    func identityStatusCallCount() -> Int {
        identityStatusCalls
    }

    func paymentRequestCallCount() -> Int {
        paymentRequestCalls
    }
}

private enum PaymentProofSdkMockError: Error {
    case requestMissing
    case submission
}

private enum PaymentProofStoreMockError: Error {
    case load
    case save
}

private actor SuspendedProofSaveStore: PaykitPaymentProofStoring {
    private var proofs: [PendingPaykitPaymentProof]
    private var suspendNext = true
    private var saveWaiter: CheckedContinuation<Void, Never>?
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var suspended = false

    init(proofs: [PendingPaykitPaymentProof]) {
        self.proofs = proofs
    }

    func load() -> [PendingPaykitPaymentProof] {
        proofs
    }

    func save(_ proofs: [PendingPaykitPaymentProof]) async {
        if suspendNext {
            suspendNext = false
            suspended = true
            startedWaiter?.resume()
            startedWaiter = nil
            await withCheckedContinuation { saveWaiter = $0 }
        }
        self.proofs = proofs
    }

    func waitForSuspendedSave() async {
        if !suspended {
            await withCheckedContinuation { startedWaiter = $0 }
        }
    }

    func resumeSave() {
        saveWaiter?.resume(); saveWaiter = nil
    }
}

private actor SuspendedHardwareShopFollowup {
    private let onFirstSave: @Sendable () -> Void
    private var saves = 0
    private var continuation: CheckedContinuation<Void, Never>?

    init(onFirstSave: @escaping @Sendable () -> Void) {
        self.onFirstSave = onFirstSave
    }

    func save() async {
        saves += 1
        if saves == 1 {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                onFirstSave()
            }
        }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }

    func saveCount() -> Int {
        saves
    }
}

private final class ReleaseWalletMock: TestSendWallet, @unchecked Sendable {
    let releaseTxid = String(repeating: "77", count: 32)
    var currentWalletIndex = 0
    var sendingWallet: AnyObject? {
        nil
    }

    var neverReached = true
    /// A confirmed transaction that is none of the payment's spent one of its coins.
    var spender: OnchainSpender?
    var isGone = false
    var goneError: Error?
    var knownTxids: Set<String> = []
    lazy var result: OnchainSendOutcome = .accepted(txid: releaseTxid)
    var broadcastError: Error?
    var prepareError: Error?
    var prepared = 0
    var broadcasts = 0
    var releases = 0
    /// Runs while the release is at the network.
    var onBroadcast: (() async -> Void)?
    var status: OnchainBroadcastStatus = .unlisted

    var judgeError: Error?
    var canCancelWithRest = false
    var canCancelWithRestAfterSync = true
    /// Whether each question about the remaining coins came with a sync.
    var restSyncs: [Bool] = []

    func canCancelWithRemainingCoins(_: OnchainSendAttempt, syncsFirst: Bool) async throws -> Bool {
        restSyncs.append(syncsFirst)
        return canCancelWithRest && (!syncsFirst || canCancelWithRestAfterSync)
    }

    func prepareCancelWithRemainingCoins(_ attempt: OnchainSendAttempt) async throws -> Bitkit.PreparedOnchainSend {
        try await prepareCancel(attempt)
    }

    func candidatesNeverReachedNetwork(_: OnchainSendAttempt) async throws -> Bool {
        if let judgeError {
            throw judgeError
        }
        return neverReached
    }

    func broadcastStatus(txids: [String]) async throws -> OnchainBroadcastStatus {
        if txids.count == 1, let txid = txids.first, knownTxids.contains(txid) {
            return .accepted(txid: txid, feeSats: nil)
        }
        return status
    }

    func confirmedSpender(of _: [OnchainOutpoint], notIn _: Set<String>) async throws -> OnchainSpender? {
        spender
    }

    func isCoinGone(_: OnchainSendAttempt) async throws -> Bool {
        if let goneError {
            throw goneError
        }
        return isGone
    }

    func prepareCancel(_ attempt: OnchainSendAttempt) async throws -> Bitkit.PreparedOnchainSend {
        if let prepareError {
            throw prepareError
        }
        prepared += 1
        let fee = max(attempt.recoveryContext?.candidateFeeSats?.values.max() ?? 0, attempt.followupContext?.feeSats ?? 0) + 1
        return Bitkit.PreparedOnchainSend(
            txid: releaseTxid, inputs: attempt.recoveryContext?.inputs ?? [], recipientAmountSats: 500, miningFeeSats: fee,
            broadcast: { [self] in
                broadcasts += 1
                await onBroadcast?()
                if let broadcastError {
                    throw broadcastError
                }
                return result
            },
            release: { [self] in releases += 1 }
        )
    }
}

// MARK: - Spark exit funding

@MainActor
final class SparkExitFundingReleaseServiceTests: XCTestCase {
    private let fundingAddress = "bcrt1qexitfunding"

    private func exitRecord(_ phase: SparkExitRecord.Phase, fundingTxid: String? = nil) -> SparkExitRecord {
        SparkExitRecord(
            network: "regtest", createdAt: Date(), phase: phase, feeRateSatPerVbyte: 2, destination: "bcrt1qdestination",
            leafIds: ["leaf-1"],
            funding: [.init(index: 0, address: fundingAddress, pubkey: "02", txid: fundingTxid, vout: fundingTxid == nil ? nil : 0,
                            valueSats: fundingTxid == nil ? nil : 5000)],
            expectedSats: 1000
        )
    }

    /// A savings send to `address` with no known outcome, and the proof service over `exit`.
    private func unresolvedSavingsSend(
        to address: String, exit: SparkExitFundingRelease.Exit?
    ) async throws -> (PaykitPaymentProofService, MemoryAttemptStore, OnchainSendAttempt) {
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.result = .unknown(txid: sender.txid)
        _ = try await attempts.send(using: sender, address: address, amountSats: sender.amount, satsPerVbyte: 2,
                                    utxosToSpend: nil, isMaxAmount: false)
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        let service = PaykitPaymentProofService(
            sdk: PaymentProofSdkMock(identity: "pubky\(String(repeating: "z", count: 52))", records: []),
            store: PaymentProofMemoryStore(),
            lightningPaymentLookup: PaymentProofLightningLookup(status: .unknown),
            hardwareTransactionLookup: PaymentProofHardwareLookup(result: .failure(PaymentProofStoreMockError.load)),
            hardwareFollowup: { _, _ in },
            attemptService: attempts,
            sparkExit: { _ in exit },
            logInfo: { _ in },
            logWarning: { _ in }
        )
        return (service, attemptsStore, attempt)
    }

    private func context(_ attempt: OnchainSendAttempt) -> OnchainSendPendingContext {
        .init(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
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
            let hasEnded = try await service.onchainRequestHasEnded(attempt)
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
            let hasEnded = try await service.onchainRequestHasEnded(attempt)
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
        let hasEnded = try await service.onchainRequestHasEnded(approved)
        XCTAssertFalse(hasEnded)

        var sweptBack = exitRecord(.failed(reason: "cancelled"))
        sweptBack.leftover = [.init(txid: sent, vout: 0, valueSats: 5000)]
        let (leftoverService, leftoverAttempts, leftoverAttempt) = try await unresolvedSavingsSend(
            to: fundingAddress, exit: .init(record: sweptBack, earlier: [])
        )
        let approvedLeftover = try await OnchainSendAttemptService(store: leftoverAttempts).approveRelease(leftoverAttempt)
        let leftoverHasEnded = try await leftoverService.onchainRequestHasEnded(approvedLeftover)
        XCTAssertFalse(leftoverHasEnded, "It landed as leftover")
    }

    func testApprovedReleaseOfExitFundingStaysOwnedAfterTheExitIsGone() async throws {
        let (service, attempts, attempt) = try await unresolvedSavingsSend(
            to: fundingAddress, exit: .init(record: nil, earlier: [])
        )
        let approved = try await OnchainSendAttemptService(store: attempts).approveRelease(attempt)
        let isExitFunding = await service.isSparkExitFunding(approved)
        XCTAssertTrue(isExitFunding, "Send Pending must finish the release, never retry it")
        let hasEnded = try await service.onchainRequestHasEnded(approved)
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
        let hasEnded = try await service.onchainRequestHasEnded(attempt)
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
