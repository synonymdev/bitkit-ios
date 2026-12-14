@testable import Bitkit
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

        override func receiveInvoicePaymentHash(invoice: String) async -> String? {
            let beforeHash = beforeFirstHashResolution
            beforeFirstHashResolution = nil
            await beforeHash?()
            return nil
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
        ) async {
            let beforePersist = beforeFirstMetadataPersistence
            beforeFirstMetadataPersistence = nil
            await beforePersist?()
            if isCurrent() {
                metadataPersistenceCount += 1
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
