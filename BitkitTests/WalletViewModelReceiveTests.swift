@testable import Bitkit
import os
import XCTest

@MainActor
final class WalletViewModelReceiveTests: XCTestCase {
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

    func testReceiveRefreshCanSkipPublicSyncWithoutChangingReceiveDetails() async throws {
        snapshotAppDefaultsDomain()
        PublicPaykitService.setCleanupPending(false)
        UserDefaults.standard.set(true, forKey: PaykitFeatureFlags.uiEnabledKey)
        UserDefaults.standard.set(true, forKey: PublicPaykitService.publishingEnabledKey)
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky" + String(repeating: "y", count: 52)
        profile.authState = .authenticated
        let wallet = ReceiveWalletSpy(pubkyProfile: profile)
        let address = "receive-\(UUID().uuidString)"
        wallet.onchainAddress = address
        wallet.bolt11 = "stale-invoice"
        wallet.channels = []
        wallet.invoiceAmountSats = 1234
        wallet.invoiceNote = "test note"
        let expectedBip21 = "bitcoin:\(address)?amount=0.00001234&message=test%20note"

        try await wallet.refreshBip21(syncPublicPaykit: false)

        XCTAssertEqual(wallet.bip21, expectedBip21)
        XCTAssertTrue(wallet.bolt11.isEmpty)
        XCTAssertEqual(wallet.metadataPersistenceCount, 1)
        XCTAssertEqual(wallet.publicEndpointRefreshCount, 0)

        try await wallet.refreshBip21()

        XCTAssertEqual(wallet.bip21, expectedBip21)
        XCTAssertEqual(wallet.metadataPersistenceCount, 2)
        XCTAssertEqual(wallet.publicEndpointRefreshCount, 0)
        XCTAssertTrue(PublicPaykitService.isCleanupPending)

        PublicPaykitService.setCleanupPending(false)
        profile.authState = .idle
        try await wallet.refreshBip21()

        XCTAssertEqual(wallet.bip21, expectedBip21)
        XCTAssertEqual(wallet.metadataPersistenceCount, 3)
        XCTAssertEqual(wallet.publicEndpointRefreshCount, 0)
        XCTAssertFalse(PublicPaykitService.isCleanupPending)
    }

    func testOverlappingReceiveRefreshesReuseAnAddressBeforeItIsPublished() async throws {
        snapshotAppDefaultsDomain()
        let allocations = OSAllocatedUnfairLock(initialState: UInt32(0))
        let reservations = try PrivatePaykitAddressReservationStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            operations: .init(
                next: { _, _ in
                    let index = allocations.withLock { count in
                        defer { count += 1 }
                        return count
                    }
                    return .init(address: "bcrt1qreceive\(index)", index: index, keychain: .receive)
                },
                resolve: { _, index in "bcrt1qreceive\(index)" },
                reveal: { _, _, _ in },
                isUsed: { _ in false }
            )
        )
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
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
        let older = Task { try await wallet.refreshBip21(syncPublicPaykit: false) }
        defer {
            releaseFirstRefresh?.resume()
            older.cancel()
        }

        await fulfillment(of: [firstAddressPrepared], timeout: 5)
        XCTAssertTrue(wallet.onchainAddress.isEmpty)
        wallet.invoiceNote = "latest"
        try await wallet.refreshBip21(syncPublicPaykit: false)
        releaseFirstRefresh?.resume()
        releaseFirstRefresh = nil
        try await older.value

        XCTAssertEqual(allocations.withLock { $0 }, 1)
        XCTAssertEqual(wallet.onchainAddress, "bcrt1qreceive0")
        XCTAssertEqual(wallet.bip21, "bitcoin:bcrt1qreceive0?message=latest")
    }

    func testAWalletThatOwesAScanWaitsForItsAddressAndReplacesThePaidOne() async throws {
        try await expectReceiveWithoutAnAddress(OnchainWalletScanOwed(), .wait)
    }

    func testReceiveGoesOnWithoutAnAddressWhileTheWalletIsNotOpenOrItsReservationsCannotBeRead() async throws {
        try await expectReceiveWithoutAnAddress(OnchainWalletNotOpen(), .wait)
        try await expectReceiveWithoutAnAddress(OnchainReservedIndexesUnreadable(), .unreadable)
    }

    private func expectReceiveWithoutAnAddress(_ error: any Error & Sendable, _ missing: MissingReceiveAddress) async throws {
        snapshotAppDefaultsDomain()
        let isOwed = OSAllocatedUnfairLock(initialState: true)
        let reservations = try PrivatePaykitAddressReservationStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            operations: .init(
                next: { _, _ in
                    guard !isOwed.withLock({ $0 }) else { throw error }
                    return .init(address: "bcrt1qreceive0", index: 0, keychain: .receive)
                },
                resolve: { _, index in "bcrt1qreceive\(index)" },
                reveal: { _, _, _ in },
                isUsed: { _ in false }
            )
        )
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
        )
        // Gone, as after a switch of the type
        wallet.onchainAddress = ""
        wallet.bolt11 = ""
        wallet.bip21 = "bitcoin:bcrt1qearlier"
        wallet.nodeLifecycleState = .running

        let published = try await wallet.refreshReceiveRequest(forceRefreshBolt11: false, syncPublicPaykit: false)
        XCTAssertTrue(published)
        XCTAssertEqual(wallet.missingReceiveAddress, missing)
        XCTAssertEqual(wallet.onchainAddress, "")
        XCTAssertEqual(wallet.bip21, "", "a link without an address is none")
        XCTAssertNil(wallet.receiveInvoiceError)

        isOwed.withLock { $0 = false }
        try await wallet.refreshBip21(syncPublicPaykit: false)
        XCTAssertFalse(wallet.isWaitingForReceiveAddress)
        XCTAssertEqual(wallet.bip21, "bitcoin:bcrt1qreceive0")
    }

    /// A wallet whose receive screen told a payment, and the addresses it hands out.
    private struct ToldReceive {
        let memory = MemoryDefaults()
        let refusal = OSAllocatedUnfairLock<(any Error & Sendable)?>(initialState: nil)
        let handedOut = OSAllocatedUnfairLock(initialState: UInt32(0))

        /// As the screen does, a payment the wallet does not list.
        func tell(_ address: String) {
            XCTAssertEqual(OnchainShownAddresses(defaults: memory).tell(address: address, sats: 5, listed: []), 5)
        }

        /// A new start of the app: what was told comes from the disk.
        @MainActor
        func start(showing address: String) throws -> ReceiveWalletSpy {
            let (refusal, handedOut) = (refusal, handedOut)
            let reservations = try PrivatePaykitAddressReservationStore(
                defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
                operations: .init(
                    next: { _, _ in
                        if let error = refusal.withLock({ $0 }) {
                            throw error
                        }
                        let index = handedOut.withLock { count in
                            count += 1
                            return count
                        }
                        return .init(address: "bcrt1qreceive\(index)", index: index, keychain: .receive)
                    },
                    resolve: { _, index in "bcrt1qreceive\(index)" }, reveal: { _, _, _ in }, isUsed: { _ in false }
                )
            )
            let source = OnchainReadinessSource()
            let shown = OnchainShownAddresses(defaults: memory)
            source.requests.isTold = { shown.isTold($0) }
            let wallet = ReceiveWalletSpy(
                transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
                feeEstimatesManager: FeeEstimatesManager(), receiveAddressReservations: reservations, onchainReadiness: source
            )
            wallet.onchainAddress = address
            wallet.bolt11 = ""
            wallet.bip21 = "bitcoin:\(address)"
            return wallet
        }
    }

    func testAToldAddressIsReplacedOnceByOneThatWasNeverShown() async throws {
        snapshotAppDefaultsDomain()
        let receive = ToldReceive()
        let wallet = try receive.start(showing: "bcrt1qreceive0")
        try await wallet.refreshBip21(syncPublicPaykit: false)
        XCTAssertEqual(wallet.onchainAddress, "bcrt1qreceive0")

        // The open screen, then the next opening
        receive.tell("bcrt1qreceive0")
        await wallet.refreshReceiveRequest(ifPaid: ["bcrt1qreceive0"])
        XCTAssertEqual(wallet.bip21, "bitcoin:bcrt1qreceive1")
        try await wallet.refreshBip21(syncPublicPaykit: false)
        // The wallet's own event for the payment comes later
        await wallet.refreshReceiveRequest(ifPaid: ["bcrt1qreceive0"])
        XCTAssertEqual(wallet.onchainAddress, "bcrt1qreceive1")
        XCTAssertEqual(receive.handedOut.withLock { $0 }, 1)

        receive.tell("bcrt1qreceive1")
        let restarted = try receive.start(showing: "bcrt1qreceive1")
        try await restarted.refreshBip21(syncPublicPaykit: false)
        XCTAssertEqual(restarted.onchainAddress, "bcrt1qreceive2")
    }

    func testAToldAddressStaysWhileThereIsNoOther() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let receive = ToldReceive()
        receive.tell(address)
        for refusal: any Error & Sendable in [
            OnchainWalletScanOwed(), OnchainWalletNotOpen(), OnchainReservedIndexesUnreadable(), CocoaError(.fileWriteOutOfSpace),
        ] {
            receive.refusal.withLock { $0 = refusal }
            let wallet = try receive.start(showing: address)
            let published = try await wallet.refreshReceiveRequest(forceRefreshBolt11: false, syncPublicPaykit: false)
            XCTAssertTrue(published)
            XCTAssertEqual(wallet.onchainAddress, address)
            XCTAssertEqual(wallet.bip21, "bitcoin:\(address)")
            XCTAssertFalse(wallet.isWaitingForReceiveAddress)
            XCTAssertNil(wallet.receiveInvoiceError)
            XCTAssertTrue(wallet.isReceiveAddressTold, "An open screen asks again")
        }
        receive.refusal.withLock { $0 = nil }
        let wallet = try receive.start(showing: address)
        try await wallet.refreshBip21(syncPublicPaykit: false)
        XCTAssertEqual(wallet.onchainAddress, "bcrt1qreceive1")
        XCTAssertFalse(wallet.isReceiveAddressTold)
    }

    /// The wallet lists the payment later and finds its tags by the address. The row of the request has one address.
    func testAToldPaymentKeepsItsTags() async throws {
        snapshotAppDefaultsDomain()
        let receive = ToldReceive()
        receive.tell("told")
        func start() throws -> ReceiveWalletSpy {
            let wallet = try receive.start(showing: "told")
            wallet.offersLightningInvoice = true
            wallet.bolt11 = "old-invoice"
            wallet.invoiceHashes = ["old-invoice": "old", "new-invoice": "new"]
            wallet.storedTags = ["old": ["rent"]]
            return wallet
        }

        let open = try start()
        await open.refreshReceiveRequest(ifPaid: ["told"])
        XCTAssertEqual(open.persistedRows, ["told at told: rent", "new at bcrt1qreceive1: rent"])

        let opening = try start()
        _ = try await opening.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, resetTags: true)
        XCTAssertEqual(opening.persistedRows, ["told at told: rent", "new at bcrt1qreceive2: "])

        let draft = try start()
        _ = try await draft.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, draftTags: ["food"])
        XCTAssertEqual(draft.persistedRows, ["told at told: rent", "new at bcrt1qreceive3: food"])

        receive.refusal.withLock { $0 = OnchainWalletScanOwed() }
        let kept = try start()
        _ = try await kept.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, resetTags: true)
        XCTAssertEqual(kept.persistedRows, ["told at told: rent"], "A Lightning payment would take the row of its invoice")
        let keptDraft = try start()
        _ = try await keptDraft.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, draftTags: ["food"])
        XCTAssertEqual(keptDraft.persistedRows, ["new at told: food,rent"])
        for wallet in [open, opening, draft, kept, keptDraft] {
            XCTAssertEqual(wallet.metadataTagResetCount, 0)
        }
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
            wallet.beforeFirstTagLookup = { try? await wallet.refreshBip21(syncPublicPaykit: false) }
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(wallet.metadataPersistenceCount, 1)
        XCTAssertEqual(wallet.persistedTags, [["rent"]])
    }

    func testARefreshStartedWhileTheReplacementIsBuiltTakesTheReplacedAddressTags() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.storedTags = ["bcrt1qshown": ["rent"]]
            wallet.beforeFirstMetadataPersistence = { try? await wallet.refreshBip21(syncPublicPaykit: false) }
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(wallet.persistedTags, [["rent"]])
    }

    func testARefreshStartedWhileTheReplacementIsBuiltTakesTheReplacedInvoicesTags() async throws {
        let wallet = try await replacedReceiveRequest { wallet in
            wallet.bolt11 = "lnbcrt1shown"
            wallet.invoiceHashes = ["lnbcrt1shown": "hash-shown"]
            wallet.storedTags = ["hash-shown": ["food"]]
            wallet.beforeFirstMetadataPersistence = { try? await wallet.refreshBip21(syncPublicPaykit: false) }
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

        _ = try await wallet.refreshReceiveRequest(forceRefreshBolt11: false, syncPublicPaykit: false, resetTags: true)

        XCTAssertEqual(wallet.persistedTags, [[]])
    }

    /// A shown request for `bcrt1qshown`, replaced after a merge on the wallet's own store. The store and the wallet share
    /// the app's defaults, as in the app, so the store clears the cached request before the wallet hears of it.
    private func replacedReceiveRequest(_ setUp: (ReceiveWalletSpy) -> Void) async throws -> ReceiveWalletSpy {
        snapshotAppDefaultsDomain()
        // Reservations an earlier run left in the app's defaults would hold back the addresses these tests allocate.
        UserDefaults.standard.removeObject(forKey: "privatePaykitAddressReservations")
        let allocations = OSAllocatedUnfairLock(initialState: UInt32(0))
        let reservations = PrivatePaykitAddressReservationStore(
            defaults: .standard,
            operations: .init(
                next: { _, _ in
                    let index = allocations.withLock { count in
                        defer { count += 1 }
                        return count
                    }
                    return .init(address: "bcrt1qreceive\(index)", index: index, keychain: .receive)
                },
                resolve: { _, index in "bcrt1qreceive\(index)" },
                reveal: { _, _, _ in },
                isUsed: { _ in false }
            )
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
        let prefix = Env.network == .bitcoin ? "bc1q" : "bcrt1q"
        let allocations = OSAllocatedUnfairLock(initialState: UInt32(0))
        let lookup = ReceiveGate("Older eligibility lookup")
        let pauseFirstResolution = OSAllocatedUnfairLock(initialState: true)
        let reservations = try PrivatePaykitAddressReservationStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            operations: .init(
                next: { _, _ in
                    let index = allocations.withLock { count in
                        defer { count += 1 }
                        return count
                    }
                    return .init(address: "\(prefix)receive\(index)", index: index, keychain: .receive)
                },
                resolve: { _, index in
                    if pauseFirstResolution.withLock({ first in
                        defer { first = false }
                        return first
                    }) {
                        await lookup.wait()
                    }
                    return "\(prefix)receive\(index)"
                },
                reveal: { _, _, _ in },
                isUsed: { _ in false }
            )
        )
        let reserved = try await reservations.currentOrRotatedPublicAddress(for: "pubky" + String(repeating: "y", count: 52))
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
        )
        wallet.onchainAddress = reserved
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running

        let older = Task { try await wallet.refreshBip21(syncPublicPaykit: false) }
        defer {
            lookup.release()
            older.cancel()
        }
        await fulfillment(of: [lookup.started], timeout: 5)
        try await wallet.refreshBip21(syncPublicPaykit: false)
        XCTAssertEqual(wallet.onchainAddress, "\(prefix)receive1")

        lookup.release()
        try await older.value
        XCTAssertEqual(allocations.withLock { $0 }, 2, "One public reservation and one ordinary Receive allocation")
        XCTAssertEqual(wallet.onchainAddress, "\(prefix)receive1")
        XCTAssertNil(wallet.receiveInvoiceError)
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
        let older = Task { try await wallet.refreshBip21(syncPublicPaykit: false) }
        defer {
            hash.release()
            older.cancel()
        }

        await fulfillment(of: [hash.started], timeout: 5)
        wallet.setReceiveAddressTypeChanging(true)
        UserDefaults.standard.set("taproot", forKey: "selectedAddressType")
        try await wallet.refreshBip21(syncPublicPaykit: false)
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
        try await wallet.refreshBip21(syncPublicPaykit: false)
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
        try await wallet.refreshBip21(syncPublicPaykit: false)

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
        let older = Task { try await oldWallet.refreshBip21(syncPublicPaykit: false) }
        defer {
            metadataWrite.release()
            older.cancel()
        }

        await fulfillment(of: [metadataWrite.started], timeout: 5)
        session.bump()
        let newWallet = makeWallet()
        newWallet.invoiceNote = "new"
        try await newWallet.refreshBip21(syncPublicPaykit: false)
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
        let older = Task { try await wallet.refreshBip21(syncPublicPaykit: false) }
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
        let refresh = Task { try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, resetTags: true) }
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
        try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, resetTags: true)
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
            forceRefreshBolt11: true, syncPublicPaykit: false, resetTags: true, allowsLightning: false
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
        let opening = Task { try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, resetTags: true) }
        defer {
            reset.release()
            opening.cancel()
        }

        await fulfillment(of: [reset.started], timeout: 5)
        try await wallet.refreshBip21(syncPublicPaykit: false)
        reset.release()
        let supersededResult = try await opening.value
        XCTAssertFalse(supersededResult, "A QR task must retain its pending reset when a competing refresh publishes")
        XCTAssertEqual(wallet.metadataTagResetCount, 0)

        let currentResult = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, syncPublicPaykit: false, resetTags: true)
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
        let refresh = Task { try await wallet.refreshBip21(syncPublicPaykit: false) }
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
        let prefix = Env.network == .bitcoin ? "bc1q" : "bcrt1q"
        let allocations = OSAllocatedUnfairLock(initialState: UInt32(0))
        let sessionIsCurrent = OSAllocatedUnfairLock(initialState: true)
        let lookup = ReceiveGate("Reserved cache lookup")
        let store = PrivatePaykitAddressReservationStore(
            defaults: defaults,
            operations: .init(
                next: { _, _ in
                    allocations.withLock { count in
                        defer { count += 1 }
                        return .init(address: "\(prefix)receive\(count)", index: count, keychain: .receive)
                    }
                },
                resolve: { _, index in
                    await lookup.wait()
                    return "\(prefix)receive\(index)"
                },
                reveal: { _, _, _ in },
                isUsed: { _ in false }
            )
        )
        let reserved = try await store.currentOrRotatedPublicAddress(for: "pubky" + String(repeating: "y", count: 52))
        defaults.set(reserved, forKey: "onchainAddress")
        let older = Task {
            try await store.nextNonReservedReceiveAddress(
                addressType: .nativeSegwit, isCurrent: { sessionIsCurrent.withLock { $0 } }
            )
        }
        defer {
            lookup.release()
            older.cancel()
        }

        await fulfillment(of: [lookup.started], timeout: 5)
        sessionIsCurrent.withLock { $0 = false }
        defaults.set("\(prefix)replacement", forKey: "onchainAddress")
        lookup.release()
        do {
            _ = try await older.value
            XCTFail("Expected retirement to cancel the allocation")
        } catch is CancellationError {}

        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), "\(prefix)replacement")
        XCTAssertEqual(allocations.withLock { $0 }, 1)
    }

    func testRetiringReceiveWhileLdkDerivationIsQueuedPreventsAllocation() async throws {
        snapshotAppDefaultsDomain()
        let derivation = ReceiveGate("Derivation queued")
        let allocations = OSAllocatedUnfairLock(initialState: UInt32(0))
        let reservations = try PrivatePaykitAddressReservationStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            operations: .init(
                next: { _, isCurrent in
                    await derivation.wait()
                    guard isCurrent() else { throw CancellationError() }
                    return allocations.withLock { count in
                        defer { count += 1 }
                        return .init(address: "bcrt1qreceive\(count)", index: count, keychain: .receive)
                    }
                },
                resolve: { _, index in "bcrt1qreceive\(index)" },
                reveal: { _, _, _ in },
                isUsed: { _ in false }
            )
        )
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
        )
        wallet.onchainAddress = ""
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running
        let older = Task { try await wallet.refreshBip21(syncPublicPaykit: false) }
        defer {
            derivation.release()
            older.cancel()
        }

        await fulfillment(of: [derivation.started], timeout: 5)
        wallet.setReceiveAddressTypeChanging(true)
        derivation.release()
        try await older.value

        XCTAssertEqual(allocations.withLock { $0 }, 0)
        XCTAssertTrue(wallet.bip21.isEmpty)
        wallet.setReceiveAddressTypeChanging(false)
        try await wallet.refreshBip21(syncPublicPaykit: false)
        XCTAssertEqual(allocations.withLock { $0 }, 1)
        XCTAssertEqual(wallet.onchainAddress, "bcrt1qreceive0")
    }

    func testNoAddressIsRevealedOnceAWipeHasBegun() async throws {
        snapshotAppDefaultsDomain()
        let derivation = ReceiveGate("Derivation queued")
        let allowsWork = OpenFlag()
        let allocations = OSAllocatedUnfairLock(initialState: UInt32(0))
        let reservations = try PrivatePaykitAddressReservationStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            operations: .init(
                next: { _, isCurrent in
                    await derivation.wait()
                    guard isCurrent() else { throw CancellationError() }
                    return allocations.withLock { count in
                        defer { count += 1 }
                        return .init(address: "bcrt1qreceive\(count)", index: count, keychain: .receive)
                    }
                },
                resolve: { _, index in "bcrt1qreceive\(index)" },
                reveal: { _, _, _ in },
                isUsed: { _ in false }
            )
        )
        let wallet = ReceiveWalletSpy(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            receiveAddressReservations: reservations
        )
        wallet.allowsWalletWork = { allowsWork.value }
        wallet.onchainAddress = ""
        wallet.bolt11 = ""
        wallet.bip21 = ""
        wallet.nodeLifecycleState = .running
        let refresh = Task { try await wallet.refreshBip21(syncPublicPaykit: false) }
        defer {
            derivation.release()
            refresh.cancel()
        }

        await fulfillment(of: [derivation.started], timeout: 5)
        allowsWork.value = false
        derivation.release()
        _ = try? await refresh.value

        XCTAssertEqual(allocations.withLock { $0 }, 0)
        XCTAssertEqual(wallet.onchainAddress, "")
        XCTAssertEqual(wallet.bip21, "")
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
        var publicEndpointRefreshCount = 0
        var beforeFirstMetadataTagReset: (() async -> Void)?
        var beforeFirstMetadataPersistence: (() async -> Void)?
        var beforeFirstHashResolution: (() async -> Void)?
        var storedTags: [String: [String]] = [:]
        var invoiceHashes: [String: String] = [:]
        var failsTagSaves = false
        struct TagSaveFailed: Error {}
        var beforeFirstTagLookup: (() async -> Void)?
        var persistedTags: [[String]] = []
        var persistedRows: [String] = []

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
                persistedRows.append("\(paymentId) at \(address): \(tags.joined(separator: ","))")
            }
        }

        override func canCreateReceiveLightningInvoice(amountSats: UInt64?) -> Bool {
            offersLightningInvoice
        }

        override func createInvoice(amountSats: UInt64?, note: String, expirySecs: UInt32?, isPaykitEndpoint: Bool) async throws -> String {
            invoiceCreationCount += 1
            return "new-invoice"
        }

        override func refreshPublicPaykitEndpoints(
            forceRefreshBolt11: Bool,
            includeOnchain: Bool,
            includeLightning: Bool
        ) async throws -> PublicPaykitEndpoints {
            publicEndpointRefreshCount += 1
            throw PublicPaykitError.walletNotReady
        }
    }

    func testPublicEndpointUsesReservedAddressWithoutChangingOrdinaryReceive() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(true, forKey: PaykitFeatureFlags.uiEnabledKey)
        UserDefaults.standard.set(true, forKey: PublicPaykitService.publishingEnabledKey)
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky" + String(repeating: "y", count: 52)
        profile.authState = .authenticated
        let wallet = ReservedReceiveWallet(pubkyProfile: profile)
        wallet.onchainAddress = "ordinary-receive"
        let endpoints = try await wallet.refreshPublicPaykitEndpoints(includeLightning: false)
        XCTAssertEqual(endpoints.onchainAddress, "public-reservation")
        XCTAssertEqual(wallet.onchainAddress, "ordinary-receive")
        XCTAssertEqual(wallet.reservationOwner, profile.publicKey)
    }

    private final class ReservedReceiveWallet: WalletViewModel {
        var reservationOwner: String?
        override func publicPaykitOnchainAddressSnapshot(for publicKey: String) async throws -> PrivatePaykitAddressReservationStore
            .PublicAddressSnapshot
        {
            reservationOwner = publicKey
            let revision = UUID()
            return .init(
                address: "public-reservation", publicKey: publicKey,
                revision: revision, revisionState: OSAllocatedUnfairLock(initialState: revision)
            )
        }

        override func refreshReusableOnchainAddress() async throws -> String {
            XCTFail("Public endpoints must not prepare an ordinary Receive address")
            return "ordinary-receive"
        }
    }
}
