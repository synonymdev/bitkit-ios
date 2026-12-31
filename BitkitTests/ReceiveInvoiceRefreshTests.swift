@testable import Bitkit
import XCTest

@MainActor
final class ReceiveInvoiceRefreshTests: XCTestCase {
    private var stored: [(String, Any?)] = []

    override func setUp() {
        super.setUp()
        stored = ["bolt11", "bip21", "onchainAddress"].map { ($0, UserDefaults.standard.object(forKey: $0)) }
        for (key, _) in stored {
            UserDefaults.standard.removeObject(forKey: key)
        }
        restoreSharedCallbacks()
    }

    /// A wallet made here takes over the callbacks the app's own wallet set.
    private func restoreSharedCallbacks() {
        let (node, spark) = (LightningService.shared, SparkManager.shared)
        let (received, confirmed, activity) = (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored)
        let (started, urls, supported) = (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported)
        let (sparkAlone, stateChanged) = (node.sparkPaysWithoutNode, spark.onStateChanged)
        addTeardownBlock { @MainActor in
            (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored) = (received, confirmed, activity)
            (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported) = (started, urls, supported)
            (node.sparkPaysWithoutNode, spark.onStateChanged) = (sparkAlone, stateChanged)
            // As the app's wallet set it, which can't be read back.
            CoreService.shared.activity.setOnchainActivitiesSynced { await PaykitPublicEndpoints.shared.markStale() }
        }
    }

    override func tearDown() {
        for (key, value) in stored {
            UserDefaults.standard.set(value, forKey: key)
        }
        super.tearDown()
    }

    func testOlderRefreshCannotReplaceNewerInvoiceOrMixItsAmount() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 1000
        wallet.invoiceNote = "older"
        let older = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.olderStarted], timeout: 5)
        wallet.invoiceAmountSats = 2000
        wallet.invoiceNote = "newer"
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        wallet.releaseOlderInvoice()
        try await older.value
        XCTAssertEqual(wallet.bolt11, "ln-newer")
        XCTAssertTrue(wallet.bip21.contains("lightning=ln-newer"))
        XCTAssertTrue(wallet.bip21.contains("amount=0.00002"))
        XCTAssertTrue(wallet.bip21.contains("message=newer"))
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
    }

    func testRefreshUsesCapturedInputsAndPreservesEditsMadeWhileWaiting() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 1000
        wallet.invoiceNote = "older"
        let refresh = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.olderStarted], timeout: 5)
        XCTAssertTrue(wallet.isReceiveInvoiceUpdating)
        wallet.invoiceAmountSats = 2000
        wallet.invoiceNote = "newer"
        wallet.releaseOlderInvoice()
        try await refresh.value
        XCTAssertTrue(wallet.bip21.contains("amount=0.00001"))
        XCTAssertTrue(wallet.bip21.contains("message=older"))
        XCTAssertEqual(wallet.invoiceAmountSats, 2000)
        XCTAssertEqual(wallet.invoiceNote, "newer")
    }

    func testFailureEndsPendingAndRetryUsesCurrentEdits() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 2000
        wallet.failNextInvoice = true
        do {
            try await wallet.refreshBip21(forceRefreshBolt11: true)
            XCTFail("Expected invoice failure")
        } catch {}
        XCTAssertNotNil(wallet.receiveInvoiceError)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
        wallet.invoiceNote = "retry & note"
        try await wallet.refreshBip21()
        XCTAssertNil(wallet.receiveInvoiceError)
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
        XCTAssertEqual(URLComponents(string: wallet.bip21)?.queryItems?.first(where: { $0.name == "message" })?.value, "retry & note")
    }

    func testVisibleReceivePublishesSavingsWhenLightningInvoiceCreationFails() async throws {
        let wallet = GatedReceiveWallet()
        wallet.onchainAddress = "bcrt1qprevious"
        wallet.bip21 = "bitcoin:bcrt1qprevious?amount=0.00000123&lightning=ln-previous"
        wallet.bolt11 = "ln-previous"
        wallet.invoiceAmountSats = 2000
        wallet.invoiceNote = "current request"
        wallet.failNextInvoice = true

        let published = try await wallet.refreshReceiveRequest(
            forceRefreshBolt11: true, resetTags: true, allowsBitcoinFallback: true
        )

        XCTAssertTrue(published)
        XCTAssertEqual(wallet.onchainAddress, "bcrt1qreceive")
        let request = try XCTUnwrap(URLComponents(string: wallet.bip21))
        XCTAssertEqual(request.path, "bcrt1qreceive")
        XCTAssertEqual(request.queryItems?.first(where: { $0.name == "amount" })?.value, "0.00002")
        XCTAssertEqual(request.queryItems?.first(where: { $0.name == "message" })?.value, "current request")
        XCTAssertFalse(request.queryItems?.contains(where: { $0.name == "lightning" }) ?? false)
        XCTAssertTrue(wallet.bolt11.isEmpty)
        XCTAssertNotNil(wallet.receiveInvoiceError)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)

        let retried = try await wallet.refreshReceiveRequest(forceRefreshBolt11: false, allowsBitcoinFallback: true)
        XCTAssertTrue(retried)
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
        XCTAssertNil(wallet.receiveInvoiceError)
    }

    func testOpeningReceiveAllowsEditAfterAddressValidationWhileLightningIsPending() async throws {
        try await assertOpeningCanEditWhileLightningIsPending(resetTags: true)
    }

    func testReturningFromEditStillAllowsEditWithoutResettingTagsAgain() async throws {
        try await assertOpeningCanEditWhileLightningIsPending(resetTags: false)
    }

    func testOpeningRefreshCannotPublishAfterEditTakesOwnership() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 1000
        let opening = Task {
            try await wallet.refreshReceiveRequest(
                forceRefreshBolt11: true, preparesOpeningRequestForEdit: true
            )
        }
        defer { wallet.releaseOlderInvoice() }

        await fulfillment(of: [wallet.olderStarted], timeout: 5)
        XCTAssertTrue(wallet.cancelOpeningReceiveRefreshForEdit())
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
        wallet.releaseOlderInvoice()
        let published = try await opening.value
        XCTAssertFalse(published)
        XCTAssertTrue(wallet.bip21.isEmpty)

        wallet.invoiceAmountSats = 2000
        let replacement = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true)
        XCTAssertTrue(replacement)
        let request = try XCTUnwrap(URLComponents(string: wallet.bip21))
        XCTAssertEqual(request.queryItems?.first(where: { $0.name == "amount" })?.value, "0.00002")
    }

    func testOpeningRequestCanPublishDraftTagsWithoutExistingMetadata() async throws {
        let wallet = TaggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.metadata.removeAll()
        wallet.metadataAddresses.removeAll()
        wallet.invoiceAmountSats = 2000

        let published = try await wallet.refreshReceiveRequest(
            forceRefreshBolt11: true, preparesOpeningRequestForEdit: true, draftTags: ["Dinner"]
        )

        XCTAssertTrue(published)
        XCTAssertEqual(wallet.metadata["ln-first"], ["Dinner"])
        XCTAssertEqual(wallet.metadataAddresses["ln-first"], "bcrt1qreceive")
    }

    func testOpeningRequestCanRetryAfterDraftTagsFailToPersist() async throws {
        try await assertOpeningRequestRetriesDraftMetadataWrite(draftTags: ["Dinner"])
    }

    func testOpeningRequestDoesNotRestoreRemovedTagsAfterDraftWriteFails() async throws {
        try await assertOpeningRequestRetriesDraftMetadataWrite(draftTags: [])
    }

    private func assertOpeningRequestRetriesDraftMetadataWrite(draftTags: [String]) async throws {
        let wallet = TaggedReceiveWallet()
        wallet.gateFirstHash = false
        let previousMetadata = wallet.metadata
        wallet.failNextMetadataWrite = true
        wallet.invoiceAmountSats = 2000

        do {
            _ = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, draftTags: draftTags)
            XCTFail("Expected draft tag persistence to fail")
        } catch {
            XCTAssertTrue(wallet.bip21.isEmpty)
            XCTAssertEqual(wallet.metadata, previousMetadata)
        }

        let retried = try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, draftTags: draftTags)
        XCTAssertTrue(retried)
        XCTAssertEqual(wallet.metadata, ["ln-second": draftTags])
        XCTAssertEqual(wallet.metadataAddresses, ["ln-second": "bcrt1qreceive"])
    }

    private func assertOpeningCanEditWhileLightningIsPending(resetTags: Bool) async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 1000
        let opening = Task {
            try await wallet.refreshReceiveRequest(
                forceRefreshBolt11: true,
                resetTags: resetTags,
                allowsBitcoinFallback: true,
                preparesOpeningRequestForEdit: true
            )
        }
        defer { wallet.releaseOlderInvoice() }

        await fulfillment(of: [wallet.olderStarted], timeout: 5)
        XCTAssertTrue(wallet.isOpeningReceiveReadyForEdit)
        XCTAssertTrue(wallet.bip21.isEmpty)
        wallet.releaseOlderInvoice()
        let published = try await opening.value
        XCTAssertTrue(published)
        XCTAssertFalse(wallet.isOpeningReceiveReadyForEdit)
    }

    func testVisibleReceiveDoesNotPublishFallbackOnLightningCancellation() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 2000
        wallet.invoiceCreation = { throw CancellationError() }

        do {
            try await wallet.refreshReceiveRequest(forceRefreshBolt11: true, allowsBitcoinFallback: true)
            XCTFail("Expected cancellation")
        } catch is CancellationError {}

        XCTAssertTrue(wallet.bip21.isEmpty)
        XCTAssertTrue(wallet.onchainAddress.isEmpty)
    }

    func testCancelledNewestRequestDoesNotStrandPendingOrRepublishStaleInvoice() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 1000
        let refresh = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.olderStarted], timeout: 5)
        refresh.cancel()
        wallet.releaseOlderInvoice()
        do { try await refresh.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
        XCTAssertTrue(wallet.bolt11.isEmpty)
        XCTAssertNotNil(wallet.receiveInvoiceError)
        wallet.invoiceAmountSats = 2000
        try await wallet.refreshBip21()
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
    }

    func testCancelledOlderRequestDoesNotClearNewerResult() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 1000
        let older = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.olderStarted], timeout: 5)
        wallet.invoiceAmountSats = 2000
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        older.cancel()
        wallet.releaseOlderInvoice()
        do { try await older.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(wallet.bolt11, "ln-newer")
        XCTAssertNil(wallet.receiveInvoiceError)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
    }

    func testOlderAddressRefreshCannotOverwriteNewerAddressOrInvoice() async throws {
        let wallet = GatedReceiveWallet()
        wallet.gateFirstAddress = true
        wallet.invoiceAmountSats = 2000
        let older = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.olderAddressStarted], timeout: 5)
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        wallet.releaseOlderAddress()
        try await older.value
        XCTAssertEqual(wallet.onchainAddress, "bcrt1qreceive")
        XCTAssertTrue(wallet.bip21.hasPrefix("bitcoin:bcrt1qreceive"))
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
    }

    func testNewerRefreshPreservesTagsWhileOlderInvoiceHashIsResolving() async throws {
        let wallet = taggedReceiveWallet()
        let older = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.firstHashStarted], timeout: 5)
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        wallet.releaseFirstHash()
        try await older.value
        XCTAssertEqual(wallet.bolt11, "ln-second")
        XCTAssertEqual(wallet.metadata["ln-second"], ["Lunch"])
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
    }

    func testNewerRefreshPreservesTagsWhileOlderMetadataSaveIsPending() async throws {
        let wallet = taggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.gateFirstWrite = true
        let older = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.firstWriteStarted], timeout: 5)
        XCTAssertEqual(wallet.bolt11, "ln-initial")
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        wallet.releaseFirstWrite()
        try await older.value
        XCTAssertEqual(wallet.bolt11, "ln-second")
        XCTAssertEqual(wallet.metadata["ln-second"], ["Lunch"])
    }

    func testCancellationDuringMetadataSaveDoesNotPublishInvoiceAndRetryKeepsTags() async throws {
        let wallet = taggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.gateFirstWrite = true
        let refresh = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.firstWriteStarted], timeout: 5)
        refresh.cancel()
        wallet.releaseFirstWrite()
        do {
            try await refresh.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {} catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(wallet.bolt11, "ln-initial")
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        XCTAssertEqual(wallet.metadata["ln-second"], ["Lunch"])
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
    }

    func testDeletedTagAfterCancelledReplacementDoesNotReturnOnRetry() async throws {
        let wallet = taggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.gateFirstWrite = true
        let refresh = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.firstWriteStarted], timeout: 5)
        refresh.cancel()
        wallet.releaseFirstWrite()
        do { try await refresh.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        try await wallet.mutateReceiveTags(.remove(["Lunch"]))
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        XCTAssertEqual(wallet.metadata["ln-second"], [])
    }

    func testTagAdditionAfterCancelledReplacementSurvivesRetry() async throws {
        try await assertTagMutationAfterCancelledReplacement(.add(["Dinner"]), expected: ["Dinner", "Lunch"])
    }

    func testTagResetAfterCancelledReplacementSurvivesRetry() async throws {
        try await assertTagMutationAfterCancelledReplacement(.reset, expected: [])
    }

    private func assertTagMutationAfterCancelledReplacement(_ mutation: Bitkit.ReceiveTagMutation, expected: [String]) async throws {
        let wallet = taggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.gateFirstWrite = true
        let refresh = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.firstWriteStarted], timeout: 5)
        refresh.cancel()
        wallet.releaseFirstWrite()
        do { try await refresh.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        try await wallet.mutateReceiveTags(mutation)
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        XCTAssertEqual(wallet.metadata["ln-second"], expected)
    }

    func testExistingEmptyTagsDoNotUseAddressFallback() async throws {
        let wallet = taggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.metadata["ln-initial"] = []
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        XCTAssertEqual(wallet.metadata["ln-first"], [])
        XCTAssertEqual(wallet.addressReads, 0)
    }

    func testMissingInvoiceTagsUseCommittedInvoiceAddressNotProvisionalAddress() async throws {
        let wallet = taggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.metadata = ["replacement": ["Lunch"], "unrelated": ["Wrong"]]
        wallet.metadataAddresses = ["replacement": "bcrt1qreceive", "unrelated": "bcrt1qprovisional"]
        wallet.onchainAddress = "bcrt1qprovisional"
        try await wallet.refreshBip21(forceRefreshBolt11: true)
        XCTAssertEqual(wallet.metadata["ln-first"], ["Lunch"])
        XCTAssertEqual(wallet.addressReads, 1)
    }

    private func taggedReceiveWallet() -> TaggedReceiveWallet {
        let wallet = TaggedReceiveWallet()
        wallet.onchainAddress = "bcrt1qreceive"
        wallet.bolt11 = "ln-initial"
        wallet.bip21 = "bitcoin:bcrt1qreceive?lightning=ln-initial"
        return wallet
    }

    func testPaymentReceivedDuringRevalidationDoesNotRecommitPaidInvoice() async throws {
        let wallet = GatedReceiveWallet()
        seedReusableInvoice(wallet)
        wallet.reusableInvoice = true
        wallet.gateFirstAddress = true
        let refresh = Task { try await wallet.refreshBip21() }
        await fulfillment(of: [wallet.olderAddressStarted], timeout: 5)
        wallet.invalidateReceiveInvoice()
        wallet.releaseOlderAddress()
        try await refresh.value
        XCTAssertNotEqual(wallet.bolt11, "ln-paid")
        try await wallet.refreshBip21()
        XCTAssertNotEqual(wallet.bolt11, "ln-paid")
    }

    func testAReceivedPaymentHasThePaykitFeedReadAtOnce() async {
        let wallet = GatedReceiveWallet()
        var feedReads = 0
        wallet.readPaykitFeed = { feedReads += 1 }

        await wallet.refreshAfterPaymentReceived(paymentHash: "paid")

        XCTAssertEqual(feedReads, 1)
    }

    func testOnlyAConfirmedTransactionHasThePaykitFeedReadAtOnce() async {
        let wallet = GatedReceiveWallet()
        var feedReads = 0
        wallet.readPaykitFeed = { feedReads += 1 }

        await wallet.refreshAfterOnchainTransaction(isConfirmed: false)

        XCTAssertEqual(feedReads, 0)
        XCTAssertEqual(wallet.stateRefreshCount, 1)

        await wallet.refreshAfterOnchainTransaction(isConfirmed: true)

        XCTAssertEqual(feedReads, 1)
        XCTAssertEqual(wallet.stateRefreshCount, 2)
    }

    func testThePublicInvoiceIsPublishedOnlyOnceTheNextQrShows() async throws {
        let defaults = try makeIsolatedDefaults()
        let paid = PaykitPublicEndpoints.StoredInvoice(bolt11: "ln-public", paymentHash: "paid", expiresAt: UInt64.max)
        try defaults.set(JSONEncoder().encode(paid), forKey: PaykitPublicEndpoints.invoiceKey)
        let wallet = GatedReceiveWallet()
        wallet.publicEndpoints = PaykitPublicEndpoints(defaults: defaults)
        var showsQrAtPublication: [Bool] = []
        wallet.publishPublicEndpoints = { [unowned wallet] in
            showsQrAtPublication.append(wallet.hasCoherentReceiveInvoice && !wallet.isReceiveInvoiceUpdating)
        }

        await wallet.refreshAfterPaymentReceived(paymentHash: "paid")

        XCTAssertEqual(showsQrAtPublication, [true], "Publishing can take long, and Receive doesn't wait for it")
    }

    func testFailedBackgroundForcedRefreshKeepsValidQr() async {
        let wallet = GatedReceiveWallet()
        seedReusableInvoice(wallet)
        wallet.reusableInvoice = true
        wallet.failNextInvoice = true
        try? await wallet.refreshBip21(forceRefreshBolt11: true, reportsError: false)
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
        XCTAssertNil(wallet.receiveInvoiceError)
    }

    func testInvalidationDuringNewInvoiceCreationStopsPublication() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 1000
        let refresh = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.olderStarted], timeout: 5)
        wallet.invalidateReceiveInvoice()
        wallet.releaseOlderInvoice()
        try await refresh.value
        XCTAssertTrue(wallet.bolt11.isEmpty)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
        XCTAssertNil(wallet.receiveInvoiceError)
    }

    func testInvalidationDuringMetadataSaveStopsPublication() async throws {
        let wallet = taggedReceiveWallet()
        wallet.gateFirstHash = false
        wallet.gateFirstWrite = true
        let refresh = Task { try await wallet.refreshBip21(forceRefreshBolt11: true) }
        await fulfillment(of: [wallet.firstWriteStarted], timeout: 5)
        wallet.invalidateReceiveInvoice()
        wallet.releaseFirstWrite()
        try await refresh.value
        XCTAssertTrue(wallet.bolt11.isEmpty)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
    }

    func testDirectInvoiceClearDuringCachedRevalidationDoesNotRepublishIt() async throws {
        let wallet = GatedReceiveWallet()
        seedReusableInvoice(wallet)
        wallet.reusableInvoice = true
        wallet.gateFirstAddress = true
        let refresh = Task { try await wallet.refreshBip21() }
        await fulfillment(of: [wallet.olderAddressStarted], timeout: 5)
        wallet.bolt11 = ""
        wallet.releaseOlderAddress()
        try await refresh.value
        XCTAssertTrue(wallet.bolt11.isEmpty)
    }

    func testFailedBackgroundRefreshWithoutCachedInvoiceReportsError() async {
        let wallet = GatedReceiveWallet()
        wallet.failNextInvoice = true
        try? await wallet.refreshBip21(forceRefreshBolt11: true, reportsError: false)
        XCTAssertNotNil(wallet.receiveInvoiceError)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
    }

    func testFailedBackgroundRefreshWithExpiredCachedInvoiceReportsError() async {
        let wallet = GatedReceiveWallet()
        seedReusableInvoice(wallet)
        wallet.reusableInvoice = false
        wallet.failNextInvoice = true
        try? await wallet.refreshBip21(forceRefreshBolt11: true, reportsError: false)
        XCTAssertNotNil(wallet.receiveInvoiceError)
    }

    func testFailedBackgroundRefreshWithChangedInputsReportsError() async {
        let wallet = GatedReceiveWallet()
        seedReusableInvoice(wallet)
        wallet.reusableInvoice = true
        wallet.invoiceNote = "new request"
        wallet.failNextInvoice = true
        try? await wallet.refreshBip21(forceRefreshBolt11: true, reportsError: false)
        XCTAssertNotNil(wallet.receiveInvoiceError)
    }

    private func seedReusableInvoice(_ wallet: GatedReceiveWallet) {
        wallet.invoiceAmountSats = 0
        wallet.invoiceNote = ""
        wallet.onchainAddress = "bcrt1qreceive"
        wallet.bolt11 = "ln-paid"
        wallet.bip21 = "bitcoin:bcrt1qreceive?lightning=ln-paid"
    }

    func testAutoRejectsOnchainOnlyAndMismatchedCachedInvoices() {
        let wallet = GatedReceiveWallet()
        wallet.bolt11 = "ln-newer"
        wallet.bip21 = "bitcoin:bcrt1qreceive"
        XCTAssertFalse(wallet.hasCoherentReceiveInvoice)
        wallet.bip21 = "bitcoin:bcrt1qreceive?lightning=ln-older"
        XCTAssertFalse(wallet.hasCoherentReceiveInvoice)
        wallet.bip21 = "bitcoin:bcrt1qreceive?lightning=ln-newer"
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
    }

    func testAddressFailureCanBeRetried() async throws {
        let wallet = GatedReceiveWallet()
        wallet.invoiceAmountSats = 2000
        wallet.failNextAddress = true
        do { try await wallet.refreshBip21(); XCTFail("Expected address failure") } catch {}
        XCTAssertNotNil(wallet.receiveInvoiceError)
        XCTAssertFalse(wallet.isReceiveInvoiceUpdating)
        try await wallet.refreshBip21()
        XCTAssertTrue(wallet.hasCoherentReceiveInvoice)
        XCTAssertNil(wallet.receiveInvoiceError)
    }
}

@MainActor
private final class GatedReceiveWallet: WalletViewModel {
    let olderStarted = XCTestExpectation(description: "Older invoice suspended")
    private var olderInvoice: CheckedContinuation<String, Never>?
    var failNextInvoice = false
    var failNextAddress = false
    var gateFirstAddress = false
    var addressCallCount = 0
    let olderAddressStarted = XCTestExpectation(description: "Older address suspended")
    private var olderAddress: CheckedContinuation<String, Never>?

    var reusableInvoice: Bool?
    var invoiceCreation: (() async throws -> String)?

    private(set) var stateRefreshCount = 0
    override func refreshAndSyncState() async {
        stateRefreshCount += 1
    }

    override func waitForNodeToRun(timeoutSeconds: Double = 10.0) async -> Bool {
        true
    }

    override func waitForNodeOrSpark(timeoutSeconds: Double = 10.0) async -> Bool {
        true
    }

    override func isReceiveInvoiceReusable(_ invoice: String) async throws -> Bool {
        if let reusableInvoice {
            return reusableInvoice
        }
        return try await super.isReceiveInvoiceReusable(invoice)
    }

    override func paymentId() async -> String? {
        nil
    }

    override func persistPreActivityMetadata(tags: [String] = []) async {}
    override func persistPreActivityMetadata(
        paymentId: String, paymentHash: String?, address: String, tags: [String], isCurrent: @escaping @Sendable () -> Bool
    ) async {}
    override func canCreateReceiveLightningInvoice(amountSats: UInt64?) -> Bool {
        true
    }

    override func refreshReusableOnchainAddress() async throws -> String {
        if failNextAddress {
            failNextAddress = false; throw TestError.failed
        }
        addressCallCount += 1
        if gateFirstAddress, addressCallCount == 1 {
            return await withCheckedContinuation {
                olderAddress = $0
                olderAddressStarted.fulfill()
            }
        }
        return "bcrt1qreceive"
    }

    override func createInvoice(
        amountSats: UInt64? = nil,
        note: String,
        expirySecs: UInt32? = nil
    ) async throws -> String {
        if let invoiceCreation {
            return try await invoiceCreation()
        }
        if failNextInvoice {
            failNextInvoice = false; throw TestError.failed
        }
        if amountSats == 1000 {
            return await withCheckedContinuation { continuation in
                olderInvoice = continuation
                olderStarted.fulfill()
            }
        }
        return "ln-newer"
    }

    func releaseOlderInvoice() {
        olderInvoice?.resume(returning: "ln-older")
        olderInvoice = nil
    }

    func releaseOlderAddress() {
        olderAddress?.resume(returning: "bcrt1qolder")
        olderAddress = nil
    }

    private enum TestError: Error { case failed }
}

@MainActor
private final class TaggedReceiveWallet: WalletViewModel {
    let firstHashStarted = XCTestExpectation(description: "Older invoice hash suspended")
    var metadata: [String: [String]] = ["ln-initial": ["Lunch"]]
    var metadataAddresses = ["ln-initial": "bcrt1qreceive"]
    private var firstHash: CheckedContinuation<String?, Never>?
    let firstWriteStarted = XCTestExpectation(description: "Older metadata save suspended")
    var gateFirstHash = true
    var gateFirstWrite = false
    private var firstWrite: CheckedContinuation<Void, Never>?
    private var invoiceCount = 0

    override func paymentId() async -> String? {
        bolt11.isEmpty ? "initial" : bolt11
    }

    var addressReads = 0
    var failNextMetadataWrite = false

    override func receiveInvoiceTags(paymentId: String, searchByAddress: Bool = false) async -> [String]? {
        if searchByAddress {
            addressReads += 1
            guard let key = metadataAddresses.first(where: { $0.value == paymentId })?.key else { return nil }
            return metadata[key]
        }
        return metadata[paymentId]
    }

    override func refreshReusableOnchainAddress() async throws -> String {
        "bcrt1qreceive"
    }

    override func canCreateReceiveLightningInvoice(amountSats: UInt64?) -> Bool {
        true
    }

    override func createInvoice(
        amountSats: UInt64? = nil,
        note: String,
        expirySecs: UInt32? = nil
    ) async throws -> String {
        invoiceCount += 1
        return invoiceCount == 1 ? "ln-first" : "ln-second"
    }

    override func receiveInvoicePaymentHash(invoice: String) async -> String? {
        if invoice == "ln-first", gateFirstHash {
            return await withCheckedContinuation {
                firstHash = $0
                firstHashStarted.fulfill()
            }
        }
        return invoice
    }

    override func persistPreActivityMetadata(
        paymentId: String, paymentHash: String?, address: String, tags: [String], isCurrent: @escaping @Sendable () -> Bool
    ) async throws {
        if failNextMetadataWrite {
            failNextMetadataWrite = false
            throw TestError.metadataWriteFailed
        }
        for key in metadataAddresses.filter({ $0.value == address }).map(\.key) {
            metadata.removeValue(forKey: key)
            metadataAddresses.removeValue(forKey: key)
        }
        metadata[paymentId] = tags
        metadataAddresses[paymentId] = address
        if paymentId == "ln-first", gateFirstWrite {
            await withCheckedContinuation {
                firstWrite = $0
                firstWriteStarted.fulfill()
            }
        }
    }

    override func mutateReceiveMetadataTags(paymentId: String?, address: String, mutation: Bitkit.ReceiveTagMutation) async throws {
        let exactKey = paymentId.flatMap { metadata[$0] == nil ? nil : $0 }
        guard let key = exactKey ?? metadataAddresses.first(where: { $0.value == address })?.key else { throw TestError.missingMetadata }
        switch mutation {
        case let .add(tags): metadata[key] = Array(Set((metadata[key] ?? []) + tags)).sorted()
        case let .remove(tags): metadata[key] = metadata[key]?.filter { !tags.contains($0) }
        case .reset: metadata[key] = []
        }
    }

    private enum TestError: Error { case missingMetadata, metadataWriteFailed }

    func releaseFirstWrite() {
        firstWrite?.resume()
        firstWrite = nil
    }

    func releaseFirstHash() {
        firstHash?.resume(returning: "ln-first")
        firstHash = nil
    }
}
