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
                next: { _ in
                    let index = allocations.withLock { count in
                        defer { count += 1 }
                        return count
                    }
                    return .init(address: "bcrt1qreceive\(index)", index: index)
                },
                resolve: { _, index in "bcrt1qreceive\(index)" },
                reveal: { _, _ in },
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

    private final class ReceiveWalletSpy: WalletViewModel {
        var metadataPersistenceCount = 0
        var publicEndpointRefreshCount = 0
        var beforeFirstMetadataPersistence: (() async -> Void)?

        override func persistPreActivityMetadata(paymentId: String, paymentHash: String?, address: String, tags: [String]) async {
            metadataPersistenceCount += 1
            if metadataPersistenceCount == 1 {
                await beforeFirstMetadataPersistence?()
            }
        }

        override func canCreateReceiveLightningInvoice(amountSats: UInt64?) -> Bool {
            false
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
