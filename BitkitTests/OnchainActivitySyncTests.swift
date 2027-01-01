@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class OnchainActivitySyncTests: XCTestCase {
    private let database = FileManager.default.temporaryDirectory
        .appendingPathComponent("OnchainActivitySyncTests-\(UUID().uuidString)", isDirectory: true)

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaults("activityDetachedContacts", "onchainAddress")
        _ = Bitkit.CoreService.shared
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        _ = try initDb(basePath: database.path)
    }

    override func tearDown() async throws {
        await drainCoreServiceQueue()
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(at: database)
        try await super.tearDown()
    }

    /// The saved address needs no wallet, so the request is there while the wallet opens or is busy.
    @MainActor
    func testTheSavedAddressShowsWithoutAskingTheWallet() async throws {
        snapshotAppDefaultsDomain()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: database.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: database.lastPathComponent) }
        let hold = Hold()
        let store = PrivatePaykitAddressReservationStore(defaults: defaults, operations: .init(
            next: { _, _ in
                await hold.wait()
                throw CancellationError()
            },
            resolve: { _, _ in throw OnchainWalletNotOpen() }, reveal: { _, _, _ in }, isUsed: { _ in false }
        ))
        for state in [NodeLifecycleState.starting, .stopped, .running] {
            let wallet = WalletViewModel(
                transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
                feeEstimatesManager: FeeEstimatesManager(), receiveAddressReservations: store, onchainReadiness: OnchainReadinessSource(),
                openOnchainWallet: {}, afterNodeStarted: {}, syncOnchainWallet: {}
            )
            wallet.nodeLifecycleState = state
            wallet.onchainAddress = "bcrt1qcachedunused"
            let isPublished = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, allowsLightning: false)
            XCTAssertTrue(isPublished)
            XCTAssertEqual(wallet.onchainAddress, "bcrt1qcachedunused")
            XCTAssertEqual(wallet.bip21, "bitcoin:bcrt1qcachedunused")
            XCTAssertFalse(wallet.isWaitingForReceiveAddress)
        }
        hold.release()
    }

    @MainActor
    func testAnUnusedAddressIsKeptWhileTheNodeIsStopped() async throws {
        snapshotAppDefaultsDomain()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: database.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: database.lastPathComponent) }
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let store = PrivatePaykitAddressReservationStore(defaults: defaults, operations: .init(
            next: { _, _ in throw CancellationError() },
            resolve: { _, _ in throw OnchainWalletNotOpen() }, reveal: { _, _, _ in }, isUsed: { _ in false }
        ))
        let wallet = WalletViewModel(
            transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), receiveAddressReservations: store, onchainReadiness: OnchainReadinessSource(),
            openOnchainWallet: {}, afterNodeStarted: {}, syncOnchainWallet: {}
        )
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        wallet.onchainAddress = address
        wallet.nodeLifecycleState = .stopped
        let kept = try await wallet.refreshReusableOnchainAddress()
        XCTAssertEqual(kept, address)
    }

    /// Savings shows the saved address while the look for "used" runs, and drops it when that look finds a payment.
    @MainActor
    func testASavedAddressShowsUntilTheLookFindsItUsed() async throws {
        snapshotAppDefaultsDomain()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: database.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: database.lastPathComponent) }
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let hold = Hold()
        let store = PrivatePaykitAddressReservationStore(defaults: defaults, operations: .init(
            next: { _, _ in
                await hold.wait()
                throw CancellationError()
            },
            resolve: { _, _ in throw OnchainWalletNotOpen() }, reveal: { _, _, _ in }, isUsed: { _ in false }
        ))
        let wallet = WalletViewModel(
            transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), receiveAddressReservations: store, onchainReadiness: OnchainReadinessSource(),
            openOnchainWallet: {}, afterNodeStarted: {}, syncOnchainWallet: {}
        )
        XCTAssertNil(wallet.savedOnchainRequest)
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        wallet.onchainAddress = address
        XCTAssertEqual(wallet.savedOnchainRequest, "bitcoin:\(address)")
        UserDefaults.standard.set("taproot", forKey: "selectedAddressType")
        XCTAssertNil(wallet.savedOnchainRequest, "of another type")
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")

        let txid = String(repeating: "7", count: 64)
        try await Bitkit.CoreService.shared.activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .received, txId: txid, value: 5000,
            fee: 0, feeRate: 1, address: address, confirmed: true, timestamp: 1000,
            isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: 1000,
            channelId: nil, transferTxId: nil, contact: nil, createdAt: 1000, updatedAt: 1000, seenAt: nil
        )))
        let refresh = Task { try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, allowsLightning: false) }
        await hold.waitUntilReached()
        XCTAssertNil(wallet.savedOnchainRequest, "The next one is still being made")
        hold.release()
        _ = try? await refresh.value
        // No other could be made before the app ended
        let next = WalletViewModel(
            transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), receiveAddressReservations: store, onchainReadiness: OnchainReadinessSource(),
            openOnchainWallet: {}, afterNodeStarted: {}, syncOnchainWallet: {}
        )
        XCTAssertNil(next.savedOnchainRequest)
    }

    /// A paid address goes while the next one is waited for. One the screen told a payment for stays until there is one.
    @MainActor
    func testOnlyAToldAddressStaysOnceItsPaymentIsListedAndThereIsNoOther() async throws {
        snapshotAppDefaultsDomain()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: database.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: database.lastPathComponent) }
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let txid = String(repeating: "7", count: 64)
        try await Bitkit.CoreService.shared.activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .received, txId: txid, value: 5000,
            fee: 0, feeRate: 1, address: address, confirmed: true, timestamp: 1000,
            isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: 1000,
            channelId: nil, transferTxId: nil, contact: nil, createdAt: 1000, updatedAt: 1000, seenAt: nil
        )))
        let store = PrivatePaykitAddressReservationStore(defaults: defaults, operations: .init(
            next: { _, _ in throw OnchainWalletScanOwed() },
            resolve: { _, _ in throw OnchainWalletNotOpen() }, reveal: { _, _, _ in }, isUsed: { _ in false }
        ))
        for isTold in [true, false] {
            let source = OnchainReadinessSource()
            source.requests.isTold = { _ in isTold }
            let wallet = WalletViewModel(
                transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
                feeEstimatesManager: FeeEstimatesManager(), receiveAddressReservations: store, onchainReadiness: source,
                openOnchainWallet: {}, afterNodeStarted: {}, syncOnchainWallet: {}
            )
            wallet.onchainAddress = address
            _ = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, allowsLightning: false)
            XCTAssertEqual(wallet.onchainAddress, isTold ? address : "")
            XCTAssertEqual(wallet.isWaitingForReceiveAddress, !isTold)

            // The wallet's event for the payment
            await wallet.refreshReceiveRequest(ifPaid: [address])
            XCTAssertEqual(wallet.onchainAddress, isTold ? address : "")
            guard isTold else { continue }

            // The payment has its tags, so this one is the open request's, and the next opening starts without
            try await wallet.mutateReceiveTags(.add(["food"]))
            let row = try await Bitkit.CoreService.shared.activity.getPreActivityMetadata(searchKey: address, searchByAddress: true)
            XCTAssertEqual(row?.tags, ["food"])
            _ = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, resetTags: true, allowsLightning: false)
            let next = try await Bitkit.CoreService.shared.activity.getPreActivityMetadata(searchKey: address, searchByAddress: true)
            XCTAssertEqual(next?.tags, [])
        }
    }

    func testAddressUsageIncludesEveryStoredBatchOutputAcrossWallets() async throws {
        let utility = Bitkit.CoreService.shared.utility
        for (index, walletId) in [WalletScope.default, "trezor:wallet"].enumerated() {
            let txid = String(repeating: String(index + 1), count: 64)
            let receiveAddress = "bcrt1qordinary\(index)"
            let publicAddress = "bcrt1qpublic\(index)"
            let unrelatedAddress = "bcrt1qunrelated\(index)"
            let timestamp: UInt64 = 1000
            try await Bitkit.CoreService.shared.activity.insert(.onchain(OnchainActivity(
                walletId: walletId, id: txid, txType: .received, txId: txid, value: 5000,
                fee: 0, feeRate: 1, address: receiveAddress, confirmed: true, timestamp: timestamp,
                isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: timestamp,
                channelId: nil, transferTxId: nil, contact: nil, createdAt: timestamp, updatedAt: timestamp, seenAt: nil
            )))
            let activityAddressUsed = try await utility.isAddressUsed(address: receiveAddress)
            let publicAddressUsedBeforeDetails = try await utility.isAddressUsed(address: publicAddress)
            XCTAssertTrue(activityAddressUsed)
            XCTAssertFalse(publicAddressUsedBeforeDetails)

            let details = BitkitCore.TransactionDetails(
                walletId: walletId, txId: txid, amountSats: 5000, inputs: [],
                outputs: [
                    BitkitCore.TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: receiveAddress, value: 3000, n: 0),
                    BitkitCore.TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: publicAddress, value: 2000, n: 1),
                ]
            )
            try await Bitkit.CoreService.shared.activity.applyOnchainWalletEvents([OnchainWalletEvent(
                id: UInt64(index + 1), txid: txid, own: false, history: false,
                kind: .received(transaction: OnchainEventTransaction(
                    amountSats: details.amountSats, feeSats: nil, feeRate: nil, address: receiveAddress, firstSeen: timestamp,
                    inputs: [], outputs: details.outputs
                ))
            )], walletId: walletId)

            let selectedAsActivityAddress = try await Bitkit.ServiceQueue.background(.core) {
                try BitkitCore.isAddressUsed(address: publicAddress)
            }
            let publicAddressUsed = try await utility.isAddressUsed(address: publicAddress)
            let unrelatedAddressUsed = try await utility.isAddressUsed(address: unrelatedAddress)
            XCTAssertFalse(selectedAsActivityAddress)
            XCTAssertTrue(publicAddressUsed)
            XCTAssertFalse(unrelatedAddressUsed)
        }
    }

    func testTheStoredOutputsAreReadOnceForAllAddresses() {
        let cache = Bitkit.PaidAddressesCache()
        var reads = 0
        func isPaid(_ address: String) -> Bool {
            cache.contains(address) {
                reads += 1
                return ["old"]
            }
        }
        XCTAssertTrue(isPaid("old"))
        XCTAssertFalse(isPaid("new"))
        cache.add([BitkitCore.TxOutput(scriptpubkey: "", scriptpubkeyType: "", scriptpubkeyAddress: "new", value: 1, n: 0)])
        XCTAssertTrue(isPaid("new"))
        XCTAssertEqual(reads, 1)

        // Written while the stored ones are read: this read may have missed it, and is not kept
        cache.clear()
        XCTAssertFalse(cache.contains("late") {
            cache.add([BitkitCore.TxOutput(scriptpubkey: "", scriptpubkeyType: "", scriptpubkeyAddress: "late", value: 1, n: 0)])
            return []
        })
        XCTAssertTrue(cache.contains("late") { ["late"] })
    }

    /// The on-chain wallet's own events write those, and the node would write each a second time.
    func testAnOnchainPaymentOfTheNodeIsNoActivity() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let hash = String(repeating: "ab", count: 32)
        func payment(_ kind: LDKNode.PaymentKind) -> LDKNode.PaymentDetails {
            LDKNode.PaymentDetails(
                id: hash, kind: kind, amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded, latestUpdateTimestamp: 1
            )
        }
        try await activity.syncLdkNodePayments([payment(.onchain(txid: hash, status: .unconfirmed))])
        var rows = try await activity.get(walletId: WalletScope.default)
        XCTAssertTrue(rows.isEmpty)
        try await activity.syncLdkNodePayments([payment(.bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: nil))])
        rows = try await activity.get(walletId: WalletScope.default)
        XCTAssertEqual(rows.count, 1)
    }

    func testSyncPreservesContactRemovalDuringLookup() async throws {
        let txid = String(repeating: "12", count: 32)
        let address = "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"
        let contact = "pubky" + String(repeating: "y", count: 52)
        let lookupStarted = expectation(description: "Contact lookup started")
        let gate = LookupGate()
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        activity.setPrivatePaykitContactResolvers(invoice: nil, onchainAddresses: { _, _ in
            lookupStarted.fulfill()
            await gate.wait()
            return contact
        })
        UserDefaults.standard.set(address, forKey: "onchainAddress")
        let timestamp = UInt64(Date().timeIntervalSince1970) + 10
        try await activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .received, txId: txid, value: 5000,
            fee: 0, feeRate: 1, address: address, confirmed: false, timestamp: timestamp,
            isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: nil,
            channelId: nil, transferTxId: nil, contact: nil, createdAt: timestamp, updatedAt: timestamp, seenAt: nil
        )))
        let details = BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: 5000, inputs: [],
            outputs: [BitkitCore.TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: address, value: 5000, n: 0)]
        )
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }
        let payment = LDKNode.PaymentDetails(
            id: String(repeating: "34", count: 32), kind: .onchain(txid: txid, status: .unconfirmed),
            amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded,
            latestUpdateTimestamp: timestamp
        )
        let syncing = Task { try await activity.syncPaymentsAsReleased([payment]) }
        await fulfillment(of: [lookupStarted], timeout: 5)
        do {
            try await activity.setContact(contact, forActivity: txid)
            try await activity.setContact(nil, forActivity: txid)
        } catch {
            await gate.release()
            _ = try? await syncing.value
            throw error
        }
        await gate.release()
        try await syncing.value

        let rows = try await activity.get(filter: .onchain, walletId: WalletScope.default)
        XCTAssertEqual(rows.count, 1)
        guard case let .onchain(row) = try XCTUnwrap(rows.first) else { return XCTFail("Expected onchain activity") }
        XCTAssertEqual(row.id, txid)
        XCTAssertEqual(row.txId, txid)
        XCTAssertNil(row.contact)
        XCTAssertTrue(activity.isContactDetached(activityId: txid, walletId: WalletScope.default))
    }

    func testSyncOverlappingSendKeepsOneAttributedActivityThroughConfirmation() async throws {
        let txid = String(repeating: "ab", count: 32)
        let contact = "pubky" + String(repeating: "y", count: 52)
        let lookupStarted = expectation(description: "Channel lookup started")
        let gate = LookupGate()
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in
            if await gate.shouldWait() {
                lookupStarted.fulfill()
                await gate.wait()
            }
            return nil
        })
        let timestamp = UInt64(Date().timeIntervalSince1970) + 10
        var payment = LDKNode.PaymentDetails(
            id: String(repeating: "cd", count: 32),
            kind: .onchain(txid: txid, status: .unconfirmed),
            amountMsat: 5_000_000,
            feePaidMsat: 209_000,
            direction: .outbound,
            status: .succeeded,
            latestUpdateTimestamp: timestamp
        )
        let syncing = Task { try await activity.syncPaymentsAsReleased([payment]) }
        await fulfillment(of: [lookupStarted], timeout: 5)
        let created = await activity.createSentOnchainActivityFromSendResult(
            txid: txid, address: "bcrt1qrecipient", amount: 5000, fee: 209,
            feeRate: 2, contact: contact
        )
        XCTAssertTrue(created)
        await gate.release()
        try await syncing.value

        for confirmed in [false, true] {
            if confirmed {
                payment.kind = .onchain(
                    txid: txid,
                    status: .confirmed(blockHash: String(repeating: "ef", count: 32), height: 100, timestamp: timestamp)
                )
                payment.latestUpdateTimestamp = timestamp + 1
                try await activity.syncPaymentsAsReleased([payment])
            }
            let rows = try await activity.get(filter: .onchain, walletId: WalletScope.default)
            XCTAssertEqual(rows.count, 1)
            guard case let .onchain(row) = try XCTUnwrap(rows.first) else { return XCTFail("Expected onchain activity") }
            XCTAssertEqual(row.id, txid)
            XCTAssertEqual(row.txId, txid)
            XCTAssertEqual(row.contact, contact)
            XCTAssertEqual(row.value, 5000)
            XCTAssertEqual(row.fee, 209)
            XCTAssertEqual(row.feeRate, 2)
            XCTAssertEqual(row.address, "bcrt1qrecipient")
            XCTAssertEqual(row.confirmed, confirmed)
        }
    }
}

private actor LookupGate {
    private var started = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func shouldWait() -> Bool {
        defer { started = true }
        return !started
    }

    func wait() async {
        if !released {
            await withCheckedContinuation { continuation = $0 }
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
