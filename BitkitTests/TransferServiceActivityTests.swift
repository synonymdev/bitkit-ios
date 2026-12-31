@testable import Bitkit
import BitkitCore
import Combine
import LDKNode
import Paykit
import SwiftUI
import XCTest

/// Regression coverage for the hardware-wallet pending transfer activity. `OnchainActivity.channelId`
/// must hold the LDK `channelId.description` (BOLT id) — it is matched that way by
/// `ActivityItemViewModel.loadLinkedOrder` — never the Blocktank order's short channel id. Storing the
/// SCID there breaks the channel lookup; the correct BOLT id is set later by
/// `markOnchainActivityAsTransfer` during `syncTransferStates`.
///
/// App types are `Bitkit.`-qualified because some services are also compiled into the test target,
/// so unqualified names would resolve to the duplicate and mismatch `Bitkit.TransferService`.
final class TransferServiceActivityTests: XCTestCase {
    /// Unique per run: `NSTemporaryDirectory()` is shared with every other suite that calls
    /// `initDb`, and `init_db` creates blocktank.db alongside activity.db, which none of them
    /// cleaned up.
    private let testDbPath = FileManager.default.temporaryDirectory
        .appendingPathComponent("TransferServiceActivityTests-\(UUID().uuidString)", isDirectory: true).path
    private let activity = Bitkit.CoreService.shared.activity
    private var transferDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        transferDefaults = try makeIsolatedDefaults()
        guardAppDefaults("transfers")
        snapshotAppDefaults("activityDetachedContacts")
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(atPath: testDbPath, withIntermediateDirectories: true)
        _ = try initDb(basePath: testDbPath)
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }

    override func tearDown() async throws {
        try await super.tearDown()
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(atPath: testDbPath)
    }

    private func paymentRequestRecord(
        endpoints: [String] = [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue],
        paymentProofs: [PaymentProofRecord] = [],
        paymentRequestId: String = "550e8400-e29b-41d4-a716-446655440000",
        state: PaymentRequestLifecycleState = .proposed,
        recurrence: PaymentRequestRecurrence? = nil
    ) throws -> PaymentRequestRecord {
        try PaymentRequestRecord(
            counterparty: "pubky" + String(repeating: "y", count: 52),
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
                paymentReference: PaymentReference(text: "invoice-123"),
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

    private var recorder: NodeRemovalRecorder {
        NodeRemovalRecorder(defaults: transferDefaults, sources: .init(orders: { [] }))
    }

    private func makeService() -> Bitkit.TransferService {
        Bitkit.TransferService(
            storage: Bitkit.TransferStorage(defaults: transferDefaults),
            recorder: recorder
        )
    }

    @MainActor
    private func makeWallet(attempts: OnchainSendAttemptService, backend: any OnchainBackend = OnchainWallets.sending) -> WalletViewModel {
        WalletViewModel(
            onchainBackend: backend, transferService: makeService(), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), onchainAttemptService: attempts
        )
    }

    func testConcurrentTransferCreationKeepsEveryRecord() async throws {
        let service = makeService()
        let ids = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0 ..< 20 {
                group.addTask {
                    try await service.createTransfer(
                        type: .coopClose,
                        amountSats: 1000,
                        channelId: "channel-\(index)"
                    )
                }
            }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }

        let stored = try Bitkit.TransferStorage(defaults: transferDefaults).getAll()
        XCTAssertEqual(Set(stored.map(\.id)), ids)
        XCTAssertEqual(stored.count, 20)
    }

    func testOrdinaryResolutionBeforePendingInitializationRestoresExactDurableResult() async throws {
        for rejected in [false, true] {
            let store = MemoryAttemptStore()
            let txid = String(repeating: rejected ? "cd" : "ab", count: 32)
            let node = AttemptNodeMock(result: rejected ? .rejected(txid: txid, reason: "fixture") : .unknown(txid: txid))
            let service = OnchainSendAttemptService(store: store)
            _ = try await service.send(using: node, address: "bcrt1qoriginal", amountSats: 4321,
                                       satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                       followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100))
            let original = try XCTUnwrap(store.snapshot().first)
            let route = await SendConfirmationView.onchainPendingRoute(txid: txid, requestId: nil, using: service)
            guard case let .onchainPending(context) = route else { return XCTFail("Original send did not retain its Pending identity") }
            XCTAssertEqual(context.attemptId, original.id)
            // Exact native observation and its Passthrough publication precede Pending initialization.
            _ = try await service.resumeAcceptedOrdinarySend(walletId: original.walletId, observedTxid: txid)
            XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
            let restarted = OnchainSendAttemptService(store: store)
            let loaded = try await SendPendingScreen.loadOrdinaryPending(using: restarted, context: context, walletId: "node:now-selected-other")
            XCTAssertEqual(loaded.attempt?.id, original.id)
            XCTAssertEqual(loaded.resolution?.txid, txid)
            XCTAssertEqual(loaded.resolution?.amountSats, 4321)
            XCTAssertEqual(node.calls, 1, "Pending recovery dispatched another payment")
        }
    }

    @MainActor
    func testStartupAcceptedResolutionBeforePendingInitializationRetainsOriginalContext() async throws {
        let store = MemoryAttemptStore()
        let txid = String(repeating: "ac", count: 32)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        let service = OnchainSendAttemptService(store: store)
        _ = try await service.send(using: node, address: "bcrt1qoriginal", amountSats: 4321,
                                   satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                   followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100))
        let original = try XCTUnwrap(store.snapshot().first)
        let retained = try await service.unresolvedAttempt(walletId: original.walletId)
        let route = try SendSheet.acceptedOrdinaryStartupRoute(attempt: XCTUnwrap(retained))
        // The activity event publishes and durably acknowledges before Pending subscribes/initializes.
        _ = try await service.resumeAcceptedOrdinarySend(walletId: original.walletId)
        let context: OnchainSendPendingContext? = if case let .onchainPending(value) = route {
            value
        } else {
            nil
        }
        let restarted = OnchainSendAttemptService(store: store)
        let loaded = try await SendPendingScreen.loadOrdinaryPending(
            using: restarted, context: context, walletId: "node:now-selected-other"
        )
        XCTAssertEqual(context?.attemptId, original.id)
        XCTAssertEqual(context?.walletId, original.walletId)
        XCTAssertEqual(context?.txid, txid)
        XCTAssertEqual(loaded.attempt?.id, original.id)
        XCTAssertEqual(loaded.resolution?.txid, txid)
        XCTAssertEqual(loaded.resolution?.amountSats, 4321)
        XCTAssertEqual(node.calls, 1, "Startup recovery dispatched another payment")
    }

    func testPendingInitializationRejectsOldCompletedAndReplacementContexts() async throws {
        let store = MemoryAttemptStore()
        let txid = String(repeating: "ab", count: 32)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        let service = OnchainSendAttemptService(store: store)
        _ = try await service.send(using: node, address: "bcrt1qoriginal", amountSats: 4321,
                                   satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                   followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100))
        let original = try XCTUnwrap(store.snapshot().first)
        let startupRoute = await SendSheet.acceptedOrdinaryStartupRoute(attempt: original)
        guard case let .onchainPending(startupContext) = startupRoute else {
            return XCTFail("Startup lost the original retained identity")
        }
        _ = try await service.resumeAcceptedOrdinarySend(walletId: original.walletId)
        let noContext = try await SendPendingScreen.loadOrdinaryPending(using: service, context: nil, walletId: original.walletId)
        XCTAssertNil(noContext.resolution, "Old completed result satisfied a new unsent Pending")
        let unsentRoute = await SendConfirmationView.onchainPendingRoute(requestId: nil, using: service)
        guard case .pending = unsentRoute else { return XCTFail("New unsent route acquired an earlier completed attempt") }
        let contexts = [
            OnchainSendPendingContext(attemptId: UUID(), walletId: original.walletId, txid: txid),
            OnchainSendPendingContext(attemptId: original.id, walletId: "node:other", txid: txid),
            OnchainSendPendingContext(attemptId: original.id, walletId: original.walletId, txid: String(repeating: "ef", count: 32)),
        ]
        for context in contexts {
            let loaded = try await SendPendingScreen.loadOrdinaryPending(using: service, context: context, walletId: original.walletId)
            XCTAssertNil(loaded.resolution)
        }
        _ = try await service.send(using: node, address: "bcrt1qreplacement", amountSats: 9999,
                                   satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false)
        let stale = startupContext
        let replacement = try await SendPendingScreen.loadOrdinaryPending(using: service, context: stale, walletId: original.walletId)
        XCTAssertNil(replacement.resolution, "Replacement attempt used the earlier Pending identity")
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, false)
        XCTAssertEqual(node.calls, 2)
    }

    @MainActor
    func testPendingResumeShowsTheEarlierPaymentAsSentAndLeavesTheNewUnsentAmount() async throws {
        let store = MemoryAttemptStore()
        let txid = String(repeating: "ab", count: 32)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        let original = OnchainSendAttemptService(store: store)
        _ = try await original.send(
            using: node, address: "bcrt1qoriginal", amountSats: 4321, satsPerVbyte: 2,
            utxosToSpend: nil, isMaxAmount: false,
            followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100)
        )
        let restarted = OnchainSendAttemptService(store: store)
        do {
            _ = try await restarted.send(
                using: node, address: "bcrt1qnew-unsent", amountSats: 9999,
                satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false
            )
            XCTFail("New ordinary payment reused old acceptance")
        } catch {}
        let wallet = makeWallet(attempts: restarted)
        wallet.sendAmountSats = 9999
        var path: [SendRoute] = []
        let resolutionReady = expectation(description: "Actual Pending task durably finishes original activity")
        let subscription = OnchainSendAttemptService.localResolutionPublisher.sink { resolution in
            if resolution.txid == txid {
                resolutionReady.fulfill()
            }
        }
        defer { subscription.cancel() }
        let view = SendPendingScreen(
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: nil,
            routingCacheResetAttempted: false, attemptService: restarted,
            navigationPath: Binding(get: { path }, set: { path = $0 })
        )
        .environment(PaykitPaymentRequestManager())
        .environmentObject(CurrencyViewModel())
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(ActivityListViewModel())
        .environmentObject(AppViewModel())
        .environmentObject(NavigationViewModel())
        .environmentObject(PubkyProfileManager())
        .environmentObject(SheetViewModel())
        .environmentObject(wallet)
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await fulfillment(of: [resolutionReady], timeout: 5)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(
            path, [.recoveredSuccess(paymentId: txid, walletId: Bitkit.WalletScope.default, requestId: nil, isOwnPayment: false)],
            "Sent is the earlier payment's and says so"
        )
        XCTAssertEqual(wallet.sendAmountSats, 9999, "Original resume overwrote the new payment's amount")
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
        XCTAssertEqual(node.calls, 1)
        let saved = try await activity.getOnchainActivityByTxId(txid: txid)
        XCTAssertEqual(saved?.value, 4321)
    }

    @MainActor
    func testVisiblePendingRecoversAcceptedFundingWithoutCompletionEvent() async throws {
        let store = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: store)
        let walletId = OnchainSendAttemptService.walletId(index: 0)
        let txid = String(repeating: "ab", count: 32)
        let id = try await attempts.admit(
            walletId: walletId, requestId: nil, orderId: "original-lost-event-order",
            address: "bcrt1qoriginal", amountSats: 1200, isMaxAmount: true,
            followupContext: OnchainSendFollowupContext(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 100),
            transferContext: OnchainSendTransferContext(clientBalanceSats: 1000, txTotalSats: 1300,
                                                        preTransferOnchainSats: 1300, originalOrderFeeSats: 200)
        )
        try await attempts.record(.unknown(txid: txid), attemptId: id)
        let wallet = makeWallet(attempts: attempts)
        var path: [SendRoute] = []
        let context = OnchainSendPendingContext(attemptId: id, walletId: walletId, txid: txid)
        let view = SendPendingScreen(
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: nil,
            routingCacheResetAttempted: false, attemptService: attempts, ordinaryPendingContext: context,
            navigationPath: Binding(get: { path }, set: { path = $0 })
        )
        .environment(PaykitPaymentRequestManager())
        .environmentObject(CurrencyViewModel())
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(ActivityListViewModel())
        .environmentObject(AppViewModel())
        .environmentObject(NavigationViewModel())
        .environmentObject(PubkyProfileManager())
        .environmentObject(SheetViewModel())
        .environmentObject(wallet)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(PaykitPaymentActivity.shared.shouldDeferRefresh, "Idle Pending must leave discovery and recovery available")
        // Store the positive original result after initialization, without delivering a
        // native callback or a completion event to the already-visible Pending screen.
        _ = try await attempts.observeConfirmedTransaction(txid: txid)
        for _ in 0 ..< 12 {
            if store.snapshot().first?.localFollowupComplete == true {
                break
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true,
                       "Visible Pending never reloaded the durable accepted original")
        let saved = try await activity.getOnchainActivityByTxId(txid: txid)
        XCTAssertEqual(saved?.txId, txid)
        XCTAssertEqual(saved?.isTransfer, true)
        XCTAssertTrue(try makeService().getActiveTransfers().isEmpty, "Blocktank opens no channel, so no transfer is tracked")
        let blocking = try await attempts.blockingAttempt()
        XCTAssertNil(blocking, "An accepted funding must not block later sends")
        XCTAssertTrue(path.isEmpty, "Funding recovery must not mark a new unsent payment successful")
        XCTAssertFalse(PaykitPaymentActivity.shared.shouldDeferRefresh)
    }

    @MainActor
    func testHardwareShopCandidateDoesNotCreateSentActivityUntilVerified() async throws {
        let requestId = PaykitPaymentRequest.ID(
            paymentRequestId: UUID().uuidString, counterparty: "pubky" + String(repeating: "y", count: 52),
            billingPeriodStartsAt: nil
        )
        let walletId = "trezor:original-ios-wallet"
        for (index, request, verified) in [(0, Optional(requestId), false), (1, Optional(requestId), true), (2, nil, false)] {
            let txid = String(repeating: ["ab", "cd", "ef"][index], count: 32)
            let result = HwFundingBroadcastResult(txId: txid, miningFeeSats: 100, feeRate: 2, totalSpent: 1334)
            await HwSendSignView.recordPaymentResult(
                result, walletId: walletId, address: "bcrt1qoriginal", amount: 1234,
                contactPublicKey: requestId.counterparty, tags: ["original tag"], requestId: request, proofVerified: verified
            )
            let sent = try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
            if request != nil, !verified {
                XCTAssertNil(sent, "The local hardware txid must not become Sent activity without positive observation")
                let metadata = try await ServiceQueue.background(.core) {
                    try BitkitCore.getPreActivityMetadata(walletId: walletId, searchKey: txid, searchByAddress: false)
                }
                XCTAssertEqual(metadata?.walletId, walletId)
                XCTAssertEqual(metadata?.txId, txid)
                XCTAssertEqual(metadata?.address, "bcrt1qoriginal")
                XCTAssertEqual(metadata?.tags, ["original tag"])
                // A later positive observation resumes this exact result and existing metadata.
                await HwSendSignView.recordPaymentResult(
                    result, walletId: walletId, address: "bcrt1qoriginal", amount: 1234,
                    contactPublicKey: requestId.counterparty, tags: ["original tag"], requestId: request, proofVerified: true
                )
            }
            let completed = try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
            XCTAssertEqual(completed?.walletId, walletId)
            XCTAssertEqual(completed?.txId, txid)
            XCTAssertEqual(completed?.value, 1234)
            XCTAssertEqual(completed?.fee, 100)
        }
    }

    @MainActor
    func testDelayedHardwareProofRestoresOriginalSentActivityTagsAndReopenedPending() async throws {
        let identity = "pubky" + String(repeating: "z", count: 52)
        let requestId = PaykitPaymentRequest.ID(
            paymentRequestId: UUID().uuidString, counterparty: "pubky" + String(repeating: "y", count: 52),
            billingPeriodStartsAt: nil
        )
        let walletId = "trezor:original-ios-wallet"
        let txid = String(repeating: "ab", count: 32)
        let result = HwFundingBroadcastResult(txId: txid, miningFeeSats: 100, feeRate: 2, totalSpent: 1334)
        await HwSendSignView.recordPaymentResult(
            result, walletId: walletId, address: "bcrt1qoriginal", amount: 1234,
            contactPublicKey: requestId.counterparty, tags: ["original tag"], requestId: requestId, proofVerified: false
        )
        let proof = PendingPaykitPaymentProof(
            identity: identity, requestId: requestId, paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue,
            kind: .onchain, paymentStarted: true, paymentIdentifier: txid, proofData: nil,
            onchainAddress: "bcrt1qoriginal", onchainAmountSats: 1234, onchainWalletId: walletId
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [])
        let lookup = PaymentProofHardwareLookup(result: .success(TransactionDetail(
            txid: txid, received: 0, sent: 1334, net: -1334, amount: 1234, fee: 100, direction: .sent,
            blockHeight: nil, timestamp: nil, confirmations: 0, inputs: [], outputs: [], size: 112, vsize: 112, weight: 448, feeRate: 2
        )))
        let service = PaykitPaymentProofService(
            sdk: sdk, store: store, hardwareTransactionLookup: lookup,
            attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in }, logWarning: { _ in }
        )
        await service.reconcile()
        let sent = try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
        XCTAssertEqual(sent?.txId, txid)
        XCTAssertEqual(sent?.walletId, walletId)
        XCTAssertEqual(sent?.value, 1234)
        XCTAssertEqual(sent?.fee, 100)
        XCTAssertEqual(sent?.contact, PubkyPublicKeyFormat.normalized(requestId.counterparty))
        let tags = try await activity.tags(forActivity: txid, walletId: walletId)
        XCTAssertEqual(tags, ["original tag"])
        await service.consumeOnchainPaymentResolution(
            .init(identity: identity, requestId: requestId, transactionId: txid, walletId: walletId),
            activeIdentity: identity
        )
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()))
        wallet.sendAmountSats = 9999
        let profile = PubkyProfileManager()
        profile.publicKey = identity
        var path: [SendRoute] = []
        let view = SendPendingScreen(
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: requestId,
            routingCacheResetAttempted: false, hardwareWalletId: walletId, hardwareTransactionId: txid,
            hardwarePaymentIdentity: identity, proofService: service,
            navigationPath: Binding(get: { path }, set: { path = $0 })
        )
        .environment(PaykitPaymentRequestManager())
        .environmentObject(CurrencyViewModel()).environmentObject(SettingsViewModel.shared)
        .environmentObject(ActivityListViewModel()).environmentObject(AppViewModel())
        .environmentObject(NavigationViewModel()).environmentObject(profile)
        .environmentObject(SheetViewModel()).environmentObject(wallet)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0 ..< 30 where path.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(
            path,
            [.recoveredSuccess(paymentId: txid, walletId: walletId, requestId: requestId)],
            "Consumed publisher must not strand durable verified Pending"
        )
        XCTAssertEqual(wallet.sendAmountSats, 9999)
    }

    @MainActor
    func testRecoveredSuccessUsesOriginalWalletActivityWithoutReadingTheNewDraft() async throws {
        let txid = String(repeating: "ab", count: 32)
        let originalWallet = "trezor:original-ios-wallet"
        let otherWallet = WalletScope.default
        for (walletId, amount) in [(originalWallet, UInt64(10000)), (otherWallet, UInt64(30000))] {
            try await activity.insert(.onchain(OnchainActivity(
                walletId: walletId, id: txid, txType: .sent, txId: txid, value: amount, fee: 143, feeRate: 1,
                address: "bcrt1qoriginal", confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [],
                isTransfer: false, doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil,
                contact: nil, createdAt: 1, updatedAt: 1, seenAt: 1
            )))
        }
        for index in 0 ..< 51 {
            try await activity.insert(.onchain(OnchainActivity(
                walletId: originalWallet, id: "newer-\(index)", txType: .sent, txId: "newer-\(index)", value: 500,
                fee: 143, feeRate: 1, address: "bcrt1qnewer", confirmed: false, timestamp: UInt64(index + 100),
                isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: nil,
                channelId: nil, transferTxId: nil, contact: nil, createdAt: UInt64(index + 100),
                updatedAt: UInt64(index + 100), seenAt: UInt64(index + 100)
            )))
        }
        let newest = try await activity.get(filter: .all, limit: 50, walletId: originalWallet)
        XCTAssertFalse(newest.contains { item in
            guard case let .onchain(onchain) = item else { return false }
            return onchain.txId == txid
        }, "Fixture must exercise recovery outside the newest activity page")
        do {
            _ = try await SendSuccess.findRecoveredActivity(paymentId: txid, walletId: "trezor:absent")
            XCTFail("Recovery crossed wallet scope")
        } catch {}
        do {
            _ = try await SendSuccess.findRecoveredActivity(paymentId: "absent", walletId: originalWallet)
            XCTFail("Recovery used another transaction")
        } catch {}
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()))
        wallet.sendAmountSats = 20000
        var draftReads = 0
        func draftAmount() -> Int? {
            draftReads += 1
            return wallet.sendAmountSats.map(Int.init)
        }
        XCTAssertNil(SendSuccess.displayAmountSats(isRecoveredPayment: true, activity: nil, draftAmount: draftAmount()))
        for (walletId, expected) in [(originalWallet, 10000), (otherWallet, 30000)] {
            let original = try await SendSuccess.findRecoveredActivity(paymentId: txid, walletId: walletId)
            XCTAssertEqual(SendSuccess.displayAmountSats(isRecoveredPayment: true, activity: original, draftAmount: draftAmount()), expected)
        }
        XCTAssertEqual(draftReads, 0, "Recovery must not read another request's draft, even before activity is available")
        XCTAssertEqual(wallet.sendAmountSats, 20000)
        XCTAssertEqual(SendSuccess.displayAmountSats(isRecoveredPayment: false, activity: nil, draftAmount: draftAmount()), 20000)
        XCTAssertEqual(draftReads, 1, "Ordinary and Quickpay success retain their existing display amount")
    }

    @MainActor
    func testHardwarePendingNavigatesBeforeAcknowledgementAndRejectsOtherContexts() async throws {
        let identity = "pubky" + String(repeating: "z", count: 52)
        let requestId = PaykitPaymentRequest.ID(
            paymentRequestId: UUID().uuidString, counterparty: "pubky" + String(repeating: "y", count: 52), billingPeriodStartsAt: nil
        )
        let walletId = "trezor:original-ios-wallet"
        let txid = String(repeating: "ab", count: 32)
        let request = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(
            endpoints: [PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue], paymentRequestId: requestId.paymentRequestId
        ), now: Date()))
        var proof = PendingPaykitPaymentProof(
            identity: identity, requestId: requestId, paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue,
            kind: .onchain, paymentStarted: true, paymentIdentifier: txid, proofData: txid,
            onchainAddress: "bcrt1qoriginal", onchainAmountSats: 1234, onchainWalletId: walletId,
            onchainAcceptanceVerified: true, onchainLocalFollowupComplete: true
        )
        proof.onchainResolutionAwaitingConsumption = true
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [])
        let service = PaykitPaymentProofService(
            sdk: sdk, store: store, hardwareTransactionLookup: PaymentProofHardwareLookup(result: .failure(CancellationError())),
            attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in }, logWarning: { _ in }
        )
        await service.reconcile()
        await sdk.suspendIdentityStatus()
        await sdk.setIdentityAvailable(false)
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()))
        let otherIdentity = "pubky" + String(repeating: "x", count: 52)
        let contexts = [(otherIdentity, walletId, txid), (identity, "trezor:other", txid),
                        (identity, walletId, String(repeating: "cd", count: 32)), (identity, walletId, txid)]
        for (index, context) in contexts.enumerated() {
            let isOriginalContext = index == contexts.count - 1
            if isOriginalContext {
                await service.consumeOnchainPaymentResolution(
                    .init(identity: identity, requestId: requestId, transactionId: txid, walletId: walletId), activeIdentity: nil
                )
            }
            let profile = PubkyProfileManager()
            profile.publicKey = context.0
            var path: [SendRoute] = []
            var navigatedOnMainThread = true
            let navigation = expectation(description: "Hardware resolution navigates only its original context")
            navigation.isInverted = !isOriginalContext
            let view = SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: requestId,
                routingCacheResetAttempted: false, hardwareWalletId: context.1, hardwareTransactionId: context.2,
                hardwarePaymentIdentity: identity, proofService: service, navigationPath: Binding(get: { path }, set: {
                    navigatedOnMainThread = Thread.isMainThread
                    path = $0
                    navigation.fulfill()
                })
            )
            .environment(PaykitPaymentRequestManager())
            .environmentObject(CurrencyViewModel()).environmentObject(SettingsViewModel.shared)
            .environmentObject(ActivityListViewModel()).environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel()).environmentObject(profile)
            .environmentObject(SheetViewModel()).environmentObject(wallet)
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = UIHostingController(rootView: view)
            window.isHidden = false
            if isOriginalContext {
                let completed = await service.completeHardwareOnchainPayment(request, paymentIdentity: identity, walletId: walletId, txid: txid)
                XCTAssertTrue(completed)
            }
            await fulfillment(of: [navigation], timeout: 2)
            XCTAssertEqual(path, isOriginalContext ? [.recoveredSuccess(paymentId: txid, walletId: walletId, requestId: requestId)] : [])
            XCTAssertTrue(navigatedOnMainThread)
            window.isHidden = true
            window.rootViewController = nil
        }
        let beforeAcknowledgement = await store.snapshot()
        XCTAssertEqual(beforeAcknowledgement, [proof])
        func hasPendingAcknowledgement() -> Bool {
            var pending = false
            let observation = PaykitPaymentProofService.onchainPaymentResolutionPublisher.sink {
                if $0.requestId == requestId, $0.identity == identity, $0.walletId == walletId, $0.transactionId == txid {
                    pending = true
                }
            }
            observation.cancel()
            return pending
        }
        XCTAssertTrue(hasPendingAcknowledgement())
        await sdk.resumeIdentityStatus()
        let acknowledgementFinished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !hasPendingAcknowledgement()
        }, object: nil)
        await fulfillment(of: [acknowledgementFinished], timeout: 2)
        let afterFailedAcknowledgement = await store.snapshot()
        XCTAssertEqual(afterFailedAcknowledgement, [proof], "Unavailable SDK identity must retain the durable proof and acknowledgement")
    }

    @MainActor
    func testHardwareProofSubmissionRetryPreservesContactEdits() async throws {
        let identity = "pubky" + String(repeating: "z", count: 52)
        let original = "pubky" + String(repeating: "y", count: 52)
        let reassigned = "pubky" + String(repeating: "x", count: 52)
        for (index, editedContact) in [String?.none, Optional(reassigned)].enumerated() {
            let requestId = PaykitPaymentRequest.ID(paymentRequestId: UUID().uuidString, counterparty: original,
                                                    billingPeriodStartsAt: nil)
            let walletId = "trezor:original-ios-wallet"
            let txid = String(repeating: index == 0 ? "ab" : "cd", count: 32)
            let store = PaymentProofMemoryStore()
            await store.seed([PendingPaykitPaymentProof(identity: identity, requestId: requestId,
                                                        paymentAppId: "bitkit",
                                                        paymentEndpointIdentifier: PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue,
                                                        kind: .onchain,
                                                        paymentStarted: true, paymentIdentifier: txid, proofData: nil,
                                                        onchainAddress: "bcrt1qoriginal",
                                                        onchainAmountSats: 1234, onchainWalletId: walletId)])
            let sdk = try PaymentProofSdkMock(identity: identity, records: [paymentRequestRecord(
                endpoints: [PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue], paymentRequestId: requestId.paymentRequestId
            )])
            await sdk.setSubmissionFailure(true)
            let lookup = PaymentProofHardwareLookup(result: .success(TransactionDetail(
                txid: txid, received: 0, sent: 1334, net: -1334, amount: 1234, fee: 100, direction: .sent,
                blockHeight: nil, timestamp: nil, confirmations: 0, inputs: [], outputs: [], size: 112, vsize: 112, weight: 448, feeRate: 2
            )))
            func service() -> PaykitPaymentProofService {
                PaykitPaymentProofService(sdk: sdk, store: store, hardwareTransactionLookup: lookup,
                                          attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in },
                                          logWarning: { _ in })
            }
            await service().reconcile()
            let sent = try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
            XCTAssertEqual(sent?.contact, PubkyPublicKeyFormat.normalized(original))
            let completedProofs = await store.snapshot()
            XCTAssertEqual(completedProofs.first?.onchainLocalFollowupComplete, true)
            let failedSubmissions = await sdk.submissionCount()
            XCTAssertEqual(failedSubmissions, 1, "Fixture must exercise actual failed SDK submission after local follow-up")
            try await activity.setContact(editedContact, forActivity: txid, walletId: walletId)
            await service().reconcile() // restart after SDK failure; original durable proof retained
            let saved = try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
            XCTAssertEqual(
                saved?.contact,
                editedContact.flatMap(PubkyPublicKeyFormat.normalized),
                "Proof delivery retry overwrote a later Details contact edit"
            )
            let retrySubmissions = await sdk.submissionCount()
            XCTAssertEqual(retrySubmissions, 2)
            let lookups = await lookup.calls()
            XCTAssertEqual(lookups.count, 1, "Verified proof delivery retry must not repeat transaction observation or payment")
        }
    }

    @MainActor
    func testReceivedEventPreservesCompletedOrdinaryContactEdits() async throws {
        let original = "pubky" + String(repeating: "y", count: 52)
        let reassigned = "pubky" + String(repeating: "x", count: 52)
        for (index, editedContact) in [String?.none, Optional(reassigned)].enumerated() {
            let store = MemoryAttemptStore()
            let txid = String(repeating: index == 0 ? "ab" : "cd", count: 32)
            let node = AttemptNodeMock(result: .accepted(txid: txid))
            let attempts = OnchainSendAttemptService(store: store)
            _ = try await attempts.send(using: node, address: "bcrt1qoriginal", amountSats: 4321, satsPerVbyte: 2,
                                        utxosToSpend: nil, isMaxAmount: false,
                                        followupContext: OnchainSendFollowupContext(
                                            feeSats: 123,
                                            feeRate: 2,
                                            tags: [],
                                            contact: original,
                                            createdAt: 100
                                        ))
            _ = try await attempts.resumeAcceptedOrdinarySend(walletId: OnchainSendAttemptService.walletId(index: node.currentWalletIndex))
            XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
            try await activity.setContact(editedContact, forActivity: txid)
            let wallet = makeWallet(attempts: OnchainSendAttemptService(store: store))
            await wallet.onchainRouterActions(notice: { _ in }).settle([txid.uppercased()])
            let saved = try await activity.getOnchainActivityByTxId(txid: txid)
            XCTAssertEqual(
                saved?.contact,
                editedContact.flatMap(PubkyPublicKeyFormat.normalized),
                "Delayed native event overwrote a later Details contact edit"
            )
            XCTAssertEqual(node.calls, 1, "Completed follow-up must not dispatch another payment")
            withExtendedLifetime(wallet) {}
        }
    }

    @MainActor
    func testHardwarePendingSkipsSavingsGuardAndResolvesOnlyOriginalWalletAndTxid() async throws {
        let identity = "pubky" + String(repeating: "z", count: 52)
        let requestId = PaykitPaymentRequest.ID(
            paymentRequestId: UUID().uuidString, counterparty: "pubky" + String(repeating: "y", count: 52),
            billingPeriodStartsAt: nil
        )
        let walletId = "trezor:original-ios-wallet"
        let txid = String(repeating: "ab", count: 32)
        let proof = PendingPaykitPaymentProof(
            identity: identity, requestId: requestId, paymentAppId: "bitkit",
            paymentEndpointIdentifier: PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue,
            kind: .onchain, paymentStarted: true, paymentIdentifier: txid, proofData: nil,
            onchainAddress: "bcrt1qoriginal", onchainAmountSats: 1234, onchainWalletId: walletId
        )
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let sdk = PaymentProofSdkMock(identity: identity, records: [])
        func lookup(_ txid: String) -> PaymentProofHardwareLookup {
            PaymentProofHardwareLookup(result: .success(TransactionDetail(
                txid: txid, received: 0, sent: 1334, net: -1334, amount: 1234, fee: 100, direction: .sent,
                blockHeight: nil, timestamp: nil, confirmations: 0, inputs: [], outputs: [], size: 112, vsize: 112, weight: 448, feeRate: 1
            )))
        }
        let service = PaykitPaymentProofService(
            sdk: sdk, store: store, hardwareTransactionLookup: lookup(txid),
            attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in }, logWarning: { _ in }
        )
        let savingsStore = HardwarePendingSavingsSpy()
        let attempts = OnchainSendAttemptService(store: savingsStore)
        // The spy belongs to Pending, so wallet startup's independent transfer recovery
        // cannot be mistaken for a lookup made by the screen.
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()))
        wallet.sendAmountSats = 9999
        let profile = PubkyProfileManager()
        profile.publicKey = identity
        var path: [SendRoute] = []
        let view = SendPendingScreen(
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: requestId,
            routingCacheResetAttempted: false, attemptService: attempts,
            hardwareWalletId: walletId, hardwareTransactionId: txid, hardwarePaymentIdentity: identity, proofService: service,
            navigationPath: Binding(get: { path }, set: { path = $0 })
        )
        .environment(PaykitPaymentRequestManager())
        .environmentObject(CurrencyViewModel())
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(ActivityListViewModel())
        .environmentObject(AppViewModel())
        .environmentObject(NavigationViewModel())
        .environmentObject(profile)
        .environmentObject(SheetViewModel())
        .environmentObject(wallet)
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(savingsStore.loadCount, 0, "Hardware Pending must not inspect an unrelated selected node guard")
        XCTAssertTrue(path.isEmpty, "The candidate txid alone must not open Bitcoin Sent")
        let original = try await service.pendingOnchainPayment(requestId: requestId, identity: identity)
        XCTAssertEqual(original?.onchainAmountSats, 1234)
        XCTAssertEqual(original?.onchainWalletId, walletId)

        let wrongTxid = String(repeating: "cd", count: 32)
        var wrongProof = proof
        wrongProof.paymentIdentifier = wrongTxid
        await store.seed([wrongProof])
        let wrongService = PaykitPaymentProofService(
            sdk: sdk, store: store, hardwareTransactionLookup: lookup(wrongTxid),
            attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in }, logWarning: { _ in }
        )
        await wrongService.reconcile()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(path.isEmpty, "Another txid for the same request must not resolve the original hardware wait")

        let otherIdentity = "pubky" + String(repeating: "x", count: 52)
        let otherProof = PendingPaykitPaymentProof(
            identity: otherIdentity, requestId: requestId, paymentAppId: "bitkit", paymentEndpointIdentifier: proof.paymentEndpointIdentifier,
            kind: .onchain, paymentStarted: true, paymentIdentifier: txid, proofData: nil,
            onchainAddress: proof.onchainAddress, onchainAmountSats: 7777, onchainWalletId: walletId
        )
        profile.publicKey = otherIdentity
        await sdk.setIdentity(otherIdentity)
        await store.seed([otherProof])
        await service.reconcile()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(path.isEmpty, "A profile switch must not resolve another identity's same request/wallet/txid")

        profile.publicKey = identity
        await sdk.setIdentity(identity)
        await store.seed([proof])
        await service.reconcile()
        for _ in 0 ..< 20 where path.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(path, [.recoveredSuccess(paymentId: txid, walletId: walletId, requestId: requestId)])
        XCTAssertEqual(wallet.sendAmountSats, 9999)
        XCTAssertEqual(savingsStore.loadCount, 0)
    }

    @MainActor
    func testReceivedExactRequestAndOrderObservationPromotesBeforeConfirmation() async throws {
        for isOrder in [false, true] {
            for refused in [false, true] {
                transferDefaults.removeObject(forKey: "transfers")
                let store = MemoryAttemptStore()
                let txid = String(repeating: isOrder ? "cd" : "ab", count: 32)
                let sender = AttemptNodeMock(result: refused ? .rejected(txid: txid, reason: "fixture refusal") : .unknown(txid: txid))
                let request = PaykitPaymentRequest.ID(paymentRequestId: UUID().uuidString,
                                                      counterparty: "pubky" + String(repeating: "y", count: 52),
                                                      billingPeriodStartsAt: nil)
                let service = OnchainSendAttemptService(store: store)
                _ = try await service.send(using: sender, address: "original", amountSats: 4321,
                                           satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false,
                                           requestId: isOrder ? nil : request, orderId: isOrder ? "original-order" : nil,
                                           followupContext: .init(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100),
                                           transferContext: isOrder ? .init(
                                               clientBalanceSats: 3333,
                                               txTotalSats: 4444,
                                               preTransferOnchainSats: 10000
                                           ) : nil)
                let backend = ObservingBackend()
                let wallet = makeWallet(attempts: service, backend: backend)
                backend.known.insert(String(repeating: "ef", count: 32))
                await wallet.onchainRouterActions(notice: { _ in }).settle([String(repeating: "ef", count: 32)])
                XCTAssertNotEqual(store.snapshot().first?.status, .accepted)
                backend.known.insert(txid)
                await wallet.onchainRouterActions(notice: { _ in }).settle([txid])
                XCTAssertEqual(
                    store.snapshot().first?.status,
                    .accepted,
                    "Exact outgoing observation did not promote request/order before confirmation"
                )
                XCTAssertEqual(store.snapshot().first?.txid, txid)
                XCTAssertEqual(store.snapshot().first?.walletId, OnchainSendAttemptService.walletId(index: sender.currentWalletIndex))
                if isOrder {
                    XCTAssertTrue(try Bitkit.TransferStorage(defaults: transferDefaults).getAll().isEmpty)
                    XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
                }
                XCTAssertEqual(sender.calls, 1)
                withExtendedLifetime(wallet) {}
            }
        }
    }

    @MainActor
    func testSuccessorWinnerWritesExactFeeAndRateIntoDetailsAndDurableMetadata() async throws {
        let store = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: store, winningFee: { _ in 281 })
        let sender = PreparedAttemptNodeMock()
        sender.miningFee = 143
        _ = try await attempts.send(using: sender, address: "bcrt1qoriginal", amountSats: sender.amount,
                                    satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false,
                                    followupContext: .init(feeSats: 143, feeRate: 1, tags: ["original"], contact: nil, createdAt: 100))
        let original = try XCTUnwrap(store.snapshot().first)
        sender.txid = String(repeating: "da", count: 32)
        sender.miningFee = 281
        sender.result = .accepted(txid: sender.txid)
        _ = try await attempts.retrySamePayment(using: sender,
                                                context: .init(attemptId: original.id, walletId: original.walletId, txid: original.txid),
                                                satsPerVbyte: 2, authorize: { _, _ in })
        _ = await activity.createSentOnchainActivityFromSendResult(
            txid: sender.txid, address: "bcrt1qoriginal", amount: sender.amount, fee: 143, feeRate: 1
        )
        let resolved = try await attempts.resumeAcceptedOrdinarySend(walletId: original.walletId)
        XCTAssertEqual(resolved?.activity.fee, 281)
        XCTAssertEqual(resolved?.activity.feeRate, 2)
        XCTAssertEqual(resolved?.activity.txId, sender.txid)
        XCTAssertEqual(resolved?.activity.value, sender.amount)
        let savedTags = try await activity.tags(forActivity: sender.txid)
        XCTAssertEqual(savedTags, ["original"])
        XCTAssertEqual(store.snapshot().first?.followupContext?.feeSats, 281)
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
    }

    /// Payment Pending opens Sent once an earlier payment is known to be out, whoever broadcast it, and not before. Nothing
    /// of the payment that it held back goes into it.
    @MainActor
    func testPendingOpensSentForAnEarlierPaymentThatIsOutAndForNoOther() async throws {
        enum Known { case accepted, foundLater, unknown, rejected, acceptedTransfer }
        let contact = "pubky" + String(repeating: "y", count: 52)
        let heldBack = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(
            endpoints: [PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue], paymentRequestId: UUID().uuidString
        ), now: Date()))
        let heldBackContext = ContactPaymentContext(
            publicKey: "pubky" + String(repeating: "x", count: 52), incomingPaymentRequest: heldBack, isInitialSubscriptionPayment: true
        )
        for (index, known) in [Known.accepted, .foundLater, .unknown, .rejected, .acceptedTransfer].enumerated() {
            transferDefaults.removeObject(forKey: "transfers")
            let txid = String(repeating: "7\(index)", count: 32)
            let store = MemoryAttemptStore()
            let attempts = OnchainSendAttemptService(store: store)
            let result: OnchainSendOutcome = switch known {
            case .accepted, .acceptedTransfer: .accepted(txid: txid)
            case .foundLater, .unknown: .unknown(txid: txid)
            case .rejected: .rejected(txid: txid, reason: "fixture refusal")
            }
            let isTransfer = known == .acceptedTransfer
            let opensSent = known == .accepted || known == .foundLater
            _ = try await attempts.send(
                using: AttemptNodeMock(result: result), address: "bcrt1qoriginal", amountSats: 4321, satsPerVbyte: 2, utxosToSpend: nil,
                isMaxAmount: false, orderId: isTransfer ? "original-order" : nil,
                followupContext: .init(feeSats: 123, feeRate: 2, tags: ["earlier"], contact: contact, createdAt: 100),
                transferContext: isTransfer ? .init(clientBalanceSats: 3333, txTotalSats: 4444, preTransferOnchainSats: 10000) : nil
            )
            let original = try XCTUnwrap(store.snapshot().first)

            // The second time the sheet was closed and is opened again
            for opening in 1 ... 2 {
                let wallet = makeWallet(attempts: attempts)
                let app = AppViewModel()
                app.contactPaymentContext = heldBackContext
                let sheets = SheetViewModel()
                sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
                // The sheet that sent it, then one that was opened for another payment
                let isOwnPayment = opening == 1
                var path: [SendRoute] = []
                let view = SendPendingScreen(
                    paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: nil,
                    routingCacheResetAttempted: false, attemptService: attempts,
                    ordinaryPendingContext: .init(
                        attemptId: original.id, walletId: original.walletId, txid: original.txid, isOwnPayment: isOwnPayment
                    ),
                    navigationPath: Binding(get: { path }, set: { path = $0 })
                )
                .environment(PaykitPaymentRequestManager())
                .environmentObject(CurrencyViewModel()).environmentObject(SettingsViewModel.shared)
                .environmentObject(ActivityListViewModel()).environmentObject(app)
                .environmentObject(NavigationViewModel()).environmentObject(PubkyProfileManager())
                .environmentObject(sheets).environmentObject(wallet)
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = UIHostingController(rootView: view)
                window.isHidden = false
                defer { window.isHidden = true; window.rootViewController = nil }
                if known == .foundLater, opening == 1 {
                    try await Task.sleep(nanoseconds: 300_000_000)
                    XCTAssertEqual(path, [], "nothing is known yet")
                    let isFound = try await attempts.observeTransaction(txid: txid, walletId: original.walletId)
                    XCTAssertTrue(isFound)
                }
                for _ in 0 ..< 80 where opensSent && path.isEmpty {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                // Longer than the screen waits before it looks again
                try await Task.sleep(nanoseconds: 2_500_000_000)
                XCTAssertEqual(
                    path, opensSent ? [.recoveredSuccess(
                        paymentId: txid, walletId: Bitkit.WalletScope.default, requestId: nil, isOwnPayment: isOwnPayment
                    )] : [],
                    "\(known), opening \(opening)"
                )
                XCTAssertEqual(sheets.activeSheetConfiguration == nil, isTransfer, "\(known): only a transfer closes the sheet")
                XCTAssertNil(app.contactPaymentContext(forPendingPaymentHash: txid), "\(known)")
                XCTAssertEqual(app.contactPaymentContext, heldBackContext, "\(known)")
            }
            if opensSent {
                let saved = try await activity.getOnchainActivityByTxId(txid: txid)
                XCTAssertEqual(saved?.value, 4321)
                XCTAssertEqual(saved?.contact, PubkyPublicKeyFormat.normalized(contact), "\(known)")
                let tags = try await activity.tags(forActivity: txid)
                XCTAssertEqual(tags, ["earlier"], "\(known)")
                // Only the swipe that sent it makes it the sheet's own
                for sentTxid in [txid, nil] {
                    let route = await SendConfirmationView.onchainPendingRoute(txid: sentTxid, requestId: nil, using: attempts)
                    guard case let .onchainPending(context) = route else {
                        XCTAssertNil(sentTxid, "\(known)")
                        continue
                    }
                    XCTAssertEqual(context.isOwnPayment, sentTxid != nil, "\(known)")
                }
            }
        }

        // Only the payment the sheet was opened for can take its subscription
        XCTAssertTrue(SendSheet.isPayment(of: heldBack.id, for: heldBackContext))
        let other = PaykitPaymentRequest.ID(paymentRequestId: UUID().uuidString, counterparty: contact, billingPeriodStartsAt: nil)
        XCTAssertFalse(SendSheet.isPayment(of: other, for: heldBackContext))
        XCTAssertFalse(SendSheet.isPayment(of: nil, for: heldBackContext))
        XCTAssertFalse(SendSheet.isPayment(of: nil, for: ContactPaymentContext(publicKey: contact)))
    }

    @MainActor
    func testNativeExactObservationFinishesUnknownAndRejectedOrdinaryActivityAndAck() async throws {
        for (index, status) in [OnchainSendOutcome.unknown(txid: String(repeating: "ab", count: 32)),
                                .rejected(txid: String(repeating: "cd", count: 32), reason: "fixture refusal")].enumerated()
        {
            let store = MemoryAttemptStore()
            let txid = index == 0 ? String(repeating: "ab", count: 32) : String(repeating: "cd", count: 32)
            let node = AttemptNodeMock(result: status)
            _ = try await OnchainSendAttemptService(store: store).send(
                using: node, address: "bcrt1qoriginal", amountSats: 4321, satsPerVbyte: 2,
                utxosToSpend: nil, isMaxAmount: false,
                followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: [], contact: nil, createdAt: 100)
            )
            let restarted = OnchainSendAttemptService(store: store)
            let backend = ObservingBackend()
            let wallet = makeWallet(attempts: restarted, backend: backend)
            backend.known.insert(String(repeating: "ef", count: 32))
            await wallet.onchainRouterActions(notice: { _ in }).settle([String(repeating: "ef", count: 32)])
            XCTAssertEqual(store.snapshot().first?.localFollowupComplete, false)
            backend.known.insert(txid)
            await wallet.onchainRouterActions(notice: { _ in }).settle([txid.uppercased()])
            XCTAssertEqual(store.snapshot().first?.status, .accepted)
            XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
            let saved = try await activity.getOnchainActivityByTxId(txid: txid)
            XCTAssertEqual(saved?.value, 4321)
            XCTAssertEqual(saved?.fee, 123)
            _ = try await restarted.send(
                using: node, address: "bcrt1qnew", amountSats: 9999, satsPerVbyte: 1,
                utxosToSpend: nil, isMaxAmount: false
            )
            XCTAssertEqual(node.calls, 2, "Exact durable follow-up did not release the guard")
            withExtendedLifetime(wallet) {}
        }
    }

    @MainActor
    func testRestoredGoldenShopAttemptCompletesObservedOriginalCandidateWithoutNewPayment() async throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: PaykitPaymentStateBackupTests.completeAttemptGolden())
        let state = try XCTUnwrap(envelope.paykitPaymentState)
        let store = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: store)
        let proofs = PaymentProofMemoryStore()
        let payer = "pubky" + String(repeating: "z", count: 52)
        let sdk = PaymentProofSdkMock(identity: payer, records: [])
        await sdk.setSubmissionFailure(true)
        let service = PaykitPaymentProofService(sdk: sdk, store: proofs, attemptService: attempts, logInfo: { _ in }, logWarning: { _ in })
        try await service.restoreBackup(state, wallet: PaykitPaymentStateBackupTests.goldenWallet(index: 0))
        let restored = try XCTUnwrap(store.snapshot().first)
        let requestId = try XCTUnwrap(restored.requestId)
        let winner = String(repeating: "ab", count: 32)
        XCTAssertEqual(restored.txid, String(repeating: "cd", count: 32))
        XCTAssertEqual(restored.status, .unknown)
        XCTAssertFalse(restored.localFollowupComplete)
        // Multiple restored candidates require exact original-wallet confirmation, not a queued received event.
        let observed = try await attempts.observeTransaction(txid: winner, walletId: restored.walletId, isConfirmed: true)
        XCTAssertTrue(observed)
        let context = OnchainSendPendingContext(attemptId: restored.id, walletId: restored.walletId, txid: restored.txid)
        await sdk.setIdentity("pubky" + String(repeating: "y", count: 52))
        let foreignResolution = await service.resolvedOnchainPayment(requestId: requestId, identity: payer, context: context)
        XCTAssertNil(foreignResolution, "Selected profile must not complete another original payer's proof")
        await sdk.setIdentity(payer)
        let resolution = await service.resolvedOnchainPayment(requestId: requestId, identity: payer, context: context)
        XCTAssertEqual(resolution?.transactionId, winner)
        let completed = try await proofs.load().first
        XCTAssertEqual(completed?.paymentIdentifier, winner)
        XCTAssertEqual(completed?.proofData, winner)
        XCTAssertEqual(completed?.onchainAcceptanceVerified, true)
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
        let saved = try await activity.getOnchainActivityByTxId(txid: winner)
        XCTAssertEqual(saved?.value, 1234)
        XCTAssertEqual(saved?.contact, requestId.counterparty)
        XCTAssertEqual(store.snapshot().first?.recoveryContext?.candidateTxids.count, 2)
        // There is no OnchainSending/native broadcast dependency in restore or local completion.
    }

    func testAcceptedOrdinaryRecoveryAssociatesSyncCreatedSentRowWithoutDetachedContact() async throws {
        let store = MemoryAttemptStore()
        let txid = String(repeating: "19", count: 32)
        let contact = "pubky" + String(repeating: "y", count: 52)
        let node = AttemptNodeMock(result: .accepted(txid: txid))
        let original = OnchainSendAttemptService(store: store)
        _ = try await original.send(
            using: node, address: "bcrt1qoriginal", amountSats: 4321, satsPerVbyte: 2,
            utxosToSpend: nil, isMaxAmount: false,
            followupContext: OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: [], contact: contact, createdAt: 100)
        )
        var expectedAttempt = try XCTUnwrap(store.snapshot().first)
        let walletId = expectedAttempt.walletId
        let inserted = await activity.createSentOnchainActivityFromSendResult(
            txid: txid, address: "bcrt1qoriginal", amount: 4321, fee: 123, feeRate: 2
        )
        XCTAssertTrue(inserted)
        let syncedRow = try await activity.getOnchainActivityByTxId(txid: txid)
        let synced = try XCTUnwrap(syncedRow)
        let activityWalletId = synced.walletId
        XCTAssertEqual(activityWalletId, Bitkit.WalletScope.default)
        XCTAssertNil(synced.contact)
        XCTAssertFalse(activity.isContactDetached(activityId: synced.id, walletId: activityWalletId))
        // An unrelated wallet's removal must not suppress the original wallet's attribution.
        activity.setContactDetached(true, activityId: synced.id, walletId: "trezor:other-wallet")
        activity.setContactDetached(true, activityId: "other-activity", walletId: activityWalletId)
        let restarted = OnchainSendAttemptService(store: store)
        let resolution = try await restarted.resumeAcceptedOrdinarySend(walletId: walletId)
        let repeated = try await restarted.resumeAcceptedOrdinarySend(walletId: walletId)
        let saved = try await activity.getOnchainActivityByTxId(txid: txid)
        XCTAssertEqual(saved?.contact, PubkyPublicKeyFormat.normalized(contact))
        XCTAssertEqual(resolution?.contact, PubkyPublicKeyFormat.normalized(contact))
        XCTAssertEqual(repeated?.contact, PubkyPublicKeyFormat.normalized(contact))
        XCTAssertEqual(saved?.id, synced.id)
        XCTAssertFalse(activity.isContactDetached(activityId: synced.id, walletId: activityWalletId))
        XCTAssertTrue(activity.isContactDetached(activityId: synced.id, walletId: "trezor:other-wallet"))
        expectedAttempt.localFollowupComplete = true
        // The follow-up keeps the fee it wrote as this transaction's own
        expectedAttempt.recoveryContext?.candidateFeeSats = [txid: 123]
        XCTAssertEqual(store.snapshot().first, expectedAttempt)
        XCTAssertEqual(node.calls, 1, "Restoring contact attribution dispatched another payment")
    }

    func testAcceptedOrdinaryRestartResumesStoredContextAndDurablyAcknowledgesActivity() async throws {
        let originalContact = "pubky" + String(repeating: "y", count: 52)
        let reassigned = "pubky" + String(repeating: "x", count: 52)
        for (index, editedContact) in [String?.none, Optional(reassigned)].enumerated() {
            let store = MemoryAttemptStore()
            let txid = String(repeating: index == 0 ? "ab" : "ef", count: 32)
            let node = AttemptNodeMock(result: .accepted(txid: txid))
            node.sendAllSats = 4321
            let original = OnchainSendAttemptService(store: store)
            let context = OnchainSendFollowupContext(feeSats: 123, feeRate: 2, tags: ["saved-tag"], contact: originalContact, createdAt: 100)
            _ = try await original.send(
                using: node, address: "bcrt1qoriginal", amountSats: 4321, satsPerVbyte: 2,
                utxosToSpend: nil, isMaxAmount: true, followupContext: context
            )
            var expectedAttempt = try XCTUnwrap(store.snapshot().first)
            let walletId = OnchainSendAttemptService.walletId(index: 0)
            let restarted = OnchainSendAttemptService(store: store)
            let unrelatedTxid = String(repeating: index == 0 ? "cd" : "ac", count: 32)
            let unrelatedSaved = await activity.createSentOnchainActivityFromSendResult(
                txid: unrelatedTxid, address: "bcrt1qoriginal", amount: 4321, fee: 999, feeRate: 99
            )
            XCTAssertTrue(unrelatedSaved)
            store.failSave = true
            do {
                _ = try await restarted.resumeAcceptedOrdinarySend(walletId: walletId)
                XCTFail("Failed acknowledgement released the accepted guard")
            } catch {}
            XCTAssertEqual(store.snapshot().first?.status, .accepted)
            XCTAssertEqual(store.snapshot().first?.localFollowupComplete, false)
            let exactSaved = try await activity.getOnchainActivityByTxId(txid: txid)
            XCTAssertEqual(exactSaved?.value, 4321)
            XCTAssertEqual(exactSaved?.address, "bcrt1qoriginal")
            XCTAssertEqual(exactSaved?.fee, 123)
            XCTAssertEqual(exactSaved?.contact, PubkyPublicKeyFormat.normalized(originalContact))
            try await activity.setContact(editedContact, forActivity: txid)
            XCTAssertEqual(try activity.isContactDetached(activityId: XCTUnwrap(exactSaved).id,
                                                          walletId: XCTUnwrap(exactSaved).walletId), editedContact == nil)
            store.failSave = false
            let restartedAgain = OnchainSendAttemptService(store: store)
            do {
                _ = try await restartedAgain.send(
                    using: node,
                    address: "bcrt1qfresh-ui",
                    amountSats: 9999,
                    satsPerVbyte: 99,
                    utxosToSpend: nil,
                    isMaxAmount: false
                )
                XCTFail("Fresh UI dispatched before the original local follow-up was acknowledged")
            } catch {}
            let firstResolution = try await restartedAgain.resumeAcceptedOrdinarySend(walletId: walletId)
            let repeatedResolution = try await restartedAgain.resumeAcceptedOrdinarySend(walletId: walletId)
            XCTAssertEqual(firstResolution?.txid, txid)
            XCTAssertEqual(firstResolution?.amountSats, 4321)
            XCTAssertEqual(firstResolution?.contact, editedContact.flatMap(PubkyPublicKeyFormat.normalized))
            XCTAssertEqual(repeatedResolution?.contact, editedContact.flatMap(PubkyPublicKeyFormat.normalized))
            XCTAssertEqual(repeatedResolution?.txid, txid)
            XCTAssertEqual(node.calls, 1, "Local resume invoked node dispatch")
            let durableActivity = try await activity.getOnchainActivityByTxId(txid: txid)
            let durableTags = try await activity.tags(forActivity: txid)
            XCTAssertEqual(durableActivity?.address, "bcrt1qoriginal")
            XCTAssertEqual(durableActivity?.contact, editedContact.flatMap(PubkyPublicKeyFormat.normalized))
            XCTAssertEqual(durableTags, ["saved-tag"])
            XCTAssertEqual(durableActivity?.feeRate, 2)
            let activities = try await activity.get(filter: .onchain, limit: 50, sortDirection: .desc)
            XCTAssertEqual(activities.count, (index + 1) * 2, "Repeated follow-up duplicated a durable activity")
            expectedAttempt.localFollowupComplete = true
            // The follow-up keeps the fee it wrote as this transaction's own
            expectedAttempt.recoveryContext?.candidateFeeSats = [txid: 123]
            XCTAssertEqual(store.snapshot().first, expectedAttempt, "Recovery changed the original accepted payment context")
            _ = try await restartedAgain.send(
                using: node,
                address: "bcrt1qnew",
                amountSats: 1000,
                satsPerVbyte: 1,
                utxosToSpend: nil,
                isMaxAmount: false
            )
            XCTAssertEqual(node.calls, 2)
            XCTAssertEqual(store.snapshot().count, 1)
        }
    }

    func testExactConfirmationCanFinishAcceptedIncompleteOrdinaryFollowup() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let txid = String(repeating: "ab", count: 32)
        let walletId = OnchainSendAttemptService.walletId(index: 0)
        let id = try await service.admit(
            walletId: walletId, requestId: nil, orderId: nil, address: "bcrt1qoriginal", amountSats: 1000, isMaxAmount: false,
            followupContext: OnchainSendFollowupContext(feeSats: 100, feeRate: 1, tags: [], contact: nil, createdAt: 100)
        )
        try await service.record(.accepted(txid: txid), attemptId: id)
        let unrelated = try await service.observeConfirmedTransaction(txid: String(repeating: "cd", count: 32))
        XCTAssertFalse(unrelated)
        let observed = try await service.observeConfirmedTransaction(txid: txid)
        XCTAssertTrue(observed, "Exact confirmation ignored the accepted incomplete guard")
        let resolution = try await service.resumeAcceptedOrdinarySend(walletId: walletId)
        XCTAssertEqual(resolution?.txid, txid)
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, true)
    }

    func testAcceptedOrdinaryWithoutContextOrExactDurableDetailsStaysGuarded() async throws {
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let walletId = OnchainSendAttemptService.walletId(index: 0)
        let id = try await service.admit(
            walletId: walletId,
            requestId: nil,
            orderId: nil,
            address: "bcrt1qoriginal",
            amountSats: 1000,
            isMaxAmount: false
        )
        try await service.record(.accepted(txid: String(repeating: "ab", count: 32)), attemptId: id)
        do {
            _ = try await OnchainSendAttemptService(store: store).resumeAcceptedOrdinarySend(walletId: walletId)
            XCTFail("Missing local context was reconstructed from a fresh UI")
        } catch {}
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
        XCTAssertEqual(store.snapshot().first?.localFollowupComplete, false)
        let context = OnchainSendPendingContext(attemptId: id, walletId: walletId, txid: String(repeating: "ab", count: 32))
        let loaded = try await SendPendingScreen.loadOrdinaryPending(
            using: OnchainSendAttemptService(store: store), context: context, walletId: walletId
        )
        XCTAssertEqual(loaded.attempt?.id, id)
        XCTAssertEqual(loaded.attempt?.amountSats, 1000)
        XCTAssertEqual(loaded.attempt?.txid, context.txid)
        XCTAssertEqual(loaded.attempt?.status, .accepted)
        XCTAssertTrue(loaded.followupUnavailable)
        XCTAssertNil(loaded.resolution)
    }

    @MainActor
    func testHardwareResolutionDoesNotReplayContactIntoSavingsOrOverwriteHardwareEdit() async throws {
        let identity = "pubky" + String(repeating: "z", count: 52)
        let contact = "pubky" + String(repeating: "y", count: 52)
        let edited = "pubky" + String(repeating: "x", count: 52)
        let request = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(), now: Date()))
        for (index, hardwareEdit) in [nil, edited].enumerated() {
            let txid = String(repeating: index == 0 ? "ab" : "cd", count: 32)
            let walletId = "trezor:original-resolution-wallet"
            let created = await activity.createSentOnchainActivityFromSendResult(
                txid: txid, address: "bcrt1qoriginal", amount: 1000, fee: 100, feeRate: 1,
                contact: hardwareEdit, walletId: walletId
            )
            XCTAssertTrue(created)
            let createdSavings = await activity.createSentOnchainActivityFromSendResult(
                txid: txid, address: "bcrt1qsavings", amount: 1000, fee: 100, feeRate: 1,
                contact: edited, walletId: WalletScope.default
            )
            XCTAssertTrue(createdSavings)
            await AppScene.associateResolvedPaykitOnchainPayment(
                PaykitOnchainPaymentResolution(identity: identity, requestId: request.id, transactionId: txid, walletId: walletId),
                activeIdentity: identity, activity: Bitkit.ActivityListViewModel(transferService: makeService())
            )
            let hardware = try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
            let savings = try await activity.getOnchainActivityByTxId(txid: txid)
            XCTAssertEqual(hardware?.contact, hardwareEdit.flatMap(PubkyPublicKeyFormat.normalized))
            XCTAssertEqual(savings?.contact, PubkyPublicKeyFormat.normalized(edited), "Hardware resolution rewrote unrelated Savings contact")
            XCTAssertNotEqual(savings?.contact, PubkyPublicKeyFormat.normalized(contact))
        }
    }

    /// The atomic mark-as-transfer must only touch `isTransfer`/`channelId`, preserving confirmation
    /// and fee that a concurrent watcher sync may have written.
    func testMarkOnchainActivityAsTransferPreservesConfirmationAndFee() async throws {
        let seeded = OnchainActivity(
            walletId: WalletScope.default,
            id: "hwtx2",
            txType: .sent,
            txId: "hwtx2",
            value: 1000,
            fee: 500,
            feeRate: 2,
            address: "bc1q...",
            confirmed: true,
            timestamp: 1,
            isBoosted: false,
            boostTxIds: [],
            isTransfer: false,
            doesExist: true,
            confirmTimestamp: 123,
            channelId: nil,
            transferTxId: nil,
            contact: nil,
            createdAt: 1,
            updatedAt: 1,
            seenAt: 1
        )
        try await activity.insert(.onchain(seeded))

        await activity.markOnchainActivityAsTransfer(txId: "hwtx2", channelId: "boltchan")

        let stored = try await activity.getOnchainActivityByTxId(txid: "hwtx2")
        let onchain = try XCTUnwrap(stored)
        XCTAssertTrue(onchain.isTransfer)
        XCTAssertEqual(onchain.channelId, "boltchan")
        XCTAssertTrue(onchain.confirmed, "confirmation must be preserved")
        XCTAssertEqual(onchain.fee, 500, "fee must be preserved")
    }

    /// Savings hold 10000 sats, 700 of them in coins that cost more in fee than they hold.
    private static func quoteWithDustCoins(_ satsPerVByte: UInt64) -> Bitkit.OnchainSendAllQuote {
        Bitkit.OnchainSendAllQuote(
            feeSats: satsPerVByte * 100, recipientAmountSats: 9300 - satsPerVByte * 100, leftOutInputs: 7, leftOutSats: 700
        )
    }

    /// The most that Send, its confirmation and a transfer to spending can move. The balance minus the fee would be more.
    @MainActor
    func testTheMaximumLeavesOutCoinsThatCostMoreThanTheyHold() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let backend = ObservingBackend()
        backend.sendAllQuote = Self.quoteWithDustCoins
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        wallet.spendableOnchainBalanceSats = 10000

        let maximum = try await wallet.calculateMaxSendableAmount(address: "bcrt1qto", satsPerVByte: 3)
        XCTAssertEqual(maximum, 9000)

        // Nothing is worth its fee, or there is nothing
        for error: OnchainWalletError in [.UneconomicalOutputs, .InsufficientFunds] {
            backend.sendAllQuote = { _ in throw error }
            let none = try await wallet.calculateMaxSendableAmount(address: "bcrt1qto", satsPerVByte: 3)
            XCTAssertEqual(none, 0, "\(error)")
        }
        backend.sendAllQuote = nil
        do {
            _ = try await wallet.calculateMaxSendableAmount(address: "bcrt1qto", satsPerVByte: 3)
            XCTFail("A maximum that cannot be read is not 0")
        } catch {}
    }

    /// An exit's fees or a request: too many coins for one transaction say nothing of a payment that needs a few of them.
    @MainActor
    func testAFixedAmountIsPayableWhereASendOfEverythingIsNot() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let backend = ObservingBackend()
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        func canPay(_ sats: UInt64) async throws -> Bool {
            try await wallet.canPayFromSavings(address: "bcrt1qto", amountSats: sats, satsPerVByte: 3)
        }
        backend.paymentFee = { _ in 300 }
        var isPayable = false
        for error in [OnchainWalletError.TransactionTooLarge, .TooManyUnconfirmedAncestors] {
            backend.sendAllQuote = { _ in throw error }
            isPayable = try await canPay(5000)
            XCTAssertTrue(isPayable, "\(error)")
            do {
                let quote = try await wallet.quoteSendAll(address: "bcrt1qto", satsPerVByte: 3)
                XCTFail("Savings that cannot all go at once are not empty: \(quote)")
            } catch {}
        }

        // bitkit-core prices an amount that lacks only its fee as a send of everything
        backend.sendAllQuote = Self.quoteWithDustCoins
        isPayable = try await canPay(9000)
        XCTAssertTrue(isPayable)
        isPayable = try await canPay(9001)
        XCTAssertFalse(isPayable)

        backend.paymentFee = { _ in throw OnchainWalletError.InsufficientFunds }
        isPayable = try await canPay(5000)
        XCTAssertFalse(isPayable)
        backend.paymentFee = nil
        do {
            _ = try await canPay(5000)
            XCTFail("A price that cannot be read is no refusal")
        } catch {}
    }

    /// The choice between savings and spending counts all that is spendable while a send of everything has no price.
    @MainActor
    func testSavingsWithoutAMaximumAreChosenByTheirBalance() async {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let backend = ObservingBackend()
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        wallet.spendableOnchainBalanceSats = 10000
        wallet.selectedFeeRateSatsPerVByte = 3
        for error in [OnchainWalletError.TransactionTooLarge, .TooManyUnconfirmedAncestors] {
            backend.sendAllQuote = { _ in throw error }
            let sats = await wallet.savingsSendableSats(address: "bcrt1qto")
            XCTAssertEqual(sats, 10000, "\(error)")
            XCTAssertFalse(SendConfirmationView.requestStartsOnSpending(savingsSendableSats: sats, amountSats: 9500, offersSparkLeg: true))
        }
        backend.sendAllQuote = Self.quoteWithDustCoins
        let priced = await wallet.savingsSendableSats(address: "bcrt1qto")
        XCTAssertEqual(priced, 9000)
    }

    /// The wallet leaves a coin out that cannot go yet, and refuses a send that names it.
    @MainActor
    func testASendOfEverythingNamesOnlyCoinsTheUserPicked() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let backend = ObservingBackend()
        backend.sendAllQuote = Self.quoteWithDustCoins
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 9000)
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte, wallet.isMaxAmountSend) = (9000, 3, true)

        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound, listSpendable: { [coin] })
        XCTAssertEqual(wallet.selectedUtxos, [coin])
        XCTAssertNil(wallet.coinsForSendingAll)
        _ = try await wallet.calculateMaxSendableAmount(address: "bcrt1qto", satsPerVByte: 3, coins: wallet.coinsForSendingAll)

        wallet.selectedUtxos = [coin]
        XCTAssertEqual(wallet.coinsForSendingAll, [coin.outpoint])
        _ = try await wallet.calculateMaxSendableAmount(address: "bcrt1qto", satsPerVByte: 3, coins: wallet.coinsForSendingAll)
        XCTAssertEqual(backend.quotedCoins, [nil, [coin.outpoint]])
    }

    @MainActor
    func testAHigherSpeedPicksAutomaticCoinsAgainAndLeavesTheUsers() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let coins = [0, 1].map { OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: $0), valueSats: 5500) }
        let backend = ObservingBackend()
        backend.coinsAtRate = { $0 > 3 ? coins : [coins[0]] }
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (5000, 3)
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound)
        XCTAssertEqual(wallet.selectedUtxos, [coins[0]])

        // The fee screen prices the higher speed with the coins it will need, and changes nothing
        var priced = try await wallet.coins(atRate: 9, algorithm: .branchAndBound)
        XCTAssertEqual(priced, coins)
        XCTAssertEqual(wallet.selectedUtxos, [coins[0]])

        wallet.selectedFeeRateSatsPerVByte = 9
        do {
            try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound, isCurrentSend: { false })
            XCTFail("Another send took over")
        } catch is CancellationError {}
        XCTAssertEqual(wallet.selectedUtxos, [coins[0]])
        try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound)
        XCTAssertEqual(wallet.selectedUtxos, coins)

        // The same rate picks nothing again
        var picks = 0
        backend.coinsAtRate = { _ in
            picks += 1
            return []
        }
        try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound)
        XCTAssertEqual(picks, 0)

        try await wallet.pickCoins([coins[1]], address: "bcrt1qto")
        wallet.selectedFeeRateSatsPerVByte = 20
        try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound)
        XCTAssertEqual(wallet.selectedUtxos, [coins[1]])
        priced = try await wallet.coins(atRate: 30, algorithm: .branchAndBound)
        XCTAssertEqual(priced, [coins[1]])
    }

    /// The selector reserves a taproot output, about 12 vB more than a payment to a segwit address needs.
    @MainActor
    func testAnAmountJustBelowTheMaximumOfADearerSpeedKeepsItsPrice() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 6300)
        let backend = ObservingBackend()
        backend.coinsAtRate = { rate in
            guard 5000 + 153 * rate <= coin.valueSats else { throw OnchainSendAttemptError.retryUnavailable }
            return [coin]
        }
        backend.paymentFee = { _ in 141 * 9 }
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (5000, 3)
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound)

        let priced = try await wallet.coins(atRate: 9, algorithm: .branchAndBound)
        XCTAssertEqual(priced, [coin])

        wallet.selectedFeeRateSatsPerVByte = 9
        try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound)
        XCTAssertEqual(wallet.selectedUtxos, [coin])
        let fee = try await wallet.calculateTotalFee(
            address: "bcrt1qto", amountSats: 5000, satsPerVByte: 9, utxosToSpend: wallet.selectedUtxos
        )
        XCTAssertEqual(fee, 1269)

        // A cancelled pick is not taken for one that found nothing
        backend.coinsAtRate = { _ in throw CancellationError() }
        do {
            _ = try await wallet.coins(atRate: 10, algorithm: .branchAndBound)
            XCTFail("The pick was cancelled")
        } catch is CancellationError {}
        wallet.selectedFeeRateSatsPerVByte = 10
        do {
            try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound)
            XCTFail("The pick was cancelled")
        } catch is CancellationError {}
    }

    /// Another speed is offered when the coins of the send cover it.
    @MainActor
    func testOnlyCoinsTheUserPickedLimitTheSpeeds() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: ObservingBackend())
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 9000)
        XCTAssertNil(wallet.coinsLimitingTheSend(.manual), "None picked yet")

        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte, wallet.isMaxAmountSend) = (5000, 3, false)
        try await wallet.pickCoins([coin], address: "bcrt1qto")
        XCTAssertEqual(wallet.coinsLimitingTheSend(.manual), [coin.outpoint])
        XCTAssertNil(wallet.coinsLimitingTheSend(.autopilot), "The app's own choice for the old speed")

        wallet.isMaxAmountSend = true
        XCTAssertEqual(wallet.coinsLimitingTheSend(.manual), [coin.outpoint])
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound, listSpendable: { [coin] })
        XCTAssertNil(wallet.coinsLimitingTheSend(.autopilot), "Everything goes, and no coin is named")
    }

    /// A coin smaller than the fee is left out: the rest still covers the maximum of all coins, but not its fee.
    @MainActor
    func testAMaximumOfPickedCoinsIsWhatTheyDeliver() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats")
        let backend = ObservingBackend()
        backend.sendAllQuote = Self.quoteWithDustCoins
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 9300)
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte, wallet.isMaxAmountSend) = (9200, 3, true)
        try await wallet.pickCoins([coin], address: "bcrt1qto")
        XCTAssertEqual(wallet.sendAmountSats, 9000)
        XCTAssertTrue(wallet.isMaxAmountSend)
        XCTAssertEqual(wallet.selectedUtxos, [coin])
        XCTAssertEqual(wallet.coinsForSendingAll, [coin.outpoint])
        XCTAssertEqual(backend.quotedCoins, [[coin.outpoint]])
        // The amount is again the maximum that Confirm and the send ask for
        let maximum = try await wallet.calculateMaxSendableAmount(address: "bcrt1qto", satsPerVByte: 3, coins: wallet.coinsForSendingAll)
        XCTAssertEqual(maximum, wallet.sendAmountSats)

        (wallet.sendAmountSats, wallet.isMaxAmountSend) = (5000, false)
        try await wallet.pickCoins([coin], address: "bcrt1qto")
        XCTAssertEqual(wallet.sendAmountSats, 5000, "A typed amount stays")

        (wallet.sendAmountSats, wallet.isMaxAmountSend) = (9200, true)
        do {
            try await wallet.pickCoins([], address: "bcrt1qto", isCurrentSend: { false })
            XCTFail("The screen was left")
        } catch is CancellationError {}
        XCTAssertEqual(wallet.sendAmountSats, 9200)
        XCTAssertEqual(wallet.selectedUtxos, [coin])
    }

    @MainActor
    func testTheMaximumSparkFundingIsWhatArrives() async throws {
        snapshotAppDefaults("spendableOnchainBalanceSats", "devOverrideFeeEstimates")
        let backend = ObservingBackend()
        backend.sendAllQuote = Self.quoteWithDustCoins
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        wallet.spendableOnchainBalanceSats = 10000
        let estimates = FeeEstimatesManager()
        estimates.devOverrideFeeEstimates = true
        let flow = SparkTransferFlow(sentDeposits: SparkSentDeposits(defaults: transferDefaults))
        flow.start(amountSats: 8300, isMaxAmount: true)
        var claimed: [UInt64] = []

        let answer = await flow.refreshQuote(
            wallet: wallet, feeEstimatesManager: estimates, depositAddress: { "bcrt1qspark" },
            claimFees: {
                claimed.append($0)
                return SparkClaimFees(instantMaxSats: 100, laterSats: 50)
            }
        )

        let quote = try XCTUnwrap(answer)
        XCTAssertEqual(quote.networkFeeSats, 1000)
        XCTAssertEqual(quote.depositSats, 8300, "Spark funding is refused when another amount arrives than this")
        XCTAssertEqual(claimed, [8300])
    }

    @MainActor
    func testAFixedTransferIsPricedWhereASendOfEverythingIsNot() async {
        snapshotAppDefaults("spendableOnchainBalanceSats", "devOverrideFeeEstimates")
        let backend = ObservingBackend()
        backend.paymentFee = { _ in 300 }
        let wallet = makeWallet(attempts: OnchainSendAttemptService(store: MemoryAttemptStore()), backend: backend)
        wallet.spendableOnchainBalanceSats = 10000
        let estimates = FeeEstimatesManager()
        estimates.devOverrideFeeEstimates = true
        let flow = SparkTransferFlow(sentDeposits: SparkSentDeposits(defaults: transferDefaults))
        func price(_ sats: UInt64) async -> SparkTransferQuote? {
            flow.start(amountSats: sats, isMaxAmount: false)
            return await flow.refreshQuote(
                wallet: wallet, feeEstimatesManager: estimates, depositAddress: { "bcrt1qspark" },
                claimFees: { _ in SparkClaimFees(instantMaxSats: 100, laterSats: 50) }
            )
        }
        for error in [OnchainWalletError.TransactionTooLarge, .TooManyUnconfirmedAncestors] {
            backend.sendAllQuote = { _ in throw error }
            let quote = await price(5000)
            XCTAssertEqual(quote?.depositSats, 5000, "\(error)")
            XCTAssertEqual(quote?.networkFeeSats, 300)
        }

        // An amount that lacks only its fee has the price of a send of everything, which delivers less
        backend.sendAllQuote = Self.quoteWithDustCoins
        let covered = await price(8300)
        XCTAssertNotNil(covered)
        let short = await price(8301)
        XCTAssertNil(short)
        XCTAssertNotNil(flow.quoteError)
    }

    private func received(_ txid: String, channelId: String? = nil) -> OnchainActivity {
        OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .received, txId: txid, value: 480, fee: 0, feeRate: 1, address: "bc1q...",
            confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: channelId != nil, doesExist: true, confirmTimestamp: nil,
            channelId: channelId, transferTxId: nil, contact: nil, createdAt: 1, updatedAt: 1, seenAt: nil
        )
    }

    /// Only a Spark exit still ends by itself. What the rows of an earlier version say of a channel or order changes nothing.
    func testEveryTransferButASparkExitSettles() async throws {
        let storage = Bitkit.TransferStorage(defaults: transferDefaults)
        let types: [Bitkit.TransferType] = [.toSpending, .toSavings, .manualSetup, .forceClose, .coopClose, .sparkExit]
        for type in types {
            try storage.insert(Bitkit.Transfer(id: type.rawValue, type: type, amountSats: 500, createdAt: 1))
            try storage.insert(Bitkit.Transfer(
                id: "\(type.rawValue)-channel", type: type, amountSats: 500, channelId: "channel", fundingTxId: "funding", createdAt: 1
            ))
        }
        try storage.insert(Bitkit.Transfer(id: "order", type: .toSpending, amountSats: 500, lspOrderId: "order", createdAt: 1))

        try await makeService().syncTransferStates()

        XCTAssertEqual(try storage.getActiveTransfers().map(\.type), [.sparkExit, .sparkExit])
        XCTAssertEqual(recorder.record?.paidOrdersWithoutChannel, ["order"], "Counted before it settled")
    }

    /// The activities and orders the transfers are looked up in can still be missing.
    func testNothingSettlesWhileARestoreIsPending() async throws {
        let storage = Bitkit.TransferStorage(defaults: transferDefaults)
        try storage.insert(Bitkit.Transfer(id: "order", type: .toSpending, amountSats: 500, lspOrderId: "order", createdAt: 1))
        let service = Bitkit.TransferService(storage: storage, recorder: recorder, isRestorePending: { true })

        try await service.syncTransferStates()
        XCTAssertEqual(try storage.getActiveTransfers().count, 1)
        XCTAssertNil(recorder.record?.paidOrdersWithoutChannel)

        try await service.syncTransferStates(duringRestore: true)
        XCTAssertEqual(try storage.getActiveTransfers().count, 0)
        XCTAssertEqual(recorder.record?.paidOrdersWithoutChannel, ["order"])
    }

    func testATransferStaysOpenWhileItsOrderCannotBeRecorded() async throws {
        let storage = Bitkit.TransferStorage(defaults: transferDefaults)
        try storage.insert(Bitkit.Transfer(id: "order", type: .toSpending, amountSats: 500, lspOrderId: "order", createdAt: 1))
        let failing = NodeRemovalRecorder(defaults: transferDefaults, sources: .init(orders: { throw URLError(.cannotOpenFile) }))
        let service = Bitkit.TransferService(storage: storage, recorder: failing)

        await assertThrowsAsync { try await service.syncTransferStates() }

        XCTAssertEqual(try storage.getActiveTransfers().count, 1)
        XCTAssertNil(failing.record?.paidOrdersWithoutChannel)
    }

    /// A restored row's funding still reads as a transfer in the activity list, also without a known channel.
    func testTheFundingOfASettledTransferStaysATransfer() async throws {
        let storage = Bitkit.TransferStorage(defaults: transferDefaults)
        let (known, unknown) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        for txid in [known, unknown] {
            var sent = received(txid)
            sent.txType = .sent
            try await activity.insert(.onchain(sent))
        }
        try storage.insert(Bitkit.Transfer(id: "a", type: .manualSetup, amountSats: 500, channelId: "channel", fundingTxId: known, createdAt: 1))
        try storage.insert(Bitkit.Transfer(id: "b", type: .toSpending, amountSats: 500, fundingTxId: unknown, createdAt: 1))

        try await makeService().syncTransferStates()

        for (txid, channel) in [(known, "channel"), (unknown, nil)] {
            let found = try await activity.getOnchainActivityByTxId(txid: txid)
            XCTAssertEqual(found?.isTransfer, true)
            XCTAssertEqual(found?.channelId, channel)
        }
    }

    /// Version 3.2.1 kept the sweeps of a close on its transfer. The wallet can find one long after the transfer settled.
    func testASweepOnRecordIsMarkedWhenTheWalletFindsIt() async throws {
        let (sweep, shared) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        let share = Bitkit.SweepShare(channelSats: 500, totalSats: 500)
        try Bitkit.TransferStorage(defaults: transferDefaults).insert(Bitkit.Transfer(
            id: "t", type: .forceClose, amountSats: 500, channelId: "channel", createdAt: 1, sweepShares: [sweep.uppercased(): share, shared: share]
        ))
        let transfers = makeService()
        try await transfers.syncTransferStates()

        try await activity.insert(.onchain(received(sweep)))
        try await activity.insert(.onchain(received(shared, channelId: "first")))
        try await transfers.syncTransferStates()

        for (txid, channel) in [(sweep, "channel"), (shared, "first")] {
            let found = try await activity.getOnchainActivityByTxId(txid: txid)
            XCTAssertEqual(found?.isTransfer, true)
            XCTAssertEqual(found?.channelId, channel, "A sweep that pays several channels keeps its first")
        }
    }

    /// The node may never have told of a sweep. Its money is Savings, and it reads as received.
    func testASweepThatNothingRecordedStaysAReceivedPayment() async throws {
        let sweep = UUID().uuidString.lowercased()
        let storage = Bitkit.TransferStorage(defaults: transferDefaults)
        try storage.insert(Bitkit.Transfer(id: "t", type: .forceClose, amountSats: 480, channelId: "channel", createdAt: 1))
        try await activity.insert(.onchain(received(sweep)))

        try await makeService().syncTransferStates()

        let found = try await activity.getOnchainActivityByTxId(txid: sweep)
        XCTAssertEqual(found?.isTransfer, false)
        XCTAssertNil(found?.channelId)
        XCTAssertEqual(try storage.getActiveTransfers().count, 0)
    }
}

private final class HardwarePendingSavingsSpy: OnchainSendAttemptStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var loadCount: Int {
        lock.withLock { count }
    }

    func load() -> [OnchainSendAttempt] {
        lock.withLock { count += 1 }; return []
    }

    func save(_: [OnchainSendAttempt]) {}
}

/// A wallet behind the view model that knows the transactions in `known`; the event of one only says to look.
final class ObservingBackend: TestSendWallet, OnchainBackend, @unchecked Sendable {
    var currentWalletIndex = 0
    var known: Set<String> = []
    var addressBalances: [String: UInt64] = [:]
    var sendingWallet: AnyObject? {
        nil
    }

    func broadcastStatus(txids: [String]) async throws -> OnchainBroadcastStatus {
        ObservingWallet.status(of: txids, known: known)
    }

    /// The balance of each address type. One that is missing cannot be read.
    var typeBalances: [Bitkit.AddressType: UInt64] = [:]
    private(set) var removedTypes: [Bitkit.AddressType] = []

    /// What happens while a balance is read.
    var onBalance: (@MainActor () async -> Void)?

    func balance(account: OnchainAccount) async throws -> OnchainBalance {
        await onBalance?()
        guard let sats = typeBalances[account.addressType] else { throw OnchainSendAttemptError.retryUnavailable }
        return OnchainBalance(totalSats: sats, spendableSats: sats)
    }

    func newAddress(account _: OnchainAccount?) async throws -> OnchainAddress {
        throw OnchainSendAttemptError.retryUnavailable
    }

    func addressAt(account _: OnchainAccount, keychain _: OnchainKeychain, index _: UInt32) async throws -> OnchainAddress {
        throw OnchainSendAttemptError.retryUnavailable
    }

    func revealReceiveAddresses(account _: OnchainAccount, toIndex _: UInt32) async throws {}

    func addressBalanceSats(address: String) async throws -> UInt64 {
        guard let sats = addressBalances[address] else { throw OnchainSendAttemptError.retryUnavailable }
        return sats
    }

    func newAddress(account _: OnchainAccount, isCurrent _: @escaping @Sendable () -> Bool) async throws -> OnchainAddress {
        throw OnchainSendAttemptError.retryUnavailable
    }

    func newContactAddress(account _: OnchainAccount, isCurrent _: @escaping @Sendable () -> Bool) async throws -> OnchainAddress {
        throw OnchainSendAttemptError.retryUnavailable
    }

    func revealReceiveAddresses(account _: OnchainAccount, toIndex _: UInt32, isCurrent _: @escaping @Sendable () -> Bool) async throws {}

    /// What the wallet monitors. Nil when it cannot say.
    var monitored: [Bitkit.AddressType]? = []
    /// Changes of the address types: called with "add taproot" and the like, and may fail them.
    var onTypeChange: (@MainActor (String) throws -> Void)?

    var monitoredError: Error?
    /// What happens while the wallet is asked what it monitors.
    var onMonitored: (@MainActor () -> Void)?

    func monitoredAddressTypes() async throws -> [Bitkit.AddressType] {
        await onMonitored?()
        if let monitoredError {
            throw monitoredError
        }
        guard let monitored else { throw OnchainSendAttemptError.retryUnavailable }
        return monitored
    }

    func setPrimaryAddressType(_ type: Bitkit.AddressType) async throws {
        try await onTypeChange?("primary \(type.stringValue)")
    }

    func addMonitoredAddressType(_ type: Bitkit.AddressType) async throws {
        try await onTypeChange?("add \(type.stringValue)")
    }

    func removeMonitoredAddressType(_ type: Bitkit.AddressType) async throws {
        try await onTypeChange?("remove \(type.stringValue)")
        removedTypes.append(type)
    }

    var outputs: [OnchainUtxo] = []

    func spendableOutputs() async throws -> [OnchainUtxo] {
        outputs
    }

    /// The coins each choice was made among, nil for all of them.
    var pickedFrom: [[OnchainOutpoint]?] = []

    /// The coins a payment needs at a rate.
    var coinsAtRate: (UInt64) throws -> [OnchainUtxo] = { _ in [] }

    func selectUtxos(
        targetSats _: UInt64, satsPerVByte: UInt64, algorithm _: OnchainCoinSelection, from: [OnchainOutpoint]?
    ) async throws -> [OnchainUtxo] {
        pickedFrom.append(from)
        return try coinsAtRate(satsPerVByte)
    }

    /// The price of a payment by its amount. Without it no payment can be priced.
    var paymentFee: ((UInt64) throws -> UInt64)?

    func totalFee(address _: String, amountSats: UInt64, satsPerVByte _: UInt64, utxos _: [OnchainOutpoint]?) async throws -> UInt64 {
        guard let paymentFee else { throw OnchainSendAttemptError.retryUnavailable }
        return try paymentFee(amountSats)
    }

    /// What a send of everything would do at a rate. Without it that is not known.
    var sendAllQuote: ((UInt64) throws -> Bitkit.OnchainSendAllQuote)?

    /// The coins each quote named.
    private(set) var quotedCoins: [[OnchainOutpoint]?] = []

    func quoteSendAll(address _: String, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> Bitkit.OnchainSendAllQuote {
        quotedCoins.append(utxos)
        guard let sendAllQuote else { throw OnchainSendAttemptError.retryUnavailable }
        return try sendAllQuote(satsPerVByte)
    }

    /// The rate a child of a transaction needs, from its txid and the app's own rate. Without it that is not known.
    var cpfpRate: ((String, UInt64?) throws -> UInt64)?

    func cpfpFeeRate(parentTxid: String, ownSatsPerVByte: UInt64?) async throws -> UInt64 {
        guard let cpfpRate else { throw OnchainSendAttemptError.retryUnavailable }
        return try cpfpRate(parentTxid, ownSatsPerVByte)
    }

    /// The boost of a transaction at a rate. Without it no boost can be made.
    var onPrepareBoost: ((_ txid: String, _ rate: UInt64) async throws -> Bitkit.PreparedOnchainSend)?

    /// What was asked for, as "bump 5" and "child 5".
    private(set) var boosts: [String] = []

    func prepareBumpFeeByRbf(txid: String, satsPerVByte: UInt64) async throws -> Bitkit.PreparedOnchainSend {
        try await prepareBoost("bump", txid, satsPerVByte)
    }

    func prepareAccelerateByCpfp(txid: String, satsPerVByte: UInt64) async throws -> Bitkit.PreparedOnchainSend {
        try await prepareBoost("child", txid, satsPerVByte)
    }

    private func prepareBoost(_ kind: String, _ txid: String, _ rate: UInt64) async throws -> Bitkit.PreparedOnchainSend {
        boosts.append("\(kind) \(rate)")
        guard let onPrepareBoost else { throw OnchainSendAttemptError.retryUnavailable }
        return try await onPrepareBoost(txid, rate)
    }

    /// The wallet's own transactions in no block. Nil when they cannot be read.
    var entries: [OnchainBroadcastEntry]? = []

    func pendingBroadcasts() async throws -> [OnchainBroadcastEntry] {
        guard let entries else { throw OnchainSendAttemptError.retryUnavailable }
        return entries
    }

    /// What sending a dropped payment again answers. Without it that cannot be done.
    var onSendAgain: ((String, PaykitPreciseInstant?) throws -> OnchainSendOutcome)?

    func sendAgain(txid: String, deadline: PaykitPreciseInstant?) async throws -> OnchainSendOutcome {
        guard let onSendAgain else { throw OnchainSendAttemptError.retryUnavailable }
        return try onSendAgain(txid, deadline)
    }

    var onSync: (@MainActor () async -> Void)?

    var syncError: Error?

    func sync() async throws {
        await onSync?()
        if let syncError {
            throw syncError
        }
    }
}
