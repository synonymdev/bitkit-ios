@testable import Bitkit
import LDKNode
import os
import XCTest

@MainActor
final class WalletViewModelReceiveTests: XCTestCase {
    func testAWalletBuiltAsideLeavesTheUsdtWalletPaymentsAndBackupsUse() {
        let previous = BackupService.shared.usdtWallet
        defer { BackupService.shared.usdtWallet = previous }
        let shown = WalletViewModel()
        BackupService.shared.usdtWallet = shown.usdtWallet

        // SwiftUI builds the scene's objects again at a redraw and drops them.
        let dropped = WalletViewModel()

        XCTAssertTrue(BackupService.shared.usdtWallet === shown.usdtWallet)
        XCTAssertFalse(dropped === shown)
    }

    func testReceiveLightningInvoiceRequiresReadyChannel() {
        let wallet = WalletViewModel()
        wallet.channels = [
            .mock(isChannelReady: false, isUsable: false, inboundCapacityMsat: 50_000_000),
        ]

        XCTAssertFalse(wallet.canCreateReceiveLightningInvoice(amountSats: nil))
        XCTAssertEqual(wallet.totalReadyInboundLightningSats, 0)
    }

    func testReceiveLightningInvoiceUsesReadyInboundCapacityOnly() {
        let wallet = WalletViewModel()
        wallet.channels = [
            .mock(isChannelReady: false, isUsable: false, inboundCapacityMsat: 100_000_000),
            .mock(isChannelReady: true, isUsable: false, inboundCapacityMsat: 25_000_000),
        ]

        XCTAssertEqual(wallet.totalReadyInboundLightningSats, 25000)
        XCTAssertTrue(wallet.canCreateReceiveLightningInvoice(amountSats: 25000))
        XCTAssertFalse(wallet.canCreateReceiveLightningInvoice(amountSats: 25001))
    }

    func testOverlappingReceiveRefreshesReuseAnAddressBeforeItIsPublished() async throws {
        snapshotAppDefaultsDomain()
        let wallet = try ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: makeReservations()
        )
        wallet.onchainAddress = ""
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running

        let firstAddressPrepared = expectation(description: "First refresh is ready to persist metadata")
        var releaseFirstRefresh: CheckedContinuation<Void, Never>?
        wallet.beforeFirstMetadataPersistence = {
            await withCheckedContinuation {
                releaseFirstRefresh = $0
                firstAddressPrepared.fulfill()
            }
        }
        let older = Task { try await wallet.refreshBip21() }
        defer {
            releaseFirstRefresh?.resume()
            older.cancel()
        }

        await fulfillment(of: [firstAddressPrepared], timeout: 5)
        XCTAssertTrue(wallet.onchainAddress.isEmpty)
        wallet.invoiceNote = "latest"
        try await wallet.refreshBip21()
        releaseFirstRefresh?.resume()
        releaseFirstRefresh = nil
        try await older.value

        XCTAssertEqual(wallet.derivationCount, 1)
        XCTAssertEqual(wallet.onchainAddress, "\(Self.prefix)receive0")
        XCTAssertEqual(wallet.bip21, "bitcoin:\(Self.prefix)receive0?message=latest")
    }

    func testAnotherPhonesMergedReservationsReplaceTheShownReceiveAddressWithItsTags() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.storedTags = ["bcrt1qshown": ["rent"]]
        }

        XCTAssertTrue(wallet.onchainAddress.hasPrefix("bcrt1qreceive"))
        XCTAssertEqual(wallet.persistedTags.last, ["rent"])
    }

    func testAReplacedReceiveRequestKeepsItsInvoicesTags() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.bolt11 = "lnbcrt1shown"
            wallet.invoiceHashes = ["lnbcrt1shown": "hash-shown"]
            wallet.storedTags = ["hash-shown": ["food"]]
        }

        XCTAssertEqual(wallet.persistedTags.last, ["food"])
    }

    func testAReplacedReceiveRequestWhoseTagsFailToSaveIsStillBuilt() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.storedTags = ["bcrt1qshown": ["rent"]]
            wallet.failsTagSaves = true
        }

        XCTAssertEqual(wallet.persistedTags, [])
    }

    func testARefreshStartedWhileTheTagsAreReadBuildsTheReplacementAlone() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.storedTags = ["bcrt1qshown": ["rent"]]
            wallet.beforeFirstTagLookup = { try? await wallet.refreshBip21() }
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(wallet.metadataPersistenceCount, 1)
        XCTAssertEqual(wallet.persistedTags, [["rent"]])
    }

    func testARefreshStartedWhileTheReplacementIsBuiltTakesTheReplacedAddressTags() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.storedTags = ["bcrt1qshown": ["rent"]]
            wallet.beforeFirstMetadataPersistence = { try? await wallet.refreshBip21() }
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(wallet.persistedTags, [["rent"]])
    }

    func testARefreshStartedWhileTheReplacementIsBuiltTakesTheReplacedInvoicesTags() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.bolt11 = "lnbcrt1shown"
            wallet.invoiceHashes = ["lnbcrt1shown": "hash-shown"]
            wallet.storedTags = ["hash-shown": ["food"]]
            wallet.beforeFirstMetadataPersistence = { try? await wallet.refreshBip21() }
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(wallet.persistedTags, [["food"]])
    }

    func testANewReceiveRequestTakesNoTagsFromAReplacedOne() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.storedTags = ["bcrt1qshown": ["rent"]]
            wallet.failsTagSaves = true
        }
        wallet.failsTagSaves = false

        _ = try await wallet.refreshReceiveRequest(forceRefreshBolt11: false, resetTags: true)

        XCTAssertEqual(wallet.persistedTags, [[]])
    }

    /// A shown request for `bcrt1qshown`, replaced after a merge on the wallet's own store. The store and the wallet share
    /// the app's defaults, as in the app, so the store clears the cached request before the wallet hears of it.
    private func replacedReceiveRequest(_ setUp: (ReceiveWalletSpy) -> Void) async throws -> ReceiveWalletSpy {
        snapshotAppDefaultsDomain()
        // Reservations an earlier run left in the app's defaults would hold back the addresses these tests allocate.
        UserDefaults.standard.removeObject(forKey: "privatePaykitAddressReservations")
        let reservations = ReceiveAddressReservationStore(
            defaults: .standard, operations: .init(resolve: { _, index in "bcrt1qreceive\(index)" }, reveal: { _, _, _ in })
        )
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
        )
        wallet.onchainAddress = "bcrt1qshown"
        wallet.bolt11 = ""
        wallet.bip21 = "bitcoin:bcrt1qshown"
        wallet.nodeLifecycleState = .running
        setUp(wallet)

        await reservations.mergeBackup([:], legacyPublicAddresses: ["bcrt1qlegacy-\(UUID().uuidString)"])
        for _ in 0 ..< 100 where wallet.bip21.isEmpty || wallet.bip21.contains("bcrt1qshown") {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertTrue(wallet.bip21.hasPrefix("bitcoin:bcrt1qreceive"), wallet.bip21)
        return wallet
    }

    func testSupersededEligibilityCheckCannotAllocateAfterTheNewerAddressCommits() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let lookup = ReceiveGate("Older eligibility lookup")
        let pauseFirstResolution = OSAllocatedUnfairLock(initialState: true)
        // Index 0 went to a Paykit endpoint, so LDK derives past it.
        let reservations = try makeReservations(reservedIndexes: [0]) { index in
            if pauseFirstResolution.withLock({ first in
                defer { first = false }
                return first
            }) {
                await lookup.wait()
            }
            return "\(Self.prefix)receive\(index)"
        }
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
        )
        wallet.firstDerivedIndex = 1
        wallet.onchainAddress = "\(Self.prefix)receive0"
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running

        let older = Task { try await wallet.refreshBip21() }
        defer {
            lookup.release()
            older.cancel()
        }
        await fulfillment(of: [lookup.started], timeout: 5)
        try await wallet.refreshBip21()
        XCTAssertEqual(wallet.onchainAddress, "\(Self.prefix)receive1")

        lookup.release()
        try await older.value
        XCTAssertEqual(wallet.derivationCount, 1, "Only the newer refresh derives an ordinary Receive address")
        XCTAssertEqual(wallet.onchainAddress, "\(Self.prefix)receive1")
        XCTAssertNil(wallet.receiveInvoiceError)
    }

    func testReceiveSkipsCachedAndDerivedAddressesReservedForPaykit() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let legacyAddress = "\(Self.prefix)receive2"
        let reservations = try makeReservations(reservedIndexes: [0, 1], legacyPublicAddresses: [legacyAddress])
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
        )
        wallet.firstDerivedIndex = 2
        wallet.onchainAddress = "\(Self.prefix)receive1"
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running

        try await wallet.refreshBip21()

        XCTAssertEqual(wallet.derivationCount, 2, "The legacy public address is derived once and skipped")
        XCTAssertEqual(wallet.onchainAddress, "\(Self.prefix)receive3")
        XCTAssertEqual(wallet.bip21, "bitcoin:\(Self.prefix)receive3")
    }

    func testTypeChangeBlocksReceiveUntilTheSelectedAddressIsReady() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let wallet = ReceiveWalletSpy()
        let previousRequest = "bitcoin:old-address?amount=0.00000123&lightning=old-invoice"
        wallet.onchainAddress = "old-address"
        wallet.bolt11 = "old-invoice"
        wallet.bip21 = previousRequest
        wallet.nodeLifecycleState = .running
        let previousRefreshID = wallet.receiveAddressTypeRefreshID
        let hash = ReceiveGate("Old address hash lookup")
        wallet.beforeFirstHashResolution = { await hash.wait() }
        let older = Task { try await wallet.refreshBip21() }
        defer {
            hash.release()
            older.cancel()
        }

        await fulfillment(of: [hash.started], timeout: 5)
        wallet.setReceiveAddressTypeChanging(true)
        UserDefaults.standard.set("taproot", forKey: "selectedAddressType")
        try await wallet.refreshBip21()
        XCTAssertEqual(wallet.metadataPersistenceCount, 0)
        XCTAssertEqual(wallet.bip21, previousRequest)
        XCTAssertTrue(wallet.isReceiveAddressTypeRefreshPending)
        XCTAssertNil(wallet.receiveAddressTypeRefreshID)

        wallet.onchainAddress = "new-address"
        wallet.bip21 = "bitcoin:new-address"
        wallet.setReceiveAddressTypeChanging(false)
        let newRefreshID = try XCTUnwrap(wallet.receiveAddressTypeRefreshID)
        XCTAssertNotEqual(newRefreshID, previousRefreshID)
        XCTAssertTrue(wallet.isReceiveAddressTypeRefreshPending, "Settings only wrote a Bitcoin address")
        try await wallet.refreshBip21()
        XCTAssertEqual(wallet.receiveAddressTypeRefreshID, newRefreshID, "Publishing must not restart the QR task")
        XCTAssertFalse(wallet.isReceiveAddressTypeRefreshPending)
        XCTAssertTrue(wallet.bolt11.isEmpty, "Do not retain the old amount-bearing Lightning invoice")
        hash.release()
        try await older.value

        XCTAssertEqual(wallet.onchainAddress, "new-address")
        XCTAssertEqual(wallet.bip21, "bitcoin:new-address")
        XCTAssertEqual(wallet.metadataPersistenceCount, 1)
        XCTAssertNil(wallet.receiveInvoiceError)
    }

    func testAddressTypeRollbackStillRequiresARequestWithTheCurrentAmount() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let wallet = ReceiveWalletSpy()
        wallet.onchainAddress = "previous-address"
        wallet.bip21 = "bitcoin:previous-address?amount=0.00000123"
        wallet.bolt11 = ""
        wallet.nodeLifecycleState = .running
        let previousRefreshID = wallet.receiveAddressTypeRefreshID

        wallet.setReceiveAddressTypeChanging(true)
        UserDefaults.standard.set("taproot", forKey: "selectedAddressType")
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        wallet.setReceiveAddressTypeChanging(false)

        XCTAssertTrue(wallet.isReceiveAddressTypeRefreshPending)
        let retryRefreshID = try XCTUnwrap(wallet.receiveAddressTypeRefreshID)
        XCTAssertNotEqual(retryRefreshID, previousRefreshID, "Rollback must also restart the QR task")
        try await wallet.refreshBip21()

        XCTAssertFalse(wallet.isReceiveAddressTypeRefreshPending)
        XCTAssertEqual(wallet.bip21, "bitcoin:previous-address")
        XCTAssertEqual(wallet.receiveAddressTypeRefreshID, retryRefreshID)
    }

    func testRetiredWalletSessionCannotCommitAddressOrQueuedMetadata() async throws {
        snapshotAppDefaultsDomain()
        let session = SessionManager()
        func makeWallet() -> ReceiveWalletSpy {
            let wallet = ReceiveWalletSpy(
                transferService: TransferService(lightningService: .shared),
                sheetViewModel: SheetViewModel(),
                feeEstimatesManager: FeeEstimatesManager(),
                receiveSessionIsCurrent: session.receiveSessionIsCurrent
            )
            wallet.nodeLifecycleState = .running
            return wallet
        }
        let oldWallet = makeWallet()
        oldWallet.onchainAddress = "same-wallet-address"
        oldWallet.bolt11 = ""
        oldWallet.bip21 = ""
        oldWallet.invoiceNote = "old"
        let metadataWrite = ReceiveGate("Old session metadata queued")
        oldWallet.beforeFirstMetadataPersistence = { await metadataWrite.wait() }
        let older = Task { try await oldWallet.refreshBip21() }
        defer {
            metadataWrite.release()
            older.cancel()
        }

        await fulfillment(of: [metadataWrite.started], timeout: 5)
        session.bump()
        let newWallet = makeWallet()
        newWallet.invoiceNote = "new"
        try await newWallet.refreshBip21()
        metadataWrite.release()
        try await older.value

        XCTAssertEqual(newWallet.bip21, "bitcoin:same-wallet-address?message=new")
        XCTAssertEqual(oldWallet.metadataPersistenceCount, 0)
        XCTAssertEqual(newWallet.metadataPersistenceCount, 1)
        XCTAssertNil(oldWallet.receiveInvoiceError)
    }

    func testDirectAddressTypeChangeDuringHashDoesNotPersistMetadataOrReportCancellation() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let wallet = ReceiveWalletSpy()
        wallet.onchainAddress = "old-address"
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running
        let hash = ReceiveGate("Hash lookup before an external type change")
        wallet.beforeFirstHashResolution = { await hash.wait() }
        let older = Task { try await wallet.refreshBip21() }
        defer {
            hash.release()
            older.cancel()
        }

        await fulfillment(of: [hash.started], timeout: 5)
        UserDefaults.standard.set("taproot", forKey: "selectedAddressType")
        hash.release()
        try await older.value

        XCTAssertTrue(wallet.bip21.isEmpty)
        XCTAssertEqual(wallet.metadataPersistenceCount, 0)
        XCTAssertNil(wallet.receiveInvoiceError)
    }

    func testCancellingQrRefreshPreventsTheQueuedTagReset() async throws {
        snapshotAppDefaultsDomain()
        let wallet = ReceiveWalletSpy()
        wallet.onchainAddress = "cached-address"
        wallet.bolt11 = ""
        wallet.bip21 = "bitcoin:cached-address"
        wallet.nodeLifecycleState = .running
        let reset = ReceiveGate("QR tag reset reached the write boundary")
        wallet.beforeFirstMetadataTagReset = { await reset.wait() }
        let refresh = Task { try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, resetTags: true) }
        defer {
            reset.release()
            refresh.cancel()
        }

        await fulfillment(of: [reset.started], timeout: 5)
        refresh.cancel()
        reset.release()
        do {
            _ = try await refresh.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}

        XCTAssertEqual(wallet.metadataTagResetCount, 0)
        try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, resetTags: true)
        XCTAssertEqual(wallet.metadataTagResetCount, 1)
    }

    func testFreshCachedBitcoinRequestDoesNotReuseThePreviousAmountOrLightningInvoice() async throws {
        snapshotAppDefaultsDomain()
        let wallet = ReceiveWalletSpy()
        wallet.onchainAddress = "cached-address"
        wallet.bolt11 = "old-invoice"
        wallet.bip21 = "bitcoin:cached-address?amount=0.00000123&lightning=old-invoice"
        wallet.nodeLifecycleState = .stopped
        wallet.offersLightningInvoice = true

        let published = try await wallet.refreshReceiveRequest(
            forceRefreshBolt11: true, resetTags: true, allowsLightning: false
        )

        XCTAssertTrue(published)
        XCTAssertEqual(wallet.bip21, "bitcoin:cached-address")
        XCTAssertTrue(wallet.bolt11.isEmpty)
        XCTAssertEqual(wallet.invoiceCreationCount, 0)
    }

    func testSupersededQrRefreshReportsThatItDidNotPublish() async throws {
        snapshotAppDefaultsDomain()
        let wallet = ReceiveWalletSpy()
        wallet.onchainAddress = "cached-address"
        wallet.bolt11 = ""
        wallet.bip21 = "bitcoin:cached-address"
        wallet.nodeLifecycleState = .running
        let reset = ReceiveGate("QR tag reset reached the write boundary")
        wallet.beforeFirstMetadataTagReset = { await reset.wait() }
        let opening = Task { try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, resetTags: true) }
        defer {
            reset.release()
            opening.cancel()
        }

        await fulfillment(of: [reset.started], timeout: 5)
        try await wallet.refreshBip21()
        reset.release()
        let supersededResult = try await opening.value
        XCTAssertFalse(supersededResult, "A QR task must retain its pending reset when a competing refresh publishes")
        XCTAssertEqual(wallet.metadataTagResetCount, 0)

        let currentResult = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, resetTags: true)
        XCTAssertTrue(currentResult)
        XCTAssertEqual(wallet.metadataTagResetCount, 1)
    }

    func testCancellingReceiveWhileMetadataIsQueuedPreventsTheWrite() async throws {
        snapshotAppDefaultsDomain()
        let wallet = ReceiveWalletSpy()
        wallet.onchainAddress = "cached-address"
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running
        let write = ReceiveGate("Metadata queued")
        wallet.beforeFirstMetadataPersistence = { await write.wait() }
        let refresh = Task { try await wallet.refreshBip21() }
        defer {
            write.release()
            refresh.cancel()
        }

        await fulfillment(of: [write.started], timeout: 5)
        refresh.cancel()
        write.release()
        do {
            try await refresh.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}

        XCTAssertEqual(wallet.metadataPersistenceCount, 0)
        XCTAssertTrue(wallet.bip21.isEmpty)
    }

    func testRetiredReservationLookupCannotClearAReplacementReceiveAddress() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        let derivations = OSAllocatedUnfairLock(initialState: UInt32(0))
        let sessionIsCurrent = OSAllocatedUnfairLock(initialState: true)
        let lookup = ReceiveGate("Reserved cache lookup")
        let store = try makeReservations(defaults: defaults, reservedIndexes: [0]) { index in
            await lookup.wait()
            return "\(Self.prefix)receive\(index)"
        }
        defaults.set("\(Self.prefix)receive0", forKey: "onchainAddress")
        let older = Task {
            try await store.nextNonReservedReceiveAddress(
                addressType: .nativeSegwit, isCurrent: { sessionIsCurrent.withLock { $0 } }
            ) { _, _ in
                derivations.withLock { count in
                    defer { count += 1 }
                    return .init(address: "\(Self.prefix)receive\(count + 1)", index: count + 1)
                }
            }
        }
        defer {
            lookup.release()
            older.cancel()
        }

        await fulfillment(of: [lookup.started], timeout: 5)
        sessionIsCurrent.withLock { $0 = false }
        defaults.set("\(Self.prefix)replacement", forKey: "onchainAddress")
        lookup.release()
        do {
            _ = try await older.value
            XCTFail("Expected retirement to cancel the allocation")
        } catch is CancellationError {}

        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), "\(Self.prefix)replacement")
        XCTAssertEqual(derivations.withLock { $0 }, 0)
    }

    func testRetiringReceiveWhileLdkDerivationIsQueuedPreventsAllocation() async throws {
        snapshotAppDefaultsDomain()
        let derivation = ReceiveGate("Derivation queued")
        let wallet = try ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: makeReservations()
        )
        wallet.beforeFirstDerivation = { await derivation.wait() }
        wallet.onchainAddress = ""
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running
        let older = Task { try await wallet.refreshBip21() }
        defer {
            derivation.release()
            older.cancel()
        }

        await fulfillment(of: [derivation.started], timeout: 5)
        wallet.setReceiveAddressTypeChanging(true)
        derivation.release()
        try await older.value

        XCTAssertEqual(wallet.derivationCount, 0)
        XCTAssertTrue(wallet.bip21.isEmpty)
        wallet.setReceiveAddressTypeChanging(false)
        try await wallet.refreshBip21()
        XCTAssertEqual(wallet.derivationCount, 1)
        XCTAssertEqual(wallet.onchainAddress, "\(Self.prefix)receive0")
    }

    private nonisolated static let prefix = Env.network == .bitcoin ? "bc1q" : "bcrt1q"

    /// A store on its own defaults whose ledger reserves `reservedIndexes` of native segwit, as Paykit v0.1 wrote it.
    private func makeReservations(
        defaults: UserDefaults? = nil,
        reservedIndexes: [UInt32] = [],
        legacyPublicAddresses: [String] = [],
        resolve: @escaping (UInt32) async -> String = { "\(WalletViewModelReceiveTests.prefix)receive\($0)" }
    ) throws -> ReceiveAddressReservationStore {
        let defaults = try defaults ?? XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let ledger: [String: Any] = [
            "version": 1,
            "reservedReceiveIndexesByAddressType": ["nativeSegwit": reservedIndexes],
            "contactAssignments": [:],
            "contactAssignmentHistory": [:],
            "restoredReservedReceiveIndexCeilingsByAddressType": [:],
        ]
        try defaults.set(JSONSerialization.data(withJSONObject: ledger), forKey: "privatePaykitAddressReservations")
        defaults.set(legacyPublicAddresses, forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey)
        return ReceiveAddressReservationStore(
            defaults: defaults,
            operations: .init(resolve: { await resolve($1) }, reveal: { _, _, _ in })
        )
    }

    @MainActor
    private final class ReceiveGate {
        let started: XCTestExpectation
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false

        init(_ description: String) {
            started = XCTestExpectation(description: description)
        }

        func wait() async {
            guard !released else { return }
            await withCheckedContinuation {
                continuation = $0
                started.fulfill()
            }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private final class ReceiveWalletSpy: WalletViewModel {
        var metadataPersistenceCount = 0
        var metadataTagResetCount = 0
        var offersLightningInvoice = false
        var invoiceCreationCount = 0
        var beforeFirstMetadataTagReset: (() async -> Void)?
        var beforeFirstMetadataPersistence: (() async -> Void)?
        var beforeFirstHashResolution: (() async -> Void)?
        var beforeFirstDerivation: (() async -> Void)?
        var firstDerivedIndex: UInt32 = 0
        var derivationCount = 0

        override func deriveReceiveAddress(
            addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool
        ) async throws -> Bitkit.LightningService.AddressDerivationInfo {
            let beforeDerivation = beforeFirstDerivation
            beforeFirstDerivation = nil
            await beforeDerivation?()
            guard isCurrent() else { throw CancellationError() }
            let index = firstDerivedIndex + UInt32(derivationCount)
            derivationCount += 1
            return .init(address: "\(WalletViewModelReceiveTests.prefix)receive\(index)", index: index)
        }

        override func isReceiveAddressUsed(_ address: String) async throws -> Bool {
            false
        }

        var storedTags: [String: [String]] = [:]
        var invoiceHashes: [String: String] = [:]
        var failsTagSaves = false
        struct TagSaveFailed: Error {}
        var beforeFirstTagLookup: (() async -> Void)?
        var persistedTags: [[String]] = []

        override func receiveInvoiceTags(paymentId: String, searchByAddress: Bool = false) async -> [String]? {
            let beforeLookup = beforeFirstTagLookup
            beforeFirstTagLookup = nil
            await beforeLookup?()
            return storedTags[paymentId]
        }

        override func receiveInvoicePaymentHash(invoice: String) async -> String? {
            let beforeHash = beforeFirstHashResolution
            beforeFirstHashResolution = nil
            await beforeHash?()
            return invoiceHashes[invoice]
        }

        override func resetReceiveInvoiceTags(paymentId: String?, address: String, isCurrent: @escaping @Sendable () -> Bool) async {
            let beforeReset = beforeFirstMetadataTagReset
            beforeFirstMetadataTagReset = nil
            await beforeReset?()
            if isCurrent() {
                metadataTagResetCount += 1
            }
        }

        override func persistPreActivityMetadata(
            paymentId: String, paymentHash: String?, address: String, tags: [String], isCurrent: @escaping @Sendable () -> Bool
        ) async throws {
            let beforePersist = beforeFirstMetadataPersistence
            beforeFirstMetadataPersistence = nil
            await beforePersist?()
            if failsTagSaves, !tags.isEmpty {
                throw TagSaveFailed()
            }
            if isCurrent() {
                metadataPersistenceCount += 1
                persistedTags.append(tags)
            }
        }

        override func canCreateReceiveLightningInvoice(amountSats: UInt64?) -> Bool {
            offersLightningInvoice
        }

        override func createInvoice(amountSats: UInt64?, note: String, expirySecs: UInt32?) async throws -> String {
            invoiceCreationCount += 1
            return "new-invoice"
        }
    }
}
