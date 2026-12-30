@testable import Bitkit
import BitkitCore
import Combine
import LDKNode
import enum Paykit.PaymentOutcome
import XCTest

final class OnchainSendAttemptServiceTests: XCTestCase {
    private let walletId = "node-0"
    private let txid = String(repeating: "ab", count: 32)

    func testBlockedNewRequestRoutesToOriginalPayment() async throws {
        let store = MemoryAttemptStore()
        let retained = OnchainSendAttempt(id: UUID(), walletId: walletId, requestId: nil, orderId: nil,
                                          address: "bcrt1qoriginal", amountSats: 1000, isMaxAmount: false,
                                          status: .unknown, txid: txid)
        try store.save([retained])
        let service = OnchainSendAttemptService(store: store)
        let route = await SendConfirmationView.onchainPendingRoute(using: service)
        guard case let .onchainPending(context) = route else {
            return XCTFail("A blocked new send must display the original payment")
        }
        XCTAssertEqual(context.attemptId, retained.id)
        XCTAssertEqual(context.walletId, retained.walletId)
        XCTAssertEqual(context.txid, retained.txid)
        XCTAssertEqual(store.snapshot(), [retained])
    }

    @MainActor
    func testBlockedRequestReleasesOnlyItsUnsentReservation() async throws {
        let store = MemoryAttemptStore()
        let original = OnchainSendAttempt(id: UUID(), walletId: walletId, requestId: nil, orderId: nil,
                                          address: "original", amountSats: 1000, isMaxAmount: false, status: .unknown, txid: txid)
        try store.save([original])
        let service = OnchainSendAttemptService(store: store)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        do {
            _ = try await service.send(using: node, address: "new", amountSats: 2000, satsPerVbyte: 1,
                                       utxosToSpend: nil, isMaxAmount: false,
                                       beforeBroadcastAttempt: { XCTFail("A blocked send must not reach authorization") })
            XCTFail("An unresolved attempt must still block the send")
        } catch let error as OnchainSendAttemptError {
            guard case let .blocked(blocker) = error else { return XCTFail("The original payment must block the send") }
            XCTAssertEqual(blocker?.id, original.id)
        }
        XCTAssertEqual(node.calls, 0)
        XCTAssertEqual(store.snapshot(), [original])
        let route = await SendConfirmationView.onchainPendingRoute(using: service)
        guard case let .onchainPending(context) = route else {
            return XCTFail("Keep the original payment recovery route")
        }
        XCTAssertEqual(context.attemptId, original.id)
        store.failLoad = true
        do {
            _ = try await service.send(using: node, address: "new", amountSats: 2000, satsPerVbyte: 1,
                                       utxosToSpend: nil, isMaxAmount: false)
            XCTFail("Unreadable storage must retain the guard")
        } catch let error as OnchainSendAttemptError {
            guard case .unresolved = error else { return XCTFail("Unreadable admission must stay uncertain") }
        }
        XCTAssertEqual(node.calls, 0)
        XCTAssertEqual(store.snapshot(), [original])
    }

    func testBackupDefersUnsignedOrdinaryAndTransferAdmissions() async throws {
        let wallet = OnchainSendAttemptBackup.Wallet(
            kind: "software", network: "regtest", binding: String(repeating: "12", count: 32), sourceIndex: "0"
        )
        for orderId in [nil, "original-order"] as [String?] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let id = try await service.admit(
                walletId: XCTUnwrap(wallet.originalWalletId), requestId: nil, orderId: orderId,
                address: "bcrt1qoriginal", amountSats: 1000, isMaxAmount: false,
                followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
                transferContext: orderId.map { _ in
                    .init(clientBalanceSats: 1000, txTotalSats: 1000, preTransferOnchainSats: 2000, originalOrderFeeSats: 0)
                }
            )
            do {
                _ = try await service.backupSnapshot(wallet: wallet)
                XCTFail("Unsigned preparation must defer the wallet snapshot")
            } catch {}
            XCTAssertEqual(store.snapshot().first?.id, id)
            XCTAssertEqual(store.snapshot().first?.blocksNewSend, true)
            XCTAssertEqual(store.snapshot().first?.canRetrySamePayment, false)
        }
    }

    func testBackupRetainsPreparedPendingReceiptForSamePaymentRecovery() async throws {
        let wallet = OnchainSendAttemptBackup.Wallet(
            kind: "software", network: "regtest", binding: String(repeating: "12", count: 32), sourceIndex: "0"
        )
        let store = MemoryAttemptStore()
        let original = try OnchainSendAttempt(
            id: UUID(), walletId: XCTUnwrap(wallet.originalWalletId), requestId: nil, orderId: nil,
            address: "bcrt1qoriginal", amountSats: 1000, isMaxAmount: false, status: .pending, txid: txid,
            followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [.init(txid: String(repeating: "cd", count: 32), vout: 0)],
                                   satsPerVbyte: 1, paymentIdentity: nil, candidateTxids: [txid])
        )
        try store.save([original])
        let service = OnchainSendAttemptService(store: store)
        let snapshot = try await service.backupSnapshot(wallet: wallet)
        let wire = try XCTUnwrap(snapshot)
        let restored = try wire.restored(wallet: wallet)
        XCTAssertEqual(restored.id, original.id)
        XCTAssertEqual(restored.walletId, original.walletId)
        XCTAssertEqual(restored.address, original.address)
        XCTAssertEqual(restored.amountSats, original.amountSats)
        XCTAssertEqual(restored.recoveryContext?.inputs, original.recoveryContext?.inputs)
        XCTAssertEqual(restored.recoveryContext?.candidateTxids, original.recoveryContext?.candidateTxids)
        XCTAssertTrue(restored.canRetrySamePayment)
    }

    func testRestoringTheBackupOfAPendingAttemptKeepsTheLocalAttempt() async throws {
        let wallet = OnchainSendAttemptBackup.Wallet(
            kind: "software", network: "regtest", binding: String(repeating: "12", count: 32), sourceIndex: "0"
        )
        let store = MemoryAttemptStore()
        var original = try OnchainSendAttempt(
            id: UUID(), walletId: XCTUnwrap(wallet.originalWalletId), requestId: nil, orderId: nil,
            address: "bcrt1qoriginal", amountSats: 1000, isMaxAmount: false, status: .unknown, txid: txid,
            followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [.init(txid: String(repeating: "cd", count: 32), vout: 0)],
                                   satsPerVbyte: 1, paymentIdentity: nil, candidateTxids: [txid])
        )
        try store.save([original])
        let service = OnchainSendAttemptService(store: store)
        let snapshot = try await service.backupSnapshot(wallet: wallet)
        let wire = try XCTUnwrap(snapshot)
        let restored = try wire.restored(wallet: wallet)
        XCTAssertNotNil(restored.followupContext?.backupCreatedAtMillis)
        // Local-only release state the backup never carries.
        original.releaseApproved = true
        original.releaseTxid = String(repeating: "77", count: 32)
        try store.save([original])
        let reopened = OnchainSendAttemptService(store: store)
        try await reopened.restoreBackup(restored)
        XCTAssertEqual(store.snapshot(), [original])
    }

    func testBackupOfAPaykitRequestAttemptKeepsItsRequestAndBillingPeriod() async throws {
        let wallet = OnchainSendAttemptBackup.Wallet(
            kind: "software", network: "regtest", binding: String(repeating: "12", count: 32), sourceIndex: "0"
        )
        let request = OnchainSendRequestID(paymentRequestId: "request", counterparty: "payee",
                                           billingPeriodStartsAt: Date(timeIntervalSince1970: 1_735_689_600.25))
        let attempt = try OnchainSendAttempt(
            id: UUID(), walletId: XCTUnwrap(wallet.originalWalletId), requestId: request, orderId: nil,
            address: "bcrt1qrequest", amountSats: 1000, isMaxAmount: false, status: .unknown, txid: txid,
            followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [.init(txid: String(repeating: "cd", count: 32), vout: 0)],
                                   satsPerVbyte: 1, paymentIdentity: "payer", candidateTxids: [txid])
        )
        let store = MemoryAttemptStore()
        try store.save([attempt])
        let snapshot = try await OnchainSendAttemptService(store: store).backupSnapshot(wallet: wallet)
        let wire = try XCTUnwrap(snapshot)
        XCTAssertEqual(wire.requestId?.billingPeriodStartsAt, "2025-01-01T00:00:00.250Z")
        let restored = try wire.restored(wallet: wallet)
        XCTAssertEqual(restored.requestId, request)
        XCTAssertEqual(restored.recoveryContext?.paymentIdentity, "payer")
        XCTAssertFalse(restored.canRetrySamePayment, "A request's send is only released, never paid again")
        XCTAssertEqual(BackupTimestamp.date("2025-01-01T00:00:00Z"), Date(timeIntervalSince1970: 1_735_689_600))
        XCTAssertNil(BackupTimestamp.date("2025-01-01T00:00:00.Z"))
    }

    func testAnInterruptedPaykitRequestSendIsReleasedNotRetried() async {
        // A v0.1 request's send prepared before an upgrade: nothing can pay the request now, so Send Pending offers its release.
        let request = OnchainSendRequestID(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil)
        let interrupted = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: request, orderId: nil,
            address: "bcrt1qrequest", amountSats: 1000, isMaxAmount: false, status: .pending, txid: txid,
            followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [.init(txid: String(repeating: "cd", count: 32), vout: 0)],
                                   satsPerVbyte: 1, paymentIdentity: "payer", candidateTxids: [txid])
        )
        XCTAssertTrue(interrupted.canBeAbandoned)
        XCTAssertFalse(interrupted.canRetrySamePayment)
        let release = OnchainFundingReleaseService(attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()))
        let hasEnded = await release.fundingHasEnded(interrupted)
        XCTAssertTrue(hasEnded)
    }

    @MainActor
    func testAcceptedPaykitRequestPaymentResolvesFromSendPending() async throws {
        let store = MemoryAttemptStore()
        let request = OnchainSendRequestID(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil)
        let accepted = OnchainSendAttempt(
            id: UUID(), walletId: walletId, requestId: request, orderId: nil,
            address: "bcrt1qrequest", amountSats: 1000, isMaxAmount: false, status: .accepted, txid: txid,
            followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [.init(txid: String(repeating: "cd", count: 32), vout: 0)],
                                   satsPerVbyte: 1, paymentIdentity: "payer", candidateTxids: [txid])
        )
        try store.save([accepted])
        // Its request can no longer be paid or proven, and the network already accepted it, so neither retry nor release fits.
        XCTAssertFalse(accepted.canBeAbandoned)
        XCTAssertFalse(accepted.canRetrySamePayment)
        let followup = SavingFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup)
        let blocking = try await service.unresolvedAttempt(walletId: walletId)
        XCTAssertEqual(blocking?.id, accepted.id, "Every send goes to Send Pending until the follow-up completes")
        let loaded = try await SendPendingScreen.loadOrdinaryPending(using: service, context: nil, walletId: walletId)
        XCTAssertEqual(loaded.attempt?.id, accepted.id)
        XCTAssertFalse(loaded.followupUnavailable)
        let resolution = try XCTUnwrap(loaded.resolution)
        XCTAssertEqual(resolution.attemptId, accepted.id)
        XCTAssertEqual(resolution.txid, txid)
        XCTAssertTrue(SendPendingScreen.matchesLocalResolution(resolution, attempt: loaded.attempt, context: nil, walletId: walletId))
        XCTAssertEqual(followup.saved.map(\.id), [accepted.id])
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
        let afterwards = try await service.unresolvedAttempt(walletId: walletId)
        XCTAssertNil(afterwards, "A new send is no longer sent to Send Pending")
    }

    func testAPaykitSavingsSendWhoseFollowupFailedIsSettledAtTheNextStartup() async throws {
        let store = MemoryAttemptStore()
        let request = OnchainSendRequestID(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil)
        let accepted = OnchainSendAttempt(
            id: UUID(), walletId: walletId, requestId: request, orderId: nil, address: "bcrt1qrequest", amountSats: 1000,
            isMaxAmount: false, status: .accepted, txid: txid,
            followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [.init(txid: String(repeating: "cd", count: 32), vout: 0)],
                                   satsPerVbyte: 1, paymentIdentity: "payer", candidateTxids: [txid])
        )
        try store.save([accepted])
        let failing = OnchainSendAttemptService(store: store, localFollowup: CapturingWinningFeeFollowup())
        do {
            try await failing.resumeAcceptedRequestSend(requestId: request, txid: txid, onlyIfIncomplete: true)
            XCTFail("The follow-up failed")
        } catch {}
        let held = try await failing.unresolvedAttempt(walletId: walletId)
        XCTAssertEqual(held?.id, accepted.id, "A failed follow-up holds the next send")

        let followup = SavingFollowup()
        let restarted = OnchainSendAttemptService(store: store, localFollowup: followup)
        let resolution = try await restarted.resolveAcceptedRequestSend(walletId: walletId)

        XCTAssertEqual(resolution?.attemptId, accepted.id)
        XCTAssertEqual(followup.saved.map(\.id), [accepted.id])
        let afterwards = try await restarted.unresolvedAttempt(walletId: walletId)
        XCTAssertNil(afterwards, "The next savings send goes ahead")
    }

    func testAnAcceptedV01RequestPaymentResolvesAtStartupWithoutSendPending() async throws {
        let store = MemoryAttemptStore()
        let accepted = OnchainSendAttempt(
            id: UUID(), walletId: walletId,
            requestId: OnchainSendRequestID(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil),
            orderId: nil, address: "bcrt1qrequest", amountSats: 1000, isMaxAmount: false, status: .accepted, txid: txid,
            followupContext: .init(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [.init(txid: String(repeating: "cd", count: 32), vout: 0)],
                                   satsPerVbyte: 1, paymentIdentity: "payer", candidateTxids: [txid])
        )
        try store.save([accepted])
        let followup = SavingFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup)
        let published = expectation(description: "An open Send Pending learns the outcome")
        let attemptId = accepted.id
        let subscription = OnchainSendAttemptService.localResolutionPublisher.sink {
            if $0.attemptId == attemptId {
                published.fulfill()
            }
        }
        defer { subscription.cancel() }
        let other = try await service.resolveAcceptedRequestSend(walletId: "node:other")
        XCTAssertNil(other, "Another wallet's startup leaves the attempt alone")

        let resolution = try await service.resolveAcceptedRequestSend(walletId: walletId)

        XCTAssertEqual(resolution?.attemptId, accepted.id)
        XCTAssertEqual(followup.saved.map(\.id), [accepted.id], "Its sent activity is saved")
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
        let blocking = try await service.unresolvedAttempt(walletId: walletId)
        XCTAssertNil(blocking, "A new send is no longer sent to Send Pending")
        await fulfillment(of: [published], timeout: 5)
        let again = try await service.resolveAcceptedRequestSend(walletId: walletId)
        XCTAssertNil(again, "The next startup saves nothing twice")
        XCTAssertEqual(followup.saved.count, 1)
    }

    func testAcceptedConfirmationStaysPendingUntilOriginalFollowupCompletes() async throws {
        let store = MemoryAttemptStore()
        let original = OnchainSendAttempt(id: UUID(), walletId: walletId, requestId: nil, orderId: nil,
                                          address: "bcrt1qoriginal", amountSats: 1000, isMaxAmount: false,
                                          status: .accepted, txid: txid)
        try store.save([original])
        let service = OnchainSendAttemptService(store: store)
        let route = await SendConfirmationView.acceptedOnchainRoute(txid: txid, localFollowupComplete: false, using: service)
        guard case let .onchainPending(context) = route else {
            return XCTFail("Accepted payment with incomplete local follow-up must stay Pending")
        }
        XCTAssertEqual(context.attemptId, original.id)
        XCTAssertEqual(context.walletId, original.walletId)
        XCTAssertEqual(context.txid, txid)
        XCTAssertEqual(store.snapshot(), [original])
        let completedRoute = await SendConfirmationView.acceptedOnchainRoute(txid: txid, localFollowupComplete: true, using: service)
        guard case let .success(paymentId, _) = completedRoute else {
            return XCTFail("Durably completed payment must show Sent")
        }
        XCTAssertEqual(paymentId, txid)
    }

    func testReleaseMustOutbidARetryCandidateAfterARestore() throws {
        let wallet = OnchainSendAttemptBackup.Wallet(
            kind: "software", network: "regtest", binding: String(repeating: "12", count: 32), sourceIndex: "0"
        )
        let retry = String(repeating: "ef", count: 32)
        let input = OnchainSendInput(txid: String(repeating: "cd", count: 32), vout: 0)
        // Original at 10 sat/vB and a retry of it at 30 sat/vB, both 141 vB: P2WPKH input, P2TR payee output, change.
        let live = try OnchainSendAttempt(
            id: UUID(), walletId: XCTUnwrap(wallet.originalWalletId), requestId: nil, orderId: nil,
            address: "bcrt1poriginal", amountSats: 10000, isMaxAmount: false, status: .unknown, txid: retry,
            followupContext: .init(feeSats: 1410, feeRate: 10, tags: [], contact: nil, createdAt: 123),
            recoveryContext: .init(inputs: [input], satsPerVbyte: 10, paymentIdentity: nil, candidateTxids: [txid, retry],
                                   candidateFeeRates: [txid: 10, retry: 30], candidateFeeSats: [txid: 1410, retry: 4230])
        )
        // The release's first try: 2 sat/vB over the retry, on a 129 vB tx (P2WPKH output to the wallet, change).
        let release = PreparedOnchainSendDispatch(
            txid: String(repeating: "77", count: 32), inputs: [input], recipientAmountSats: 1000, miningFeeSats: 32 * 129,
            broadcast: { _ in .accepted(txid: String(repeating: "77", count: 32)) }
        )
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(release, live))
        let restored = try OnchainSendAttemptBackup(live, wallet: wallet).restored(wallet: wallet)
        XCTAssertEqual(restored.recoveryContext?.candidateFeeSats?[retry], 4230, "The backup carries each candidate's fee")
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(release, restored),
                       "A release paying less than the 4230-sat retry outbids it once a restore drops the local fee evidence")
        // An older backup without the fees still bounds the retry from its rate.
        var olderBackup = restored
        olderBackup.recoveryContext?.candidateFeeSats = nil
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(release, olderBackup))
    }

    func testReleaseAddsWalletCoinsWhenTheOriginalCoinsFallShort() {
        func utxo(_ byte: String, _ value: UInt64) -> SpendableUtxo {
            SpendableUtxo(outpoint: OutPoint(txid: Txid(String(repeating: byte, count: 32)), vout: 0), valueSats: value)
        }
        let original = utxo("11", 1200)
        let small = utxo("22", 5000)
        let large = utxo("33", 90000)
        let medium = utxo("55", 20000)
        let unconfirmed = utxo("44", 500_000)
        let originalInput: Set = [OnchainSendInput(txid: String(repeating: "11", count: 32), vout: 0)]
        let confirmed = Set(["22", "33", "55"].map { String(repeating: $0, count: 32) })
        let sets = OnchainSendAttemptService.releaseInputSets(
            spendable: [small, original, unconfirmed, large, medium], original: originalInput, confirmedTxids: confirmed
        )
        // The original's own coin stays even unconfirmed; an unconfirmed extra coin is never added (BIP125 rule 2).
        XCTAssertEqual(sets.map { $0.map(\.valueSats) }, [[1200], [1200, 90000], [1200, 90000, 20000], [1200, 90000, 20000, 5000]])
        XCTAssertTrue(OnchainSendAttemptService.releaseInputSets(
            spendable: [small, large], original: originalInput, confirmedTxids: confirmed
        ).isEmpty, "A release without an original coin is never built")
    }

    func testReleaseMustSpendAnOriginalCoinAndOutbidEveryCandidate() async throws {
        let store = MemoryAttemptStore()
        let sender = PreparedAttemptNodeMock()
        sender.result = .unknown(txid: sender.txid)
        _ = try await OnchainSendAttemptService(store: store).send(
            using: sender, address: "bcrt1qrequest", amountSats: sender.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
            requestId: .init(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil), paymentIdentity: "payer"
        )
        let attempt = try XCTUnwrap(store.snapshot().first)
        let inputs = try XCTUnwrap(attempt.recoveryContext?.inputs)
        let candidateFee = try XCTUnwrap(attempt.recoveryContext?.candidateFeeSats?.values.max() ?? attempt.followupContext?.feeSats)
        func release(_ inputs: [OnchainSendInput], fee: UInt64) -> PreparedOnchainSendDispatch {
            .init(txid: String(repeating: "77", count: 32), inputs: inputs, recipientAmountSats: 500, miningFeeSats: fee,
                  broadcast: { _ in .accepted(txid: String(repeating: "77", count: 32)) })
        }
        XCTAssertTrue(OnchainSendAttemptService.releaseOutbids(release(inputs, fee: candidateFee + 1), attempt))
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(release(inputs, fee: candidateFee), attempt))
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(
            release([OnchainSendInput(txid: String(repeating: "99", count: 32), vout: 7)], fee: candidateFee + 1), attempt
        ))
    }

    func testOnlyASyncFinishedAfterTheRequestCountsAsFresh() {
        XCTAssertFalse(OnchainSendAttemptService.isOnchainSync(nil, after: 0))
        XCTAssertFalse(OnchainSendAttemptService.isOnchainSync(1_800_000_000, after: 1_800_000_000))
        XCTAssertTrue(OnchainSendAttemptService.isOnchainSync(1_800_000_001, after: 1_800_000_000))
        // The requested sync's own success counts even when it finished in the same second.
        XCTAssertTrue(OnchainSendAttemptService.isOnchainSync(1_800_000_000, after: 1_800_000_000, requestedSyncSucceeded: true))
    }

    func testAttemptChangesNotifyWalletBackup() throws {
        defer { try? Keychain.delete(key: .onchainSendAttempts) }
        var changes = 0
        let observation = OnchainSendAttemptStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { observation.cancel() }
        try OnchainSendAttemptStore().save([])
        XCTAssertEqual(changes, 1)
    }

    func testPublishedPreparedSendNativeEntryPointsRequireRunningNode() async throws {
        try await ServiceQueue.background(.ldk, wrapErrors: false) {
            let storage = FileManager.default.temporaryDirectory.appendingPathComponent("bi717-rc69-native-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: storage) }
            let builder = Builder()
            builder.setStorageDirPath(storageDirPath: storage.path)
            let node = try builder.build()
            let payment = node.onchainPayment()
            let address = try payment.newAddress()
            XCTAssertThrowsError(try payment.prepareSendToAddress(address: address, amountSats: 1, feeRate: nil, utxosToSpend: nil)) {
                guard case .NotRunning = $0 as? NodeError else {
                    return XCTFail("Expected native NotRunning, got \($0)")
                }
            }
            XCTAssertThrowsError(try payment.prepareSendAllToAddress(address: address, retainReserves: true, feeRate: nil)) {
                guard case .NotRunning = $0 as? NodeError else {
                    return XCTFail("Expected native NotRunning, got \($0)")
                }
            }
        }
    }

    func testPreparedMaxFundingMustRespectOriginalOrderBeforeBroadcast() async throws {
        for (amount, fee, valid): (UInt64, UInt64?, Bool) in [
            (98999, 500, false), (100_001, 500, false), (99500, 500, true),
            (99500, nil, false), (99500, 501, false), (99500, UInt64.max, false),
        ] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            sender.amount = amount
            sender.miningFee = fee
            let context = OnchainSendTransferContext(clientBalanceSats: 97000, txTotalSats: 100_000,
                                                     preTransferOnchainSats: 100_000, originalOrderFeeSats: 99000)
            do {
                _ = try await service.send(using: sender, address: "original", amountSats: 99000,
                                           satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: true,
                                           orderId: "original-order", transferContext: context)
                XCTAssertTrue(valid, "Funding total must include its actual mining fee")
                XCTAssertEqual(sender.broadcasts, 1)
                XCTAssertEqual(store.snapshot().first?.amountSats, 99500)
                XCTAssertEqual(store.snapshot().first?.transferContext, context)
            } catch {
                XCTAssertFalse(valid, "Valid surplus funding must remain supported")
                XCTAssertEqual(sender.broadcasts, 0)
                XCTAssertTrue(store.snapshot().isEmpty)
            }
        }
    }

    func testSparkFundingThatGrewAfterApprovalIsRefusedBeforeBroadcast() async throws {
        snapshotAppDefaults(WalletViewModel.satsWithoutSparkKey, "lastSparkMove")
        // The approved quote: 99000 reaches Spark for a 500 sat mining fee.
        for (isMax, amount, fee, valid): (Bool, UInt64, UInt64?, Bool) in [
            (true, 99000, 500, true), (true, 99000, 400, true),
            (true, 99500, 500, false), (true, 98500, 500, false),
            (true, 99000, 501, false), (true, 99000, nil, false),
            // A fixed amount must not spend more Savings than the confirmed Total either, so its fee is bound too.
            (false, 99000, 500, true), (false, 99000, 400, true),
            (false, 99000, 501, false), (false, 99000, nil, false),
        ] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            sender.amount = amount
            sender.miningFee = fee
            let context = OnchainSendFollowupContext(feeSats: 500, feeRate: 2, tags: [], contact: nil, createdAt: 0)
            do {
                _ = try await service.send(using: sender, address: "spark", amountSats: 99000, satsPerVbyte: 2,
                                           utxosToSpend: nil, isMaxAmount: isMax, followupContext: context,
                                           isSparkFunding: true)
                XCTAssertTrue(valid, "A funding that sends \(amount) for a \(String(describing: fee)) fee needs a new approval")
                XCTAssertEqual(sender.broadcasts, 1)
            } catch let OnchainSendAttemptError.preDispatch(error) {
                XCTAssertFalse(valid, "The approved funding must still go out")
                XCTAssertEqual((error as? SparkFundingChanged)?.preparedFeeSats, fee, "Refused with \(error)")
                XCTAssertEqual(sender.broadcasts, 0)
                XCTAssertTrue(store.snapshot().isEmpty)
            }
        }
    }

    /// What the node reported besides Spark's balance doesn't go with it once a funding goes out, also a second time.
    func testAFundingOfSparkForgetsWhatTheBalanceHoldsBesidesSpark() async throws {
        let key = WalletViewModel.satsWithoutSparkKey
        snapshotAppDefaults(key, "lastSparkMove")
        let movesUnderWay = { Bitkit.LightningService.shared.sparkMovesUnderWay.withLock { $0 } }
        for isSparkFunding in [true, false] {
            let store = MemoryAttemptStore()
            let funding = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            sender.onBroadcast = {
                XCTAssertEqual(UserDefaults.standard.object(forKey: key) == nil, isSparkFunding, "As it goes out")
                XCTAssertEqual(movesUnderWay(), isSparkFunding ? 1 : 0, "What the node reports now counts")
                // The node reports while the funding goes out.
                UserDefaults.standard.set([0, 0, 0], forKey: key)
            }
            UserDefaults.standard.set([0, 0, 0], forKey: key)

            _ = try await funding.send(
                using: sender, address: "spark", amountSats: sender.amount, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                followupContext: .init(feeSats: 500, feeRate: 2, tags: [], contact: nil, createdAt: 0), isSparkFunding: isSparkFunding
            )
            XCTAssertEqual(UserDefaults.standard.object(forKey: key) == nil, isSparkFunding, "Sent")

            UserDefaults.standard.set([0, 0, 0], forKey: key)
            let attempt = try XCTUnwrap(store.snapshot().first)
            sender.txid = String(repeating: "cd", count: 32)
            _ = try await funding.retrySamePayment(
                using: sender, context: .init(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid),
                authorize: { _, _ in }
            )
            XCTAssertEqual(sender.broadcasts, 2)
            XCTAssertEqual(UserDefaults.standard.object(forKey: key) == nil, isSparkFunding, "Sent again")
            XCTAssertEqual(movesUnderWay(), 0)
        }
    }

    /// The emergency exit's fee funding from savings never pays more mining fee than the user confirmed: a changed
    /// input set asks again instead.
    func testSparkExitFundingThatGrewAfterApprovalIsRefusedBeforeBroadcast() async throws {
        for (fee, valid): (UInt64?, Bool) in [(500, true), (400, true), (501, false), (nil, false)] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            sender.amount = 20000
            sender.miningFee = fee
            sender.result = .accepted(txid: sender.txid)
            do {
                _ = try await SparkExitManager.sendFunding(
                    using: sender, attempts: service, address: "bcrt1qfunding", sats: 20000, satsPerVbyte: 2, feeSats: 500
                )
                XCTAssertTrue(valid, "A funding for a \(String(describing: fee)) fee needs a new approval")
                XCTAssertEqual(sender.broadcasts, 1)
            } catch let OnchainSendAttemptError.preDispatch(error) {
                XCTAssertFalse(valid, "The approved funding must still go out")
                XCTAssertEqual((error as? SparkFundingChanged)?.preparedFeeSats, fee, "Refused with \(error)")
                XCTAssertEqual(sender.broadcasts, 0)
            }
        }
    }

    /// Sends the reviewed payment of the fee tests below, whose prepared transaction pays a 212 sat mining fee.
    private func sendReviewed(
        _ service: OnchainSendAttemptService, sender: PreparedAttemptNodeMock, reviewedFee: UInt64,
        reapproved: String? = nil, amountSats: UInt64 = 1000, requestId: OnchainSendRequestID? = nil,
        beforeBroadcastAttempt: () async throws -> Void = {},
        onPrepared: (String) throws -> Void = { _ in },
        onPreDispatchFailure: (Error) async throws -> Void = { _ in }
    ) async throws -> OnchainSendResult {
        try await service.send(
            using: sender, address: "bcrt1qexample", amountSats: amountSats, satsPerVbyte: 1, utxosToSpend: nil,
            isMaxAmount: false, requestId: requestId, paymentIdentity: requestId == nil ? nil : "payer",
            followupContext: .init(feeSats: reviewedFee, feeRate: 1, tags: [], contact: nil, createdAt: 1),
            reviewedMiningFeeSats: reviewedFee, reapprovedCandidateTxid: reapproved,
            beforeBroadcastAttempt: beforeBroadcastAttempt, onPrepared: onPrepared, onPreDispatchFailure: onPreDispatchFailure
        )
    }

    func testTheCallerGetsThePreparedTxidBeforeAnythingIsBroadcast() async throws {
        let service = OnchainSendAttemptService(store: MemoryAttemptStore())
        let sender = reviewedSender()
        var kept: (txid: String, broadcastsSoFar: Int)?

        let result = try await sendReviewed(service, sender: sender, reviewedFee: 212, onPrepared: { kept = ($0, sender.broadcasts) })

        XCTAssertEqual(kept?.txid, sender.txid)
        XCTAssertEqual(kept?.broadcastsSoFar, 0, "Kept before the broadcast, so a crash after it still names the transaction")
        XCTAssertEqual(result, .accepted(txid: sender.txid))

        let refused = reviewedSender()
        do {
            _ = try await sendReviewed(
                OnchainSendAttemptService(store: MemoryAttemptStore()), sender: refused, reviewedFee: 212,
                onPrepared: { _ in throw URLError(.cannotWriteToFile) }
            )
            XCTFail("A txid the caller couldn't keep is never broadcast")
        } catch OnchainSendAttemptError.preDispatch {}
        XCTAssertEqual(refused.broadcasts, 0)
    }

    private func reviewedSender() -> PreparedAttemptNodeMock {
        let sender = PreparedAttemptNodeMock()
        sender.amount = 1000
        sender.miningFee = 212
        sender.result = .accepted(txid: sender.txid)
        return sender
    }

    /// Runs the first approval at a 203 sat fee and returns the refusal for the 212 sat transaction it prepared.
    private func refusedForHigherFee(
        _ service: OnchainSendAttemptService, sender: PreparedAttemptNodeMock, requestId: OnchainSendRequestID? = nil
    ) async throws -> OnchainSendFeeIncreased {
        do {
            _ = try await sendReviewed(
                service, sender: sender, reviewedFee: 203, requestId: requestId,
                beforeBroadcastAttempt: { XCTFail("A refused fee must not start the request's payment") },
                onPreDispatchFailure: { _ in XCTFail("A refused fee has no started payment to roll back") }
            )
        } catch let OnchainSendAttemptError.preDispatch(error) {
            return try XCTUnwrap(error as? OnchainSendFeeIncreased, "Refused with \(error)")
        }
        XCTFail("A 212 sat transaction went out under a 203 sat approval")
        throw CancellationError()
    }

    func testInitialSendWithAHigherPreparedFeeIsRefusedThenSendsThatTransactionOnceWhenReapproved() async throws {
        for requestId: OnchainSendRequestID? in [nil, .init(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil)] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = reviewedSender()

            let increased = try await refusedForHigherFee(service, sender: sender, requestId: requestId)
            XCTAssertEqual(increased, OnchainSendFeeIncreased(candidateTxid: sender.txid, miningFeeSats: 212, recipientAmountSats: 1000))
            XCTAssertEqual(sender.broadcasts, 0)
            XCTAssertTrue(store.snapshot().isEmpty, "A refused fee must not leave an attempt that blocks later sends")

            // A second preparation would pick this other transaction.
            sender.txid = String(repeating: "cd", count: 32)
            var requestStarts = 0
            let result = try await sendReviewed(
                service, sender: sender, reviewedFee: increased.miningFeeSats, reapproved: increased.candidateTxid, requestId: requestId,
                beforeBroadcastAttempt: {
                    requestStarts += 1
                    XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, [increased.candidateTxid])
                    XCTAssertEqual(store.snapshot().first?.followupContext?.feeSats, 212)
                    XCTAssertEqual(sender.broadcasts, 0)
                }
            )
            XCTAssertEqual(result, .accepted(txid: increased.candidateTxid))
            XCTAssertEqual(sender.preparations, 1, "The approved transaction must be sent, not prepared again")
            XCTAssertEqual(sender.broadcasts, 1)
            XCTAssertEqual(requestStarts, 1)
            XCTAssertEqual(store.snapshot().first?.txid, increased.candidateTxid)
            XCTAssertEqual(store.snapshot().first?.requestId, requestId)

            do {
                _ = try await sendReviewed(service, sender: sender, reviewedFee: 212, reapproved: increased.candidateTxid)
                XCTFail("An approval must not send its transaction twice")
            } catch let OnchainSendAttemptError.preDispatch(error) {
                XCTAssertTrue(error is OnchainSendCandidateUnavailable, "Refused with \(error)")
            }
            XCTAssertEqual(sender.broadcasts, 1)
        }
    }

    func testInitialSendAtOrBelowTheReviewedFeeSendsWithoutAnotherApproval() async throws {
        for reviewedFee: UInt64 in [212, 213, 5000] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = reviewedSender()
            let result = try await sendReviewed(service, sender: sender, reviewedFee: reviewedFee)
            XCTAssertEqual(result, .accepted(txid: sender.txid))
            XCTAssertEqual(sender.preparations, 1)
            XCTAssertEqual(sender.broadcasts, 1)
            XCTAssertEqual(store.snapshot().first?.followupContext?.feeSats, 212)
        }
    }

    func testCancelledFeeReapprovalSendsNothingAndLeavesLaterSendsFree() async throws {
        for discardsExplicitly in [true, false] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = reviewedSender()
            let increased = try await refusedForHigherFee(service, sender: sender)
            if discardsExplicitly {
                await service.discardHeldCandidate()
            }
            XCTAssertEqual(sender.broadcasts, 0)
            XCTAssertTrue(store.snapshot().isEmpty)
            let blocking = try await service.blockingAttempt()
            XCTAssertNil(blocking)

            // Another payment is prepared on its own and drops the refused transaction.
            sender.txid = String(repeating: "cd", count: 32)
            sender.result = .accepted(txid: sender.txid)
            let next = try await sendReviewed(service, sender: sender, reviewedFee: 212, amountSats: 1000)
            XCTAssertEqual(next, .accepted(txid: sender.txid))
            XCTAssertEqual(sender.preparations, 2)
            XCTAssertEqual(sender.broadcasts, 1)
            try await service.acknowledgeLocalFollowup(txid: sender.txid)

            do {
                _ = try await sendReviewed(service, sender: sender, reviewedFee: 212, reapproved: increased.candidateTxid)
                XCTFail("A dropped transaction must not be sent or prepared again under its old approval")
            } catch let OnchainSendAttemptError.preDispatch(error) {
                XCTAssertTrue(error is OnchainSendCandidateUnavailable, "Refused with \(error)")
            }
            XCTAssertEqual(sender.preparations, 2)
            XCTAssertEqual(sender.broadcasts, 1)
        }
    }

    func testReapprovedTransactionThatCanNoLongerBeSentIsNotRebuilt() async throws {
        let requestId = OnchainSendRequestID(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil)
        typealias Case = (
            reason: String, refusedBeforeAdmission: Bool,
            changeSender: (PreparedAttemptNodeMock) -> Void, changePayment: (inout UInt64, inout OnchainSendRequestID?) -> Void
        )
        let cases: [Case] = [
            ("its coins were spent", false, { $0.spendable = [] }, { _, _ in }),
            ("the node changed", true, { $0.dispatchNode = NSObject() }, { _, _ in }),
            ("the wallet changed", true, { $0.currentWalletIndex = 1 }, { _, _ in }),
            ("the amount changed", true, { _ in }, { amount, _ in amount = 1001 }),
            ("the request changed", true, { _ in }, { _, request in request = nil }),
        ]
        for testCase in cases {
            let reason = testCase.reason
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = reviewedSender()
            sender.spendable = Set(sender.inputs)
            let increased = try await refusedForHigherFee(service, sender: sender, requestId: requestId)
            testCase.changeSender(sender)
            var amount: UInt64 = 1000
            var request: OnchainSendRequestID? = requestId
            testCase.changePayment(&amount, &request)
            let savesBefore = store.saves
            do {
                _ = try await sendReviewed(
                    service, sender: sender, reviewedFee: 212, reapproved: increased.candidateTxid, amountSats: amount,
                    requestId: request,
                    beforeBroadcastAttempt: { XCTFail("The request's payment must not start when \(reason)") },
                    onPreDispatchFailure: { _ in XCTFail("No started payment exists to roll back when \(reason)") }
                )
                XCTFail("The approved transaction went out although \(reason)")
            } catch let OnchainSendAttemptError.preDispatch(error) {
                XCTAssertTrue(error is OnchainSendCandidateUnavailable, "Refused with \(error) when \(reason)")
            }
            XCTAssertEqual(sender.preparations, 1, "No other transaction may be prepared when \(reason)")
            XCTAssertEqual(sender.broadcasts, 0, "Nothing may be sent when \(reason)")
            XCTAssertTrue(store.snapshot().isEmpty, "The attempt must be released when \(reason)")
            if testCase.refusedBeforeAdmission {
                XCTAssertEqual(store.saves, savesBefore, "No attempt may be saved when \(reason)")
            }
        }
    }

    func testNodeStopDropsTheKeptTransactionAndASendStillPreparingKeepsNone() async throws {
        for stopsWhilePreparing in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = reviewedSender()
            var candidateTxid = sender.txid
            if stopsWhilePreparing {
                sender.onPrepare = { await sender.beforeNodeStop?() }
                do {
                    _ = try await sendReviewed(service, sender: sender, reviewedFee: 203)
                    XCTFail("A 212 sat transaction went out under a 203 sat approval")
                } catch let OnchainSendAttemptError.preDispatch(error) {
                    XCTAssertTrue(error is OnchainSendCandidateUnavailable, "Refused with \(error)")
                }
                sender.onPrepare = nil
            } else {
                candidateTxid = try await refusedForHigherFee(service, sender: sender).candidateTxid
                await sender.beforeNodeStop?()
            }
            XCTAssertTrue(store.snapshot().isEmpty)
            do {
                _ = try await sendReviewed(service, sender: sender, reviewedFee: 212, reapproved: candidateTxid)
                XCTFail("A transaction of a stopped node must not be sent")
            } catch let OnchainSendAttemptError.preDispatch(error) {
                XCTAssertTrue(error is OnchainSendCandidateUnavailable, "Refused with \(error)")
            }
            XCTAssertEqual(sender.preparations, 1)
            XCTAssertEqual(sender.broadcasts, 0)
        }
    }

    func testDiscardingAnotherTransactionKeepsTheOneAwaitingApproval() async throws {
        let service = OnchainSendAttemptService(store: MemoryAttemptStore())
        let sender = reviewedSender()
        let increased = try await refusedForHigherFee(service, sender: sender)
        await service.discardHeldCandidate(txid: String(repeating: "cd", count: 32))
        let result = try await sendReviewed(service, sender: sender, reviewedFee: 212, reapproved: increased.candidateTxid)
        XCTAssertEqual(result, .accepted(txid: increased.candidateTxid))
        XCTAssertEqual(sender.preparations, 1)
    }

    func testReapprovalBelowTheActualFeeKeepsTheSameTransactionForAnotherApproval() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = reviewedSender()
        let increased = try await refusedForHigherFee(service, sender: sender)
        do {
            _ = try await sendReviewed(service, sender: sender, reviewedFee: 211, reapproved: increased.candidateTxid)
            XCTFail("211 sats do not approve a 212 sat fee")
        } catch let OnchainSendAttemptError.preDispatch(error) {
            XCTAssertEqual(error as? OnchainSendFeeIncreased, increased)
        }
        XCTAssertEqual(sender.broadcasts, 0)
        let result = try await sendReviewed(service, sender: sender, reviewedFee: 212, reapproved: increased.candidateTxid)
        XCTAssertEqual(result, .accepted(txid: increased.candidateTxid))
        XCTAssertEqual(sender.preparations, 1)
        XCTAssertEqual(sender.broadcasts, 1)
    }

    func testPreparedReceiptIsDurableBeforeNativeDispatch() async throws {
        for max in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            sender.amount = max ? 1500 : 1234
            sender.onBroadcast = {
                let attempt = try XCTUnwrap(store.snapshot().first)
                XCTAssertEqual(attempt.recoveryContext?.inputs, sender.inputs)
                XCTAssertEqual(attempt.recoveryContext?.candidateTxids, [sender.txid])
                XCTAssertEqual(attempt.amountSats, sender.amount)
            }
            _ = try await service.send(using: sender, address: "original", amountSats: 1234,
                                       satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: max)
            XCTAssertEqual(sender.preparations, 1)
            XCTAssertEqual(sender.legacyCalls, 0)
            XCTAssertEqual(sender.broadcasts, 1)
        }
    }

    func testOrdinaryFollowupIsOwnedAcrossSuspensionAndReleasedAfterFailure() async throws {
        let store = MemoryAttemptStore()
        let attempt = OnchainSendAttempt(id: UUID(), walletId: "original-wallet", requestId: nil, orderId: nil,
                                         address: "original", amountSats: 1000, isMaxAmount: false,
                                         status: .accepted, txid: String(repeating: "ab", count: 32))
        try store.save([attempt])
        let followup = SuspendedOrdinaryFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup)
        let first = Task { try? await service.resumeAcceptedOrdinarySend(walletId: attempt.walletId) }
        await followup.waitForStart()
        let competing = try? await service.resumeAcceptedOrdinarySend(walletId: attempt.walletId)
        XCTAssertNil(competing)
        let calls = await followup.callCount()
        XCTAssertEqual(calls, 1, "A competing call must not repeat a suspended activity write")
        await followup.release()
        _ = await first.value
        _ = try? await service.resumeAcceptedOrdinarySend(walletId: attempt.walletId)
        let retriedCalls = await followup.callCount()
        XCTAssertEqual(retriedCalls, calls + 1, "A failed owner must allow a later retry")
    }

    func testOriginalSignedFeeIsPersistedBeforeDispatchInsteadOfUnreadyEstimate() async throws {
        for estimate in [UInt64(0), 143] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            sender.result = .accepted(txid: sender.txid)
            _ = try await service.send(
                using: sender, address: "original", amountSats: sender.amount, satsPerVbyte: 1,
                utxosToSpend: nil, isMaxAmount: false,
                followupContext: .init(feeSats: estimate, feeRate: 1, tags: [], contact: nil, createdAt: 123),
                beforeBroadcastAttempt: {
                    XCTAssertEqual(store.snapshot().first?.followupContext?.feeSats, sender.miningFee)
                    XCTAssertEqual(sender.broadcasts, 0)
                }
            )
            XCTAssertEqual(store.snapshot().first?.followupContext?.feeSats, sender.miningFee)
        }
    }

    func testOriginalWinnerWithZeroStoredFeeUsesObservedFeeOrKeepsFollowupPending() async throws {
        for observed in [UInt64(281), nil] as [UInt64?] {
            let store = MemoryAttemptStore()
            let followup = CapturingWinningFeeFollowup()
            let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in observed })
            let sender = PreparedAttemptNodeMock()
            sender.miningFee = nil
            sender.result = .accepted(txid: sender.txid)
            _ = try await service.send(
                using: sender, address: "original", amountSats: sender.amount, satsPerVbyte: 1,
                utxosToSpend: nil, isMaxAmount: false,
                followupContext: .init(feeSats: 0, feeRate: 1, tags: [], contact: nil, createdAt: 123)
            )
            do {
                _ = try await service.resumeAcceptedOrdinarySend(walletId: XCTUnwrap(store.snapshot().first).walletId)
                XCTFail("The capturing local follow-up does not acknowledge completion")
            } catch {}
            XCTAssertEqual(followup.attempt?.followupContext?.feeSats, observed)
            XCTAssertEqual(store.snapshot().first?.followupContext?.feeSats, observed ?? 0)
            XCTAssertTrue(store.snapshot().first?.blocksNewSend == true)
        }
    }

    func testSuccessorFollowupRetainsWinningFeeInsteadOfOriginalFee() async throws {
        let store = MemoryAttemptStore()
        let followup = CapturingWinningFeeFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in 281 })
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false,
                                   followupContext: .init(feeSats: 143, feeRate: 1, tags: [], contact: nil, createdAt: 123))
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        sender.miningFee = nil
        sender.result = .accepted(txid: sender.txid)
        _ = try await service.retrySamePayment(using: sender,
                                               context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                                               satsPerVbyte: 2, authorize: { _, _ in })
        do { _ = try await service.resumeAcceptedOrdinarySend(walletId: original.walletId) } catch {}
        XCTAssertEqual(followup.attempt?.followupContext?.feeRate, 2)
        XCTAssertEqual(followup.attempt?.followupContext?.feeSats, 281)
        XCTAssertEqual(followup.attempt?.txid, sender.txid)
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, false)
    }

    func testAcceptedSuccessorUsesPreparedFeeAfterRestartWithoutWalletHistory() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        sender.miningFee = 143
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false,
                                   followupContext: .init(feeSats: 0, feeRate: 1, tags: [], contact: nil, createdAt: 123))
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        sender.miningFee = 281
        sender.result = .accepted(txid: sender.txid)
        _ = try await service.retrySamePayment(using: sender,
                                               context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                                               satsPerVbyte: 2, authorize: { _, _ in })
        let restored = MemoryAttemptStore()
        try restored.save(JSONDecoder().decode([OnchainSendAttempt].self, from: JSONEncoder().encode(store.snapshot())))
        let followup = CapturingWinningFeeFollowup()
        let restarted = OnchainSendAttemptService(store: restored, localFollowup: followup, winningFee: { _ in nil })
        do { _ = try await restarted.resumeAcceptedOrdinarySend(walletId: original.walletId) } catch {}
        XCTAssertEqual(followup.attempt?.txid, sender.txid)
        XCTAssertEqual(followup.attempt?.followupContext?.feeSats, 281)
        XCTAssertEqual(followup.attempt?.followupContext?.feeRate, 2)
        XCTAssertEqual(restored.snapshot().first?.blocksNewSend, true, "Failed activity persistence must remain guarded")
    }

    func testWinningFeeCalculationUsesExactPreviousOutputAndRejectsMissingOrInvalidDetails() throws {
        let parentId = String(repeating: "ef", count: 32)
        let details = LDKNode.TransactionDetails(amountSats: -1000,
                                                 inputs: [.init(txid: parentId, vout: 1, scriptsig: "", witness: [], sequence: UInt32.max - 2)],
                                                 outputs: [
                                                     .init(
                                                         scriptpubkey: "recipient",
                                                         scriptpubkeyType: nil,
                                                         scriptpubkeyAddress: nil,
                                                         value: 1000,
                                                         n: 0
                                                     ),
                                                     .init(
                                                         scriptpubkey: "change",
                                                         scriptpubkeyType: nil,
                                                         scriptpubkeyAddress: nil,
                                                         value: 18719,
                                                         n: 1
                                                     ),
                                                 ])
        let parent = LDKNode.TransactionDetails(amountSats: 20000, inputs: [],
                                                outputs: [.init(
                                                    scriptpubkey: "wallet",
                                                    scriptpubkeyType: nil,
                                                    scriptpubkeyAddress: nil,
                                                    value: 20000,
                                                    n: 1
                                                )])
        XCTAssertEqual(try OnchainSendLocalFollowup.exactFee(details: details) { id in
            XCTAssertEqual(id, parentId)
            return parent
        }, 281)
        XCTAssertNil(try OnchainSendLocalFollowup.exactFee(details: details, previous: { _ in nil }))
        var wrong = parent
        wrong.outputs[0].n = 0
        XCTAssertThrowsError(try OnchainSendLocalFollowup.exactFee(details: details, previous: { _ in wrong }))
        wrong = parent
        wrong.outputs[0].value = 100
        XCTAssertThrowsError(try OnchainSendLocalFollowup.exactFee(details: details, previous: { _ in wrong }))
    }

    func testReceivedOriginalCannotWinWhileReplacementIsUnresolved() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
        let original = try XCTUnwrap(store.snapshot().first)
        let originalTxid = try XCTUnwrap(original.txid)
        sender.txid = String(repeating: "cd", count: 32)
        _ = try await service.retrySamePayment(using: sender,
                                               context: .init(attemptId: original.id, walletId: original.walletId, txid: originalTxid),
                                               satsPerVbyte: 2, authorize: { _, _ in })
        let before = store.snapshot()
        let received = try await service.observeTransaction(txid: originalTxid, walletId: original.walletId)
        XCTAssertFalse(received, "An unconfirmed original must not finalize a multi-candidate payment")
        XCTAssertEqual(store.snapshot(), before)
        let confirmed = try await service.observeConfirmedTransaction(txid: sender.txid)
        XCTAssertTrue(confirmed)
        let winner = try XCTUnwrap(store.snapshot().first)
        XCTAssertEqual(winner.id, original.id)
        XCTAssertEqual(winner.walletId, original.walletId)
        XCTAssertEqual(winner.amountSats, original.amountSats)
        XCTAssertEqual(winner.recoveryContext?.inputs, original.recoveryContext?.inputs)
        XCTAssertEqual(winner.txid, sender.txid)
        XCTAssertEqual(winner.status, .accepted)
        XCTAssertFalse(winner.localFollowupComplete)
    }

    func testOriginalWinnerRetainsItsRateAfterHigherFeeSuccessorIsPrepared() async throws {
        let store = MemoryAttemptStore()
        let followup = CapturingWinningFeeFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in 143 })
        let sender = PreparedAttemptNodeMock()
        sender.miningFee = 143
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false,
                                   followupContext: .init(feeSats: 143, feeRate: 1, tags: [], contact: nil, createdAt: 123))
        let original = try XCTUnwrap(store.snapshot().first)
        let originalTxid = try XCTUnwrap(original.txid)
        sender.txid = String(repeating: "cd", count: 32)
        sender.miningFee = 281
        _ = try await service.retrySamePayment(using: sender,
                                               context: .init(attemptId: original.id, walletId: original.walletId, txid: originalTxid),
                                               satsPerVbyte: 2, authorize: { _, _ in })
        _ = try await service.observeTransaction(txid: originalTxid, walletId: original.walletId, isConfirmed: true)
        do { _ = try await service.resumeAcceptedOrdinarySend(walletId: original.walletId) } catch {}
        XCTAssertEqual(followup.attempt?.followupContext?.feeRate, 1)
        XCTAssertEqual(followup.attempt?.followupContext?.feeSats, 143)
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateFeeRates,
                       [originalTxid: 1, sender.txid: 2])
    }

    func testMissingSuccessorFeeKeepsLocalFollowupGuardedWithoutStaleActivity() async throws {
        let store = MemoryAttemptStore()
        let followup = CapturingWinningFeeFollowup()
        let service = OnchainSendAttemptService(store: store, localFollowup: followup, winningFee: { _ in nil })
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false,
                                   followupContext: .init(feeSats: 143, feeRate: 1, tags: [], contact: nil, createdAt: 123))
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        sender.miningFee = nil
        sender.result = .accepted(txid: sender.txid)
        _ = try await service.retrySamePayment(using: sender,
                                               context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                                               satsPerVbyte: 2, authorize: { _, _ in })
        do { _ = try await service.resumeAcceptedOrdinarySend(walletId: original.walletId); XCTFail("Missing successor fee must stay pending")
        } catch {}
        XCTAssertNil(followup.attempt)
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
        XCTAssertEqual(store.snapshot().first?.blocksNewSend, true)
    }

    func testRetryApprovesExactPreparedFeeBeforeAuthenticationAndDispatch() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        sender.miningFee = 800
        var approved = false
        _ = try await service.retrySamePayment(
            using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
            satsPerVbyte: 2, approvePrepared: { prepared in
                XCTAssertEqual(prepared.miningFeeSats, 800)
                XCTAssertEqual(prepared.recipientAmountSats, original.amountSats)
                XCTAssertEqual(prepared.txid, sender.txid)
                XCTAssertEqual(sender.broadcasts, 1)
                XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateFeeSats?[prepared.txid], 800)
                approved = true
            }, authorize: { _, _ in XCTAssertTrue(approved) }
        )
        XCTAssertEqual(sender.preparations, 2)
        XCTAssertEqual(sender.broadcasts, 2)
        XCTAssertEqual(store.snapshot().first?.txid, sender.txid)
        XCTAssertEqual(store.snapshot().first?.status, .unknown)
        XCTAssertEqual(store.snapshot().first?.blocksNewSend, true)
    }

    func testRetainedCandidateRejectsConflictingPreparedFee() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
        let original = try XCTUnwrap(store.snapshot().first)
        sender.miningFee = 700
        do {
            _ = try await service.retrySamePayment(using: sender,
                                                   context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                                                   authorize: { _, _ in XCTFail("Conflicting receipt must not reach authorization") })
            XCTFail("A transaction ID cannot acquire another mining fee")
        } catch OnchainSendAttemptError.unresolved {}
        XCTAssertEqual(sender.broadcasts, 1)
        XCTAssertEqual(store.snapshot(), [original])
    }

    func testCancelledFeeApprovalDoesNotSubmitOrRetainNewCandidate() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        var authenticated = false
        do {
            _ = try await service.retrySamePayment(
                using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                satsPerVbyte: 2, approvePrepared: { _ in throw CancellationError() },
                authorize: { _, _ in authenticated = true }
            )
            XCTFail("Cancelled fee approval must stop the retry")
        } catch is CancellationError {}
        XCTAssertFalse(authenticated)
        XCTAssertEqual(sender.broadcasts, 1)
        XCTAssertEqual(store.snapshot().first, original)
        do {
            _ = try await service.retrySamePayment(
                using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                satsPerVbyte: 1000, authorize: { _, _ in authenticated = true }
            )
            XCTFail("Recovery must share the normal fee ceiling")
        } catch {}
        XCTAssertEqual(sender.preparations, 2)
    }

    func testMaxRetryRejectsFeeIncreaseBeforePreparationOrAuthorization() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: true)
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        var authorizationCount = 0
        do {
            _ = try await service.retrySamePayment(
                using: sender, context: OnchainSendPendingContext(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                satsPerVbyte: 3, authorize: { _, _ in authorizationCount += 1 }
            )
            XCTFail("A send-all retry cannot fund a higher fee without changing the original amount or inputs")
        } catch {}
        XCTAssertEqual(sender.preparations, 1)
        XCTAssertEqual(sender.broadcasts, 1)
        XCTAssertEqual(authorizationCount, 0)
        XCTAssertEqual(store.snapshot().first, original)
    }

    func testExplicitRetryUsesOriginalMaxReceiptAndRetainsEveryCandidate() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: 1234,
                                   satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: true)
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        var authorizationCount = 0
        let result = try await service.retrySamePayment(
            using: sender, context: OnchainSendPendingContext(attemptId: original.id, walletId: original.walletId, txid: original.txid),
            satsPerVbyte: 2,
            authorize: { admitted, feeRate in
                authorizationCount += 1
                XCTAssertEqual(admitted.id, original.id)
                XCTAssertEqual(feeRate, 2)
            }
        )
        XCTAssertEqual(result, .unknown(txid: sender.txid))
        XCTAssertEqual(sender.lastAddress, "original")
        XCTAssertEqual(sender.lastAmount, original.amountSats)
        XCTAssertEqual(authorizationCount, 1)
        XCTAssertEqual(sender.lastFeeRate, 2)
        XCTAssertEqual(sender.lastMax, false)
        XCTAssertEqual(sender.lastInputs, sender.inputs)
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, try [XCTUnwrap(original.txid), sender.txid])
        XCTAssertEqual(sender.broadcasts, 2)
    }

    func testOriginalObservationWhileRetryPreparesStopsAnotherBroadcast() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
        let original = try XCTUnwrap(store.snapshot().first)
        let originalTxid = try XCTUnwrap(original.txid)
        sender.txid = String(repeating: "cd", count: 32)
        sender.onPrepare = { _ = try await service.observeConfirmedTransaction(txid: originalTxid) }
        let result = try await service.retrySamePayment(
            using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: originalTxid), authorize: { _, _ in }
        )
        XCTAssertEqual(result, .accepted(txid: originalTxid))
        XCTAssertEqual(sender.broadcasts, 1)
        XCTAssertEqual(store.snapshot().first?.txid, originalTxid)
    }

    func testLateOriginalAcceptanceWinsOverUnknownOrRefusedSuccessor() async throws {
        for refused in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                       satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
            let original = try XCTUnwrap(store.snapshot().first)
            let originalTxid = try XCTUnwrap(original.txid)
            sender.txid = String(repeating: "cd", count: 32)
            sender.result = refused ? .rejected(txid: sender.txid, reason: "fixture refusal") : .unknown(txid: sender.txid)
            sender.onBroadcast = {
                XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids, [originalTxid, sender.txid])
                _ = try await service.observeConfirmedTransaction(txid: originalTxid)
                do {
                    _ = try await service.admit(walletId: original.walletId, requestId: nil, orderId: nil,
                                                address: "disjoint", amountSats: 1, isMaxAmount: false)
                    XCTFail("An in-flight sibling allowed another operation")
                } catch {}
            }
            let result = try await service.retrySamePayment(
                using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: originalTxid), authorize: { _, _ in }
            )
            XCTAssertEqual(result, .accepted(txid: originalTxid))
            XCTAssertEqual(store.snapshot().first?.status, .accepted)
            XCTAssertEqual(store.snapshot().first?.txid, originalTxid)
            let restarted = OnchainSendAttemptService(store: store)
            let loaded = try await restarted.ordinaryPendingAttempt(context: .init(
                attemptId: original.id, walletId: original.walletId, txid: sender.txid
            ))
            XCTAssertEqual(loaded?.txid, originalTxid)
        }
    }

    func testRetryRejectsChangedAmountInputsWalletAndContextWithoutBroadcast() async throws {
        for invalid in 0 ..< 5 {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                       satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
            let original = try XCTUnwrap(store.snapshot().first)
            sender.txid = String(repeating: "cd", count: 32)
            if invalid == 0 {
                sender.amount -= 1
            }
            if invalid == 1 {
                sender.inputs = [OnchainSendInput(txid: String(repeating: "aa", count: 32), vout: 1)]
            }
            if invalid == 2 {
                sender.currentWalletIndex = 1
            }
            if invalid == 4 {
                sender.onPrepare = { sender.currentWalletIndex = 1 }
            }
            let context = OnchainSendPendingContext(attemptId: invalid == 3 ? UUID() : original.id,
                                                    walletId: original.walletId, txid: original.txid)
            do { _ = try await service.retrySamePayment(using: sender, context: context, authorize: { _, _ in
            }); XCTFail("Invalid recovery dispatched") } catch {}
            XCTAssertEqual(sender.broadcasts, 1)
            XCTAssertEqual(store.snapshot().first, original)
        }
    }

    func testRetryReceiptSaveOrAuthorizationFailureRetainsOriginalGuard() async throws {
        for saveFails in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                       satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
            let original = try XCTUnwrap(store.snapshot().first)
            sender.txid = String(repeating: "cd", count: 32)
            if saveFails {
                sender.onPrepare = { store.failSave = true }
            }
            do {
                _ = try await service.retrySamePayment(
                    using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                    authorize: {
                        _, _ in if !saveFails {
                            throw MemoryAttemptStoreError.failed
                        }
                    }
                )
                XCTFail("Failed authorization/receipt save dispatched")
            } catch {}
            store.failSave = false
            let retained = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(retained.id, original.id)
            XCTAssertEqual(retained.txid, original.txid)
            XCTAssertEqual(retained.status, original.status)
            XCTAssertEqual(retained.amountSats, original.amountSats)
            XCTAssertEqual(retained.recoveryContext?.inputs, original.recoveryContext?.inputs)
            XCTAssertEqual(sender.broadcasts, 1)
            do { _ = try await service.send(using: sender, address: "disjoint", amountSats: 1,
                                            satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false); XCTFail("Original guard was released") } catch {}
        }
    }

    func testCancelledRetryDropsOnlyItsUnsubmittedCandidateAndOriginalCanComplete() async throws {
        for walletChanges in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            _ = try await service.send(using: sender, address: "bcrt1qoriginal", amountSats: sender.amount,
                                       satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
            let original = try XCTUnwrap(store.snapshot().first)
            let originalTxid = try XCTUnwrap(original.txid)
            sender.txid = String(repeating: "cd", count: 32)
            do {
                _ = try await service.retrySamePayment(
                    using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: originalTxid),
                    satsPerVbyte: 2, authorize: { _, _ in
                        if walletChanges {
                            sender.currentWalletIndex = 1
                        } else {
                            throw CancellationError()
                        }
                    }
                )
                XCTFail("Pre-dispatch exit submitted the successor")
            } catch {}
            let retained = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(retained.id, original.id)
            XCTAssertEqual(retained.recoveryContext?.inputs, original.recoveryContext?.inputs)
            XCTAssertEqual(retained.recoveryContext?.candidateTxids, [originalTxid])
            XCTAssertNil(retained.recoveryContext?.candidateFeeRates?[sender.txid])
            XCTAssertNil(retained.recoveryContext?.candidateFeeSats?[sender.txid])
            XCTAssertEqual(sender.broadcasts, 1)
            XCTAssertTrue(retained.blocksNewSend)
            let restarted = OnchainSendAttemptService(store: store)
            let observed = try await restarted.observeTransaction(txid: originalTxid, walletId: original.walletId)
            XCTAssertTrue(observed, "an undispatched successor must not suppress the original received event")
            XCTAssertEqual(store.snapshot().first?.txid, originalTxid)
            XCTAssertEqual(store.snapshot().first?.status, .accepted)
        }
    }

    func testCancelledRetryCleanupFailureRetainsTheOriginalGuard() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                   satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "cd", count: 32)
        do {
            _ = try await service.retrySamePayment(
                using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                satsPerVbyte: 2, authorize: { _, _ in
                    store.failSave = true
                    throw CancellationError()
                }
            )
            XCTFail("Failed cleanup submitted the successor")
        } catch let error as OnchainSendAttemptError {
            guard case .unresolved = error else { return XCTFail("Failed cleanup was not reported as unresolved") }
        } catch { XCTFail("Failed cleanup was not reported as unresolved: \(error)") }
        store.failSave = false
        XCTAssertEqual(sender.broadcasts, 1)
        XCTAssertEqual(store.snapshot().first?.id, original.id)
        XCTAssertTrue(store.snapshot().first?.blocksNewSend == true)
        do {
            _ = try await service.send(using: sender, address: "different", amountSats: 1,
                                       satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
            XCTFail("Failed cleanup released the original payment")
        } catch {}
        XCTAssertEqual(sender.broadcasts, 1)
    }

    func testAmbiguousGuardWithoutReceiptCannotRetryAndWrongWalletCannotPromote() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = AttemptNodeMock(result: .unknown(txid: txid))
        let id = try await service.admit(walletId: walletId, requestId: nil, orderId: nil,
                                         address: "original", amountSats: 1234, isMaxAmount: false)
        try await service.record(.unknown(txid: txid), attemptId: id)
        let original = try XCTUnwrap(store.snapshot().first)
        let wrongWallet = try await service.observeTransaction(txid: txid, walletId: "another-wallet")
        XCTAssertFalse(wrongWallet)
        XCTAssertEqual(store.snapshot().first, original)
        do {
            _ = try await service.retrySamePayment(
                using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: txid), authorize: { _, _ in }
            )
            XCTFail("Missing receipt permitted an unconstrained recovery")
        } catch {}
        XCTAssertEqual(sender.calls, 0)
    }

    func testFirstReceiptWriteFailureNeverBroadcastsAndRetainsDurableGuard() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        sender.onPrepare = { store.failSave = true }
        do {
            _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                       satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
            XCTFail("Receipt persistence failure broadcast")
        } catch {}
        store.failSave = false
        XCTAssertEqual(sender.broadcasts, 0)
        XCTAssertEqual(store.snapshot().first?.status, .pending)
        XCTAssertNil(store.snapshot().first?.recoveryContext)
    }

    func testConstrainedConstructionAndTransportErrorsAreActionableWithoutReleasingOriginal() async throws {
        for construction in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                       satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
            let original = try XCTUnwrap(store.snapshot().first)
            sender.onPrepare = {
                if construction {
                    throw NodeError.InsufficientFunds(message: "raw native fee detail")
                }
                throw NodeError.ConnectionFailed(message: "raw native transport detail")
            }
            do {
                _ = try await service.retrySamePayment(
                    using: sender, context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                    satsPerVbyte: 3, authorize: { _, _ in XCTFail("Preparation failure prompted authorization") }
                )
                XCTFail("Failed preparation dispatched")
            } catch let error as OnchainSendAttemptError {
                if construction {
                    guard case .retryConstruction = error else { return XCTFail("Missing fee/headroom explanation") }
                } else {
                    guard case .retryUnavailable = error else { return XCTFail("Missing uncertainty/connection explanation") }
                }
                XCTAssertFalse(error.localizedDescription.contains("raw native"))
            }
            XCTAssertEqual(store.snapshot().first, original)
            XCTAssertEqual(sender.broadcasts, 1)
        }
    }

    func testConcurrentAdmissionPersistsOnlyOnePendingAttempt() async {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let walletId = walletId

        let admitted = await withTaskGroup(of: UUID?.self) { group in
            for _ in 0 ..< 20 {
                group.addTask {
                    try? await service.admit(
                        walletId: walletId,
                        requestId: nil,
                        orderId: nil,
                        address: "bcrt1qexample",
                        amountSats: 1000,
                        isMaxAmount: false
                    )
                }
            }
            var ids: [UUID] = []
            for await id in group {
                if let id {
                    ids.append(id)
                }
            }
            return ids
        }

        XCTAssertEqual(admitted.count, 1)
        XCTAssertEqual(store.snapshot().count, 1)
        XCTAssertEqual(store.snapshot().first?.status, .pending)
    }

    func testReadAndWriteFailuresPreventAdmission() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        store.failLoad = true
        do {
            _ = try await admit(service)
            XCTFail("Read failure admitted a send")
        } catch {}

        store.failLoad = false
        store.failSave = true
        do {
            _ = try await admit(service)
            XCTFail("Write failure admitted a send")
        } catch {}
        XCTAssertTrue(store.snapshot().isEmpty)
    }

    func testUnsignedOrdinaryAttemptDoesNotBlockAfterServiceRestart() async throws {
        for orderId in [nil, "original-order"] {
            let store = MemoryAttemptStore()
            let originalService = OnchainSendAttemptService(store: store)
            _ = try await originalService.admit(
                walletId: WalletScope.default, requestId: nil, orderId: orderId,
                address: "bcrt1qexample", amountSats: 1000, isMaxAmount: false
            )
            let live = try await originalService.unresolvedAttempt(walletId: WalletScope.default)
            XCTAssertNotNil(live, "A live preparation must remain guarded")
            let restarted = OnchainSendAttemptService(store: store)
            let unresolved = try await restarted.unresolvedAttempt(walletId: WalletScope.default)
            XCTAssertNil(unresolved, "No signed receipt means native dispatch could not have happened")
            _ = try await admit(restarted)
        }
    }

    func testUnsignedShopAttemptDoesNotBlockAfterServiceRestart() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        _ = try await service.admit(
            walletId: WalletScope.default,
            requestId: .init(paymentRequestId: "original-request", counterparty: "payer", billingPeriodStartsAt: nil),
            orderId: nil, address: "bcrt1qexample", amountSats: 1000, isMaxAmount: false
        )
        let live = try await service.unresolvedAttempt(walletId: WalletScope.default)
        XCTAssertNotNil(live, "Current-process Shop preparation must remain guarded")
        let restarted = OnchainSendAttemptService(store: store)
        let pending = try await restarted.unresolvedAttempt(walletId: WalletScope.default)
        XCTAssertNil(pending, "Proof-start cannot precede persistence of the signed receipt")
        _ = try await admit(restarted)
    }

    func testRejectedAndUnknownRetainTxidAndBlockAnotherSend() async throws {
        for result in [OnchainSendResult.rejected(txid: txid, reason: "non-final"), .unknown(txid: txid)] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let id = try await admit(service)
            try await service.record(result, attemptId: id)
            XCTAssertEqual(store.snapshot().first?.txid, txid)
            do {
                _ = try await admit(service)
                XCTFail("Unresolved outcome admitted a second send")
            } catch {}
        }
    }

    func testAcceptedIsDurableAndAllowsDistinctNewSend() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let firstId = try await admit(service)
        try await service.record(.accepted(txid: txid), attemptId: firstId)
        try await service.acknowledgeLocalFollowup(txid: txid)
        let nextId = try await admit(service)

        XCTAssertNotEqual(firstId, nextId)
        XCTAssertEqual(store.snapshot().count, 1)
        XCTAssertEqual(store.snapshot().first?.status, .pending)
    }

    /// A Spark exit reads both sends from one read: one still unresolved, then the accepted one, kept after its follow-up.
    func testSendAddressesReadTheUnresolvedThenTheAcceptedSend() async throws {
        let service = OnchainSendAttemptService(store: MemoryAttemptStore())
        let id = try await admit(service)
        let pending = await service.sendAddresses()
        XCTAssertEqual(pending.unresolved, "bcrt1qexample")
        XCTAssertNil(pending.accepted)

        try await service.record(.accepted(txid: txid), attemptId: id)
        try await service.acknowledgeLocalFollowup(txid: txid)
        let accepted = await service.sendAddresses()

        XCTAssertNil(accepted.unresolved)
        XCTAssertEqual(accepted.accepted?.address, "bcrt1qexample")
        XCTAssertEqual(accepted.accepted?.txid, txid)
    }

    func testAcceptedOrderCannotBeFundedAgain() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let id = try await service.admit(
            walletId: walletId, requestId: nil, orderId: "order-1",
            address: "bcrt1qexample", amountSats: 1000, isMaxAmount: false
        )
        try await service.record(.accepted(txid: txid), attemptId: id)
        try await service.acknowledgeLocalFollowup(txid: txid)

        do {
            _ = try await service.admit(
                walletId: walletId, requestId: nil, orderId: "order-1",
                address: "bcrt1qexample", amountSats: 1000, isMaxAmount: false
            )
            XCTFail("Accepted order admitted a second funding payment")
        } catch let error as OnchainSendAttemptError {
            guard case .duplicate = error else { return XCTFail("Expected a duplicate-payment guard") }
        }
    }

    func testOutcomeWriteFailureRetainsPendingGuard() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let id = try await admit(service)
        store.failSave = true
        do {
            try await service.record(.accepted(txid: txid), attemptId: id)
            XCTFail("Outcome write unexpectedly succeeded")
        } catch {}
        XCTAssertEqual(store.snapshot().first?.status, .pending)
    }

    func testOnlyMatchingPreDispatchGuardCanBeCleared() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let id = try await admit(service)

        try await service.clearBeforeDispatch(attemptId: UUID())
        XCTAssertEqual(store.snapshot().first?.id, id)

        try await service.clearBeforeDispatch(attemptId: id)
        XCTAssertTrue(store.snapshot().isEmpty)

        let acceptedId = try await admit(service)
        try await service.record(.accepted(txid: txid), attemptId: acceptedId)
        try await service.clearBeforeDispatch(attemptId: acceptedId)
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
    }

    func testOnlyExactConfirmedTxidResolvesUnknownAttempt() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let id = try await admit(service)
        try await service.record(.unknown(txid: txid), attemptId: id)

        let unrelatedObserved = try await service.observeConfirmedTransaction(txid: String(repeating: "cd", count: 32))
        XCTAssertFalse(unrelatedObserved)
        XCTAssertEqual(store.snapshot().first?.status, .unknown)
        let exactObserved = try await service.observeConfirmedTransaction(txid: txid)
        XCTAssertTrue(exactObserved)
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
    }

    func testPostBroadcastReadFailurePreservesResultAndExactPendingContext() async throws {
        for retry in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let sender = PreparedAttemptNodeMock()
            var original: OnchainSendAttempt?
            if retry {
                _ = try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                           satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
                original = try XCTUnwrap(store.snapshot().first)
                sender.txid = String(repeating: "cd", count: 32)
            }
            sender.result = .accepted(txid: sender.txid)
            sender.onBroadcast = { store.failLoad = true }
            do {
                let result: OnchainSendResult = if let original {
                    try await service.retrySamePayment(using: sender,
                                                       context: .init(
                                                           attemptId: original.id,
                                                           walletId: original.walletId,
                                                           txid: original.txid
                                                       ),
                                                       satsPerVbyte: 2, authorize: { _, _ in })
                } else {
                    try await service.send(using: sender, address: "original", amountSats: sender.amount,
                                           satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
                }
                XCTAssertEqual(result, .accepted(txid: sender.txid))
                let context = try await service.pendingContext(txid: sender.txid)
                XCTAssertEqual(context?.attemptId, store.snapshot().first?.id)
                XCTAssertEqual(context?.walletId, store.snapshot().first?.walletId)
                XCTAssertEqual(context?.txid, sender.txid)
            } catch { XCTFail("Post-dispatch read failure escaped: \(error)") }
            store.failLoad = false
            let restarted = OnchainSendAttemptService(store: store)
            do {
                _ = try await restarted.send(using: sender, address: "other", amountSats: sender.amount,
                                             satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false)
                XCTFail("Restart released the original guard")
            } catch {}
            XCTAssertEqual(sender.broadcasts, retry ? 2 : 1)
        }
    }

    func testSendPreservesAcceptedWhenOutcomeStorageFailsAndRestartBlocksDispatch() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        do {
            let result = try await service.send(
                using: node, address: "bcrt1qexample", amountSats: 1000,
                satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false
            ) {
                store.failSave = true
            }
            guard case let .accepted(returnedTxid) = result else { return XCTFail("Lost known acceptance") }
            XCTAssertEqual(returnedTxid, txid)
        } catch {
            XCTFail("Known Accepted result became a generic error: \(error)")
        }
        XCTAssertEqual(node.calls, 1)
        XCTAssertEqual(store.snapshot().first?.status, .pending)
        XCTAssertEqual(store.snapshot().first?.txid, txid, "Prepared receipt must survive outcome-storage failure")
        XCTAssertFalse(store.snapshot().first?.recoveryContext?.inputs.isEmpty ?? true)
        store.failSave = false
        let restarted = OnchainSendAttemptService(store: store)
        do {
            _ = try await restarted.send(
                using: node, address: "bcrt1qother", amountSats: 2000,
                satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: true
            )
            XCTFail("Restart bypassed pending guard")
        } catch {}
        XCTAssertEqual(node.calls, 1)
    }

    func testCompletedOrdinarySendsDoNotAccumulateHistory() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        for _ in 0 ..< 50 {
            let id = try await admit(service)
            try await service.record(.accepted(txid: txid), attemptId: id)
            try await service.acknowledgeLocalFollowup(txid: txid)
            XCTAssertEqual(store.snapshot().count, 1, "Attempt guard grew into ordinary send history")
        }
        _ = try await admit(service)
        XCTAssertEqual(store.snapshot().count, 1)
    }

    func testCompletedOrdinaryGuardCanBeReplacedAcrossWallets() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let id = try await admit(service)
        try await service.record(.accepted(txid: txid), attemptId: id)
        do {
            _ = try await service.admit(
                walletId: "node-1", requestId: nil, orderId: nil,
                address: "bcrt1qother", amountSats: 2000, isMaxAmount: false
            )
            XCTFail("Incomplete accepted follow-up stopped guarding other wallets")
        } catch {}
        try await service.acknowledgeLocalFollowup(txid: txid)
        _ = try await service.admit(
            walletId: "node-1", requestId: nil, orderId: nil,
            address: "bcrt1qother", amountSats: 2000, isMaxAmount: false
        )
        XCTAssertEqual(store.snapshot().count, 1)
        XCTAssertEqual(store.snapshot().first?.walletId, "node-1")
        XCTAssertEqual(store.snapshot().first?.status, .pending)
    }

    func testWalletOrNodeChangeDuringCallbackDoesNotDispatch() async throws {
        for changeWalletIndex in [true, false] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let node = AttemptNodeMock(result: .accepted(txid: txid))
            do {
                _ = try await service.send(
                    using: node, address: "bcrt1qexample", amountSats: 1000,
                    satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false
                ) {
                    if changeWalletIndex {
                        node.currentWalletIndex = 1
                    } else {
                        node.dispatchNode = NSObject()
                    }
                }
                XCTFail("Dispatch used a different wallet or node after admission")
            } catch let error as OnchainSendAttemptError {
                guard case .preDispatch = error else { return XCTFail("Expected known pre-dispatch failure") }
            }
            XCTAssertEqual(node.calls, 0)
            XCTAssertTrue(store.snapshot().isEmpty, "Known pre-dispatch failure retained an attempt")
        }
    }

    func testAcceptedBlocksNewSendUntilMatchingDurableFollowup() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let id = try await admit(service)
        try await service.record(.accepted(txid: txid), attemptId: id)
        try await service.acknowledgeLocalFollowup(txid: String(repeating: "cd", count: 32))
        do { _ = try await admit(service); XCTFail("Accepted without follow-up admitted new send") } catch {}
        store.failSave = true
        do { try await service.acknowledgeLocalFollowup(txid: txid); XCTFail("Follow-up save should fail") } catch {}
        store.failSave = false
        let restarted = OnchainSendAttemptService(store: store)
        do { _ = try await admit(restarted); XCTFail("Restart lost incomplete follow-up") } catch {}
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, false)
        try await restarted.acknowledgeLocalFollowup(txid: txid)
        _ = try await admit(restarted)
        XCTAssertEqual(store.snapshot().count, 1)
    }

    func testAcceptedOrderResumesWithoutAnotherNodeCallAfterRestart() async throws {
        let store = MemoryAttemptStore()
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        let service = OnchainSendAttemptService(store: store)
        _ = try await send(service, node: node, orderId: "order-1")
        let restarted = OnchainSendAttemptService(store: store)
        let result = try await send(restarted, node: node, orderId: "order-1", isMaxAmount: true)
        guard case let .accepted(savedTxid) = result else { return XCTFail("Lost accepted prior result") }
        XCTAssertEqual(savedTxid, txid)
        XCTAssertEqual(node.calls, 1)
    }

    @MainActor
    func testActualSendSerializesFixedMaxAndTransferBeforeNodeDispatch() async {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let node = AttemptNodeMock(result: .unknown(txid: txid))
        node.preparedMiningFeeSats = 100
        let preparation = SuspendedOnchainPreparation()
        node.onPrepare = { await preparation.suspend() }
        node.onSend = { XCTAssertEqual(store.snapshot().first?.status, .pending) }
        let first = Task {
            try? await service.send(
                using: node, address: "bcrt1qexample", amountSats: 1000, satsPerVbyte: 1,
                utxosToSpend: nil, isMaxAmount: true, orderId: "order",
                transferContext: OnchainSendTransferContext(
                    clientBalanceSats: 900, txTotalSats: 1100,
                    preTransferOnchainSats: 1100, originalOrderFeeSats: 1000
                )
            )
        }
        await preparation.waitForStart()
        let request = OnchainSendRequestID(paymentRequestId: "new-request", counterparty: "merchant", billingPeriodStartsAt: nil)
        for unreadable in [false, true] {
            store.failLoad = unreadable
            do {
                _ = try await service.send(using: node, address: "new", amountSats: 2000, satsPerVbyte: 1,
                                           utxosToSpend: nil, isMaxAmount: false, requestId: request,
                                           beforeBroadcastAttempt: { XCTFail("Competing request was authorized") })
                XCTFail("Competing request was admitted")
            } catch {}
        }
        store.failLoad = false
        let competingSends = await withTaskGroup(of: Bool.self) { group in
            for index in 1 ..< 20 {
                group.addTask {
                    do {
                        _ = try await service.send(
                            using: node, address: "bcrt1qexample", amountSats: 1000, satsPerVbyte: 1,
                            utxosToSpend: nil, isMaxAmount: index % 2 == 0, orderId: index % 3 == 0 ? "order" : nil,
                            transferContext: index % 3 == 0 ? OnchainSendTransferContext(
                                clientBalanceSats: 900, txTotalSats: 1100,
                                preTransferOnchainSats: 1100, originalOrderFeeSats: 1000
                            ) : nil
                        )
                        return true
                    } catch { return false }
                }
            }
            var count = 0
            for await sent in group where sent {
                count += 1
            }
            return count
        }
        XCTAssertEqual(competingSends, 0)
        XCTAssertEqual(node.calls, 0, "Competing sends must be blocked before native dispatch")
        await preparation.release()
        let result = await first.value
        XCTAssertEqual(result, .unknown(txid: txid))
        XCTAssertEqual(node.calls, 1)
        XCTAssertEqual(store.snapshot().count, 1)
    }

    func testCallbackFailuresReleaseGuardWithoutDispatch() async throws {
        for error in [NodeError.NotRunning(message: "callback failure") as Error, CancellationError()] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let node = AttemptNodeMock(result: .accepted(txid: txid))
            do {
                _ = try await service.send(
                    using: node, address: "bcrt1qexample", amountSats: 1000,
                    satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false
                ) { throw error }
                XCTFail("Callback failure succeeded")
            } catch let error as OnchainSendAttemptError {
                guard case .preDispatch = error else { return XCTFail("Proven callback failure was not classified before dispatch") }
            }
            XCTAssertEqual(node.calls, 0)
            XCTAssertTrue(store.snapshot().isEmpty)
            _ = try await send(service, node: node)
            XCTAssertEqual(node.calls, 1, "Safe callback release must admit a later payment")
        }
    }

    func testCallbackReleaseWriteFailureRetainsGuardWithoutDispatch() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        do {
            _ = try await service.send(
                using: node, address: "bcrt1qexample", amountSats: 1000,
                satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false
            ) {
                store.failSave = true
                throw CancellationError()
            }
            XCTFail("Callback failure succeeded")
        } catch let error as OnchainSendAttemptError {
            guard case .unresolved = error else { return XCTFail("Release storage failure lost the guard") }
        }
        XCTAssertEqual(node.calls, 0)
        XCTAssertEqual(store.snapshot().first?.status, .pending)
        store.failSave = false
        do { _ = try await send(service, node: node); XCTFail("Uncleared guard allowed dispatch") } catch {}
        XCTAssertEqual(node.calls, 0)
    }

    func testOnlyNodePreDispatchErrorReleasesGuardAndSaveFailureRetainsIt() async throws {
        for failRelease in [false, true] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let node = AttemptNodeMock(result: .accepted(txid: txid))
            node.preparationError = NodeError.NotRunning(message: "not running")
            node.onPrepare = { store.failSave = failRelease }
            do { _ = try await send(service, node: node); XCTFail("Node error succeeded") } catch let error as OnchainSendAttemptError {
                if failRelease {
                    guard case .unresolved = error else { return XCTFail("Release write failure lost guard") }
                } else {
                    guard case .preDispatch = error else { return XCTFail("Proven pre-dispatch error not released") }
                }
            }
            XCTAssertEqual(store.snapshot().isEmpty, !failRelease)
        }
    }

    /// A journal that can't save the attempt before admission sends nothing, and says so as a pre-dispatch failure.
    /// One that can't be read stays unresolved: it may hold an earlier send.
    func testAJournalWriteFailureBeforeAdmissionIsAPreDispatchFailure() async throws {
        let store = MemoryAttemptStore()
        store.failSave = true
        let service = OnchainSendAttemptService(store: store)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        do {
            _ = try await send(service, node: node)
            XCTFail("a send the journal never admitted succeeded")
        } catch let OnchainSendAttemptError.preDispatch(error) {
            XCTAssertTrue(error is MemoryAttemptStoreError)
        }
        XCTAssertEqual(node.calls, 0)

        // Clearing an unsigned attempt left from before a restart is such a write too.
        let stale = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil,
            address: "bcrt1qstale", amountSats: 1000, isMaxAmount: false, status: .pending, txid: nil
        )
        let leftover = MemoryAttemptStore()
        try leftover.save([stale])
        leftover.failSave = true
        do {
            _ = try await send(OnchainSendAttemptService(store: leftover), node: node)
            XCTFail("a send the journal never admitted succeeded")
        } catch let OnchainSendAttemptError.preDispatch(error) {
            XCTAssertTrue(error is MemoryAttemptStoreError)
        }

        let unreadable = MemoryAttemptStore()
        unreadable.failLoad = true
        do {
            _ = try await send(OnchainSendAttemptService(store: unreadable), node: node)
            XCTFail("a send with an unreadable journal succeeded")
        } catch OnchainSendAttemptError.unresolved {}
        XCTAssertEqual(node.calls, 0)
    }

    func testGenericNodeWorkflowErrorsRetainGuard() async throws {
        for error in [MemoryAttemptStoreError.failed as Error, CancellationError()] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let node = AttemptNodeMock(result: .accepted(txid: txid))
            node.error = error
            let result = try await send(service, node: node)
            XCTAssertEqual(result, .unknown(txid: txid))
            XCTAssertEqual(store.snapshot().first?.status, .unknown)
        }
    }

    func testRejectedAndUnknownArePreservedWhenSavingTheirOutcomesFails() async throws {
        for result in [OnchainSendResult.rejected(txid: txid, reason: "non-final"), .unknown(txid: txid)] {
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store)
            let node = AttemptNodeMock(result: result)
            node.onSend = { store.failSave = true }
            let returned = try await send(service, node: node, isMaxAmount: true)
            XCTAssertEqual(returned, result)
            store.failSave = false
            let current = try await service.unresolvedAttempt(walletId: OnchainSendAttemptService.walletId(index: 0))
            XCTAssertEqual(current?.txid, txid)
            XCTAssertEqual(store.snapshot().first?.status, .pending)
            do { _ = try await send(service, node: node); XCTFail("In-memory outcome allowed new send") } catch {}
            XCTAssertEqual(node.calls, 1)
        }
    }

    private func send(
        _ service: OnchainSendAttemptService, node: AttemptNodeMock, orderId: String? = nil, isMaxAmount: Bool = false
    ) async throws -> OnchainSendResult {
        try await service.send(
            using: node, address: "bcrt1qexample", amountSats: 1000,
            satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: isMaxAmount, orderId: orderId
        )
    }

    private func admit(_ service: OnchainSendAttemptService) async throws -> UUID {
        try await service.admit(
            walletId: walletId,
            requestId: nil,
            orderId: nil,
            address: "bcrt1qexample",
            amountSats: 1000,
            isMaxAmount: false
        )
    }

    func testRestoredPaymentCanBeCancelledAfterAWipe() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        sender.result = .unknown(txid: sender.txid)
        _ = try await service.send(using: sender, address: "bcrt1qrequest", amountSats: sender.amount, satsPerVbyte: 2,
                                   utxosToSpend: nil, isMaxAmount: false,
                                   requestId: .init(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil),
                                   paymentIdentity: "payer")
        let attempt = try XCTUnwrap(store.snapshot().first)
        XCTAssertTrue(attempt.canBeAbandoned)
        let restoredService = OnchainSendAttemptService(store: MemoryAttemptStore())
        try await restoredService.restoreBackup(attempt)
        let restored = try await restoredService.blockingAttempt()
        XCTAssertEqual(restored?.restoredFromBackup, true)
        // The release transaction, not the restore marker, keeps a restored attempt safe to cancel.
        XCTAssertEqual(restored?.canBeAbandoned, true)
    }

    func testRestoreKeepsALocalReleaseApproval() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        sender.result = .unknown(txid: sender.txid)
        _ = try await service.send(using: sender, address: "bcrt1qrequest", amountSats: sender.amount, satsPerVbyte: 2,
                                   utxosToSpend: nil, isMaxAmount: false,
                                   requestId: .init(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil),
                                   paymentIdentity: "payer")
        let attempt = try XCTUnwrap(store.snapshot().first)
        let approved = try await service.approveRelease(attempt)
        let releasing = try await service.recordRelease(approved, txid: String(repeating: "77", count: 32))
        try await service.restoreBackup(attempt)
        XCTAssertEqual(store.snapshot(), [releasing])
    }

    func testRefusedBlocktankFundingCanBeReleased() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        sender.result = .rejected(txid: sender.txid, reason: "min relay fee not met")
        _ = try? await service.send(using: sender, address: "bcrt1qfunding", amountSats: sender.amount, satsPerVbyte: 2,
                                    utxosToSpend: nil, isMaxAmount: false, orderId: "order-1")
        let attempt = try XCTUnwrap(store.snapshot().first)
        XCTAssertTrue(attempt.isBlocktankFunding)
        // Retry original is refused while transfers are unavailable, so release is the only exit.
        XCTAssertTrue(attempt.canBeAbandoned)
        let approved = try await service.approveRelease(attempt)
        let releasing = try await service.recordRelease(approved, txid: String(repeating: "77", count: 32))
        try await service.abandonUnbroadcast(releasing)
        XCTAssertTrue(store.snapshot().isEmpty)
    }

    func testOnlyASavingsSendThatMayFundASparkExitCanBeReleased() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        sender.result = .unknown(txid: sender.txid)
        _ = try await service.send(using: sender, address: "bcrt1qordinary", amountSats: sender.amount,
                                   satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
        var attempt = try XCTUnwrap(store.snapshot().first)
        // An ordinary send is released only once a Spark exit no longer needs it (`SparkExitFundingRelease`).
        XCTAssertTrue(attempt.mayFundSparkExit)
        XCTAssertTrue(attempt.canBeAbandoned)
        attempt.sparkFunding = true
        XCTAssertFalse(attempt.mayFundSparkExit, "A Spark deposit funding is never a Spark exit's")
        XCTAssertFalse(attempt.canBeAbandoned)
    }
}

final class MemoryAttemptStore: OnchainSendAttemptStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var attempts: [OnchainSendAttempt] = []
    private var saveCount = 0
    var failLoad = false
    var failSave = false
    /// Lets one more save through, as when the app dies right after it.
    var failsAfterNextSave = false
    var whileLoading: @Sendable () -> Void = {}

    func load() throws -> [OnchainSendAttempt] {
        whileLoading()
        lock.lock()
        defer { lock.unlock() }
        if failLoad {
            throw MemoryAttemptStoreError.failed
        }
        return attempts
    }

    func save(_ attempts: [OnchainSendAttempt]) throws {
        lock.lock()
        defer { lock.unlock() }
        if failSave {
            throw MemoryAttemptStoreError.failed
        }
        saveCount += 1
        self.attempts = attempts
        if failsAfterNextSave {
            failsAfterNextSave = false
            failSave = true
        }
    }

    var saves: Int {
        lock.lock()
        defer { lock.unlock() }
        return saveCount
    }

    func snapshot() -> [OnchainSendAttempt] {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }
}

private enum MemoryAttemptStoreError: Error {
    case failed
}

final class AttemptNodeMock: OnchainSending {
    var currentWalletIndex = 0
    var dispatchNode: AnyObject = NSObject()
    var onchainDispatchNode: AnyObject? {
        dispatchNode
    }

    var calls = 0
    var result: OnchainSendResult
    var error: Error?
    var onSend: (() async throws -> Void)?

    init(result: OnchainSendResult) {
        self.result = result
    }

    var preparedMiningFeeSats: UInt64?
    var preparedRecipientAmountSats: UInt64?
    var preparationError: Error?
    var onPrepare: (() async throws -> Void)?

    func prepareOnchainSend(address: String, sats: UInt64, satsPerVbyte: UInt32,
                            utxosToSpend: [SpendableUtxo]?, isMaxAmount: Bool,
                            expectedWalletIndex: Int, expectedNode: AnyObject?) async throws -> PreparedOnchainSendDispatch
    {
        try await onPrepare?()
        if let preparationError {
            throw preparationError
        }
        let candidate: String = switch result {
        case let .accepted(txid), let .rejected(txid, _), let .unknown(txid): txid
        }
        return PreparedOnchainSendDispatch(txid: candidate,
                                           inputs: [OnchainSendInput(txid: String(repeating: "ef", count: 32), vout: 0)],
                                           recipientAmountSats: preparedRecipientAmountSats ?? sats, miningFeeSats: preparedMiningFeeSats)
        { _ in
            try await self.send(address: address, sats: sats, satsPerVbyte: satsPerVbyte, utxosToSpend: utxosToSpend,
                                isMaxAmount: isMaxAmount, expectedWalletIndex: expectedWalletIndex, expectedNode: expectedNode)
        }
    }

    func send(address: String, sats: UInt64, satsPerVbyte: UInt32, utxosToSpend: [SpendableUtxo]?,
              isMaxAmount: Bool, expectedWalletIndex: Int?, expectedNode: AnyObject?) async throws -> OnchainSendResult
    {
        calls += 1
        try await onSend?()
        if let error {
            throw error
        }
        return result
    }
}

final class PreparedAttemptNodeMock: OnchainSending {
    var currentWalletIndex = 0
    var dispatchNode = NSObject()
    var onchainDispatchNode: AnyObject? {
        dispatchNode
    }

    var txid = String(repeating: "ab", count: 32)
    var amount: UInt64 = 1234
    var miningFee: UInt64? = 500
    var inputs = [OnchainSendInput(txid: String(repeating: "ef", count: 32), vout: 0)]
    var preparations = 0
    var broadcasts = 0
    var legacyCalls = 0
    var lastAddress: String?
    var lastAmount: UInt64?
    var lastFeeRate: UInt32?
    var lastMax: Bool?
    var lastInputs: [OnchainSendInput]?
    var onBroadcast: (() async throws -> Void)?
    var onPrepare: (() async throws -> Void)?
    var result: OnchainSendResult?
    var spendable: Set<OnchainSendInput>?

    func spendableOnchainInputs() async throws -> Set<OnchainSendInput>? {
        spendable
    }

    var beforeNodeStop: (() async -> Void)?

    func beforeOnchainNodeStops(_ action: @escaping () async -> Void) {
        beforeNodeStop = action
    }

    func prepareOnchainSend(address: String, sats: UInt64, satsPerVbyte: UInt32,
                            utxosToSpend: [SpendableUtxo]?, isMaxAmount: Bool,
                            expectedWalletIndex: Int, expectedNode: AnyObject?) async throws -> PreparedOnchainSendDispatch
    {
        preparations += 1
        lastAddress = address
        lastAmount = sats
        lastFeeRate = satsPerVbyte
        lastMax = isMaxAmount
        lastInputs = utxosToSpend?.map { OnchainSendInput(txid: $0.outpoint.txid, vout: $0.outpoint.vout) }
        try await onPrepare?()
        let candidateId = txid
        return PreparedOnchainSendDispatch(txid: candidateId, inputs: inputs, recipientAmountSats: amount,
                                           miningFeeSats: miningFee)
        { beforeSubmission in
            do {
                try beforeSubmission()
            } catch {
                throw PreparedOnchainSendNotSubmitted(underlying: error)
            }
            self.broadcasts += 1
            try await self.onBroadcast?()
            return self.result ?? .unknown(txid: candidateId)
        }
    }

    func send(address: String, sats: UInt64, satsPerVbyte: UInt32, utxosToSpend: [SpendableUtxo]?, isMaxAmount: Bool,
              expectedWalletIndex: Int?, expectedNode: AnyObject?) async throws -> OnchainSendResult
    {
        legacyCalls += 1
        return .unknown(txid: txid)
    }
}

private final class SavingFollowup: OnchainSendLocalFollowupHandling, @unchecked Sendable {
    var saved: [OnchainSendAttempt] = []
    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        saved.append(attempt)
        let txid = try XCTUnwrap(attempt.txid)
        return OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .sent, txId: txid, value: attempt.amountSats, fee: 100, feeRate: 1,
            address: attempt.address, confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: 1, updatedAt: 1, seenAt: 1
        )
    }
}

private final class CapturingWinningFeeFollowup: OnchainSendLocalFollowupHandling {
    var attempt: OnchainSendAttempt?
    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        self.attempt = attempt
        throw OnchainSendAttemptError.localFollowupNotSaved
    }
}

private actor SuspendedOrdinaryFollowup: OnchainSendLocalFollowupHandling {
    private var calls = 0
    private var started: CheckedContinuation<Void, Never>?
    private var suspended: CheckedContinuation<Void, Never>?

    func waitForStart() async {
        if calls > 0 {
            return
        }
        await withCheckedContinuation { started = $0 }
    }

    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        calls += 1
        if calls == 1 {
            started?.resume()
            started = nil
            await withCheckedContinuation { suspended = $0 }
        }
        throw OnchainSendAttemptError.localFollowupNotSaved
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }

    func callCount() -> Int {
        calls
    }
}

private actor SuspendedOnchainPreparation {
    private var hasStarted = false
    private var started: CheckedContinuation<Void, Never>?
    private var suspended: CheckedContinuation<Void, Never>?

    func waitForStart() async {
        if hasStarted {
            return
        }
        await withCheckedContinuation { started = $0 }
    }

    func suspend() async {
        hasStarted = true
        started?.resume()
        started = nil
        await withCheckedContinuation { suspended = $0 }
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}
