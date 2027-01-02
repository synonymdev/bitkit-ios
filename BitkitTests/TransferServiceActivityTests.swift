@testable import Bitkit
import BitkitCore
import Combine
import LDKNode
import SwiftUI
import XCTest

/// Regression coverage for the hardware-wallet pending transfer activity. `OnchainActivity.channelId`
/// must hold the LDK `channelId.description` (BOLT id) — it is matched that way by
/// `ChannelDetailsViewModel.findChannel` — never the Blocktank order's short channel id. Storing the
/// SCID there breaks the Connection/channel lookup; the correct BOLT id is set later by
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

    private func makeService() -> Bitkit.TransferService {
        Bitkit.TransferService(
            storage: Bitkit.TransferStorage(defaults: transferDefaults),
            lightningService: .shared
        )
    }

    @MainActor
    private func makeWallet(attempts: OnchainSendAttemptService) -> WalletViewModel {
        WalletViewModel(
            transferService: makeService(), sheetViewModel: SheetViewModel(),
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
            let route = await SendConfirmationView.onchainPendingRoute(txid: txid, using: service)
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
        let unsentRoute = await SendConfirmationView.onchainPendingRoute(using: service)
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
    func testPendingResumeShowsEarlierActivityWithoutSuccessForNewUnsentAmount() async throws {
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
        let confirmedCallback = Bitkit.LightningService.shared.onchainTransactionConfirmed
        let receivedCallback = Bitkit.LightningService.shared.onchainTransactionReceived
        defer {
            Bitkit.LightningService.shared.onchainTransactionConfirmed = confirmedCallback
            Bitkit.LightningService.shared.onchainTransactionReceived = receivedCallback
        }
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
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil,
            routingCacheResetAttempted: false, attemptService: restarted,
            navigationPath: Binding(get: { path }, set: { path = $0 })
        )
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
        XCTAssertTrue(path.isEmpty, "Original local resume must not navigate to success for the new unsent payment")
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
        let received = Bitkit.LightningService.shared.onchainTransactionReceived
        let confirmed = Bitkit.LightningService.shared.onchainTransactionConfirmed
        defer {
            Bitkit.LightningService.shared.onchainTransactionReceived = received
            Bitkit.LightningService.shared.onchainTransactionConfirmed = confirmed
        }
        let wallet = makeWallet(attempts: attempts)
        var path: [SendRoute] = []
        let context = OnchainSendPendingContext(attemptId: id, walletId: walletId, txid: txid)
        let view = SendPendingScreen(
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil,
            routingCacheResetAttempted: false, attemptService: attempts, ordinaryPendingContext: context,
            navigationPath: Binding(get: { path }, set: { path = $0 })
        )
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
    }

    @MainActor
    func testHardwareSendRecordsSentActivityInItsWallet() async throws {
        let walletId = "trezor:original-ios-wallet"
        let txid = String(repeating: "ef", count: 32)
        let result = HwFundingBroadcastResult(txId: txid, miningFeeSats: 100, feeRate: 2, totalSpent: 1334)
        await HwSendSignView.recordPaymentResult(
            result, walletId: walletId, address: "bcrt1qoriginal", amount: 1234, tags: ["original tag"]
        )
        let completed = try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
        XCTAssertEqual(completed?.walletId, walletId)
        XCTAssertEqual(completed?.txId, txid)
        XCTAssertEqual(completed?.value, 1234)
        XCTAssertEqual(completed?.fee, 100)
    }

    @MainActor
    func testRecordingAHardwareSendAgainKeepsTheContactTheUserChose() async throws {
        let walletId = "trezor:original-ios-wallet"
        let payee = "pubky" + String(repeating: "y", count: 52), chosen = "pubky" + String(repeating: "x", count: 52)
        for (index, choice) in [chosen, nil].enumerated() {
            let txid = String(repeating: "e\(index)", count: 32)
            let result = HwFundingBroadcastResult(txId: txid, miningFeeSats: 100, feeRate: 2, totalSpent: 1334)
            func record() async throws -> String? {
                await HwSendSignView.recordPaymentResult(
                    result, walletId: walletId, address: "bcrt1qoriginal", amount: 1234, contactPublicKey: payee, tags: []
                )
                return try await activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)?.contact
            }
            let first = try await record()
            XCTAssertEqual(first, payee)
            try await activity.setContact(choice, forActivity: txid, walletId: walletId)

            let again = try await record()

            XCTAssertEqual(again, choice)
        }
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
        let confirmed = Bitkit.LightningService.shared.onchainTransactionConfirmed
        let received = Bitkit.LightningService.shared.onchainTransactionReceived
        defer {
            Bitkit.LightningService.shared.onchainTransactionConfirmed = confirmed
            Bitkit.LightningService.shared.onchainTransactionReceived = received
        }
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
    func testReceivedEventPreservesCompletedOrdinaryContactEdits() async throws {
        let confirmedCallback = Bitkit.LightningService.shared.onchainTransactionConfirmed
        let receivedCallback = Bitkit.LightningService.shared.onchainTransactionReceived
        defer {
            Bitkit.LightningService.shared.onchainTransactionConfirmed = confirmedCallback
            Bitkit.LightningService.shared.onchainTransactionReceived = receivedCallback
        }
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
            await Bitkit.LightningService.shared.onchainTransactionReceived?(txid.uppercased())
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
    func testReceivedExactRequestAndOrderObservationPromotesBeforeConfirmation() async throws {
        let confirmed = Bitkit.LightningService.shared.onchainTransactionConfirmed
        let received = Bitkit.LightningService.shared.onchainTransactionReceived
        defer {
            Bitkit.LightningService.shared.onchainTransactionConfirmed = confirmed
            Bitkit.LightningService.shared.onchainTransactionReceived = received
        }
        for isOrder in [false, true] {
            for refused in [false, true] {
                transferDefaults.removeObject(forKey: "transfers")
                let store = MemoryAttemptStore()
                let txid = String(repeating: isOrder ? "cd" : "ab", count: 32)
                let sender = AttemptNodeMock(result: refused ? .rejected(txid: txid, reason: "fixture refusal") : .unknown(txid: txid))
                let request = OnchainSendRequestID(paymentRequestId: UUID().uuidString,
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
                let wallet = makeWallet(attempts: service)
                await Bitkit.LightningService.shared.onchainTransactionReceived?(String(repeating: "ef", count: 32))
                XCTAssertNotEqual(store.snapshot().first?.status, .accepted)
                await Bitkit.LightningService.shared.onchainTransactionReceived?(txid)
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

    @MainActor
    func testNativeExactObservationFinishesUnknownAndRejectedOrdinaryActivityAndAck() async throws {
        let confirmedCallback = Bitkit.LightningService.shared.onchainTransactionConfirmed
        let receivedCallback = Bitkit.LightningService.shared.onchainTransactionReceived
        defer {
            Bitkit.LightningService.shared.onchainTransactionConfirmed = confirmedCallback
            Bitkit.LightningService.shared.onchainTransactionReceived = receivedCallback
        }
        for (index, status) in [OnchainSendResult.unknown(txid: String(repeating: "ab", count: 32)),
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
            let wallet = makeWallet(attempts: restarted)
            XCTAssertNotNil(Bitkit.LightningService.shared.onchainTransactionReceived, "App observation callback must be installed")
            await Bitkit.LightningService.shared.onchainTransactionReceived?(String(repeating: "ef", count: 32))
            XCTAssertEqual(store.snapshot().first?.localFollowupComplete, false)
            await Bitkit.LightningService.shared.onchainTransactionReceived?(txid.uppercased())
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

    func testASendPendingOpenedAfterARequestSendSettledReadsItsSavedActivity() async throws {
        let txid = String(repeating: "ab", count: 32)
        var settled = OnchainSendAttempt(
            id: UUID(), walletId: "node-0",
            requestId: OnchainSendRequestID(paymentRequestId: "request", counterparty: "payee", billingPeriodStartsAt: nil),
            orderId: nil, address: "bcrt1qrequest", amountSats: 1000, isMaxAmount: false, status: .accepted, txid: txid
        )
        settled.localFollowupComplete = true
        let store = MemoryAttemptStore()
        try store.save([settled])
        let service = OnchainSendAttemptService(store: store)
        let context = OnchainSendPendingContext(attemptId: settled.id, walletId: "node-0", txid: txid)

        // Its activity not saved yet, the screen keeps waiting rather than showing a payment it can't read.
        await assertThrowsAsync { _ = try await service.resolveAcceptedRequestSend(context: context) } _: { error in
            guard case .localFollowupNotSaved = error as? OnchainSendAttemptError else { return XCTFail("\(error)") }
        }

        try await activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .sent, txId: txid, value: 1000, fee: 100, feeRate: 1,
            address: "bcrt1qrequest", confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: 1, updatedAt: 1, seenAt: 1
        )))
        let resolution = try await service.resolveAcceptedRequestSend(context: context)

        XCTAssertEqual(resolution?.attemptId, settled.id)
        XCTAssertEqual(resolution?.amountSats, 1000)
        XCTAssertEqual(resolution?.activity.txId, txid)
    }

    func testOnlyAReceivedActivityCountsAsAChannelsOnchainActivity() async throws {
        func onchain(_ id: String, _ txType: PaymentType) -> Activity {
            .onchain(OnchainActivity(
                walletId: WalletScope.default,
                id: id,
                txType: txType,
                txId: id,
                value: 1000,
                fee: 500,
                feeRate: 2,
                address: "bc1q...",
                confirmed: true,
                timestamp: 1,
                isBoosted: false,
                boostTxIds: [],
                isTransfer: true,
                doesExist: true,
                confirmTimestamp: 123,
                channelId: "closedchan",
                transferTxId: nil,
                contact: nil,
                createdAt: 1,
                updatedAt: 1,
                seenAt: 1
            ))
        }
        try await activity.insert(onchain("funding", .sent))

        let afterFunding = await activity.hasOnchainActivityForChannel(channelId: "closedchan")
        try await activity.insert(onchain("sweep", .received))
        let afterSweep = await activity.hasOnchainActivityForChannel(channelId: "closedchan")

        XCTAssertFalse(afterFunding)
        XCTAssertTrue(afterSweep)
    }

    func testACloseReceiptThatLeftTheMempoolIsNoChannelOnchainActivity() async throws {
        // A force close replaced the cooperative close: its receipt keeps the channel ID but no longer exists.
        try await activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default,
            id: "coopclose",
            txType: .received,
            txId: "coopclose",
            value: 99724,
            fee: 0,
            feeRate: 2,
            address: "bc1q...",
            confirmed: false,
            timestamp: 1,
            isBoosted: false,
            boostTxIds: [],
            isTransfer: true,
            doesExist: false,
            confirmTimestamp: nil,
            channelId: "replacedchan",
            transferTxId: nil,
            contact: nil,
            createdAt: 1,
            updatedAt: 1,
            seenAt: 1
        )))

        let hasActivity = await activity.hasOnchainActivityForChannel(channelId: "replacedchan")

        XCTAssertFalse(hasActivity)
    }
}
