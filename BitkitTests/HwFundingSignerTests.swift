@testable import Bitkit
import BitkitCore
import XCTest

/// Device-signing orchestration coverage for `HwFundingSigner`, exercised in isolation from
/// `TransferViewModel` via the `HwTransferFunding` / `HwTransferConnecting` mocks.
@MainActor
final class HwFundingSignerTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try Keychain.deleteAllRetainedHwSends()
    }

    private func makeSigner(
        funding: MockHwFunding,
        connecting: MockHwConnecting,
        feeRate: UInt64? = 2,
        address: String? = "bc1qtest",
        timeouts: (compose: Double, sign: Double, broadcast: Double) = (compose: 5, sign: 5, broadcast: 5)
    ) -> HwFundingSigner {
        HwFundingSigner(
            funding: funding,
            connecting: connecting,
            feeRateProvider: { feeRate },
            addressProvider: {
                if let address {
                    return address
                } else {
                    throw MockHwFunding.TestError()
                }
            },
            timeouts: timeouts
        )
    }

    // MARK: - Fee reserve (fallback math)

    func testFeeReserveUsesRateWhenAvailable() {
        XCTAssertEqual(HwFundingSigner.feeReserve(balanceSats: 1_000_000, satsPerVByte: 5), 5 * 1200)
    }

    func testFeeReserveFallbackUsesPercentWhenLarger() {
        // 10% of 1,000,000 = 100,000 dominates the 1,200 sat floor.
        XCTAssertEqual(HwFundingSigner.feeReserve(balanceSats: 1_000_000, satsPerVByte: nil), 100_000)
    }

    func testFeeReserveFallbackUsesFloorWhenPercentSmaller() {
        // 10% of 5,000 = 500, below the 3 * 1200 floor.
        XCTAssertEqual(HwFundingSigner.feeReserve(balanceSats: 5000, satsPerVByte: nil), 3600)
    }

    func testCoordinatorChangesFundingWalletAndClearsDevicePrompt() {
        let coordinator = HwSendCoordinator()
        coordinator.requestPassphrase()

        coordinator.selectWallet("trezor:wallet", initialAvailableSats: 42000)

        XCTAssertEqual(coordinator.walletId, "trezor:wallet")
        XCTAssertEqual(coordinator.availableSats, 42000)
        XCTAssertTrue(coordinator.isActive)
        XCTAssertFalse(coordinator.isPassphraseRequired)

        coordinator.selectWallet(nil)

        XCTAssertFalse(coordinator.isActive)
    }

    func testCoordinatorSeedsAvailableForSelectedWalletOnly() {
        let coordinator = HwSendCoordinator(walletId: "trezor:selected")

        coordinator.seedAvailable(walletId: "trezor:other", availableSats: 10000)
        XCTAssertEqual(coordinator.availableSats, 0)

        coordinator.seedAvailable(walletId: "trezor:selected", availableSats: 42000)
        XCTAssertEqual(coordinator.availableSats, 42000)
    }

    func testCoordinatorTracksFundingSourceRefresh() async {
        let funding = MockHwFunding()
        funding.maxSpendable = 42000
        let manager = HwWalletManager()
        let coordinator = HwSendCoordinator(
            signerFactory: { [self] _, address, satsPerVByte in
                makeSigner(
                    funding: funding,
                    connecting: MockHwConnecting(),
                    feeRate: satsPerVByte,
                    address: address
                )
            }
        )
        coordinator.selectWallet("trezor:wallet", showsLoading: true)

        XCTAssertTrue(coordinator.isFundingSourceLoading)
        await coordinator.refreshAvailable(
            manager: manager,
            destinationAddress: "bc1qtest",
            satsPerVByte: 2
        )
        XCTAssertFalse(coordinator.isFundingSourceLoading)
        XCTAssertEqual(coordinator.availableSats, 42000)
    }

    func testCoordinatorSettlesFundingSourceLoadingWithoutFeeRate() async {
        let manager = HwWalletManager()
        let coordinator = HwSendCoordinator()
        coordinator.selectWallet(
            "trezor:wallet",
            initialAvailableSats: 42000,
            showsLoading: true
        )

        await coordinator.refreshAvailable(
            manager: manager,
            destinationAddress: "bc1qtest",
            satsPerVByte: nil
        )

        XCTAssertFalse(coordinator.isFundingSourceLoading)
        XCTAssertEqual(coordinator.availableSats, 42000)
    }

    func testCoordinatorTracksPreviewPreparation() async throws {
        let funding = MockHwFunding()
        funding.estimateDelay = 0.05
        let manager = HwWalletManager()
        let coordinator = HwSendCoordinator(
            signerFactory: { [self] _, address, satsPerVByte in
                makeSigner(
                    funding: funding,
                    connecting: MockHwConnecting(),
                    feeRate: satsPerVByte,
                    address: address
                )
            }
        )
        coordinator.selectWallet("trezor:wallet", showsLoading: true)

        let preview = Task {
            try await coordinator.preparePreview(
                manager: manager,
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2
            )
        }
        await Task.yield()

        XCTAssertTrue(coordinator.isFundingSourceLoading)
        XCTAssertTrue(coordinator.isPreviewLoading)
        XCTAssertEqual(coordinator.previewFeeSats, 0)
        _ = try await preview.value
        XCTAssertFalse(coordinator.isFundingSourceLoading)
        XCTAssertFalse(coordinator.isPreviewLoading)
        XCTAssertEqual(coordinator.previewFeeSats, funding.funding.miningFeeSats)
    }

    func testCoordinatorSettlesLoadingWhenPreviewFails() async {
        let funding = MockHwFunding()
        funding.composeError = MockHwFunding.TestError()
        let manager = HwWalletManager()
        let coordinator = HwSendCoordinator(
            signerFactory: { [self] _, address, satsPerVByte in
                makeSigner(
                    funding: funding,
                    connecting: MockHwConnecting(),
                    feeRate: satsPerVByte,
                    address: address
                )
            }
        )
        coordinator.selectWallet("trezor:wallet", showsLoading: true)

        do {
            _ = try await coordinator.preparePreview(
                manager: manager,
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2
            )
            XCTFail("Expected preview preparation to fail")
        } catch {
            XCTAssertTrue(error is MockHwFunding.TestError)
        }

        XCTAssertFalse(coordinator.isFundingSourceLoading)
        XCTAssertFalse(coordinator.isPreviewLoading)
        XCTAssertEqual(coordinator.previewFeeSats, 0)
    }

    private func makePreviewCoordinator(funding: MockHwFunding) -> HwSendCoordinator {
        HwSendCoordinator(
            signerFactory: { [self] _, address, satsPerVByte in
                makeSigner(
                    funding: funding,
                    connecting: MockHwConnecting(),
                    feeRate: satsPerVByte,
                    address: address
                )
            }
        )
    }

    func testCoordinatorPreviewReusesSeededComposeForSamePayment() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makePreviewCoordinator(funding: funding)
        coordinator.selectWallet("trezor:wallet")
        coordinator.seedPreview(
            walletId: "trezor:wallet",
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            fundingState: manager.fundingStateFingerprint(walletId: "trezor:wallet"),
            feeSats: 321
        )

        let fee = try await coordinator.preparePreview(manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2)

        XCTAssertEqual(fee, 321)
        XCTAssertEqual(coordinator.previewFeeSats, 321)
        XCTAssertFalse(coordinator.isPreviewLoading)
        XCTAssertTrue(funding.estimateCalls.isEmpty)
    }

    func testCoordinatorPreviewComposesAgainWhenPaymentChanges() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makePreviewCoordinator(funding: funding)
        coordinator.selectWallet("trezor:wallet")
        coordinator.seedPreview(
            walletId: "trezor:wallet",
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            fundingState: manager.fundingStateFingerprint(walletId: "trezor:wallet"),
            feeSats: 321
        )

        let fee = try await coordinator.preparePreview(manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 5)

        XCTAssertEqual(fee, funding.funding.miningFeeSats)
        XCTAssertEqual(funding.estimateCalls.count, 1)
        XCTAssertEqual(funding.estimateCalls.first?.satsPerVByte, 5)
    }

    func testCoordinatorPreviewComposesOncePerPayment() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makePreviewCoordinator(funding: funding)
        coordinator.selectWallet("trezor:wallet")

        _ = try await coordinator.preparePreview(manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2)
        let fee = try await coordinator.preparePreview(manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2)

        XCTAssertEqual(fee, funding.funding.miningFeeSats)
        XCTAssertEqual(funding.estimateCalls.count, 1)
    }

    func testCoordinatorPreviewComposesAgainWhenFundingStateChanges() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makePreviewCoordinator(funding: funding)
        coordinator.selectWallet("trezor:wallet")
        coordinator.seedPreview(
            walletId: "trezor:wallet",
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            fundingState: manager.fundingStateFingerprint(walletId: "trezor:wallet") &+ 1,
            feeSats: 321
        )

        let fee = try await coordinator.preparePreview(manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2)

        XCTAssertEqual(fee, funding.funding.miningFeeSats)
        XCTAssertEqual(funding.estimateCalls.count, 1)
    }

    func testCoordinatorDropsSeededPreviewWhenWalletChanges() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makePreviewCoordinator(funding: funding)
        coordinator.selectWallet("trezor:wallet")
        coordinator.seedPreview(
            walletId: "trezor:wallet",
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            fundingState: manager.fundingStateFingerprint(walletId: "trezor:wallet"),
            feeSats: 321
        )
        coordinator.selectWallet("trezor:other")
        coordinator.selectWallet("trezor:wallet")

        _ = try await coordinator.preparePreview(manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2)

        XCTAssertEqual(funding.estimateCalls.count, 1)
    }

    func testCoordinatorRetryReusesSignedPaymentAfterUncertainBroadcast() async throws {
        try await assertCoordinatorRetryReusesSignedPayment(error: HwTransferError.broadcastUncertain)
    }

    func testCoordinatorRetryReusesSignedPaymentAfterConnectivityFailure() async throws {
        try await assertCoordinatorRetryReusesSignedPayment(
            error: BroadcastError.ElectrumError(errorDetails: "offline")
        )
    }

    func testConfirmedBroadcastCompletesProofBeforeReturningToCancelledCaller() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: MockHwConnecting())
        let completion = AsyncGate()
        var completionStarted = false
        var completedTransactionId: String?
        let payment = Task {
            try await coordinator.signAndBroadcast(
                manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                afterBroadcast: { result in
                    completionStarted = true
                    await completion.wait()
                    completedTransactionId = result.txId
                }
            )
        }
        await waitUntil { completionStarted }
        XCTAssertTrue(completionStarted)
        manager.onAppBackgrounded()
        payment.cancel()
        coordinator.cancel()
        completion.open()

        let result = try await payment.value
        XCTAssertEqual(completedTransactionId, result.txId)
        XCTAssertEqual(result.txId, funding.broadcastTxId)
        XCTAssertEqual(funding.broadcastCalls, 1)
        coordinator.completeBroadcast()
    }

    func testCoordinatorCancelKeepsSignedPaymentAfterFailedBroadcast() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: connecting)
        funding.broadcastError = BroadcastError.ElectrumError(errorDetails: "offline")

        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: manager,
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2
            )
        }

        XCTAssertTrue(coordinator.hasPendingBroadcast)

        coordinator.cancel()

        XCTAssertTrue(coordinator.hasPendingBroadcast)

        funding.broadcastError = nil
        _ = try await coordinator.signAndBroadcast(
            manager: manager,
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2
        )

        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(funding.broadcastTransactions, [funding.signedTx.serializedTx, funding.signedTx.serializedTx])
    }

    func testCoordinatorDeniedFirstAttemptReleasesPreparedPaymentForRetry() async throws {
        for authorizationError in [MockHwFunding.TestError() as Error, CancellationError()] {
            let funding = MockHwFunding()
            let manager = HwWalletManager()
            let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: MockHwConnecting())
            var preparationCalls = 0

            await assertThrowsAsync {
                _ = try await coordinator.signAndBroadcast(
                    manager: manager,
                    address: "bc1qtest",
                    sats: 42000,
                    satsPerVByte: 2,
                    beforeFirstBroadcast: { _ in preparationCalls += 1 },
                    beforeBroadcastAttempt: { throw authorizationError }
                )
            }

            XCTAssertEqual(funding.signCalls, 1)
            XCTAssertEqual(funding.broadcastCalls, 0)
            XCTAssertFalse(coordinator.hasPendingBroadcast)

            _ = try await coordinator.signAndBroadcast(
                manager: manager,
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2,
                beforeFirstBroadcast: { _ in preparationCalls += 1 }
            )

            XCTAssertEqual(preparationCalls, 2)
            XCTAssertEqual(funding.broadcastCalls, 1)
        }
    }

    /// The answer can change while the payment waits for its turn on Core's queue.
    func testAnAttemptIsCheckedAgainRightBeforeItsBroadcast() async {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: MockHwConnecting())
        var checks = 0

        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                beforeBroadcastAttempt: {
                    checks += 1
                    if checks == 2 {
                        throw PaykitRequestsError.walletPaused
                    }
                }
            )
        } _: { error in
            XCTAssertEqual(error as? PaykitRequestsError, .walletPaused)
        }

        XCTAssertEqual(funding.broadcastCalls, 0)
        XCTAssertFalse(coordinator.isBroadcastUnresolved)
    }

    func testHardwareSubmissionRechecksCancellationAfterAwaitedPreparation() async {
        var prepared = false
        var nativeCalls = 0
        let task = Task { @MainActor in
            do {
                _ = try await OnChainHwService.broadcastAtBoundary(
                    beforeDispatch: { prepared = true; withUnsafeCurrentTask { $0?.cancel() } },
                    nativeBroadcast: { nativeCalls += 1; return "unexpected" }
                )
                XCTFail("Cancellation during preparation must not enter native broadcast")
            } catch {
                XCTAssertTrue((error as? PreparedOnchainSendNotSubmitted)?.underlying is CancellationError)
            }
        }
        await task.value
        XCTAssertTrue(prepared)
        XCTAssertEqual(nativeCalls, 0)
    }

    func testCoordinatorUnknownBroadcastFailureRemainsUncertainAndKeepsPendingPayment() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastError = MockHwFunding.TestError()

        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: manager,
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2
            )
        }

        XCTAssertTrue(coordinator.hasPendingBroadcast)
        XCTAssertEqual(funding.broadcastCalls, 1)

        funding.broadcastError = nil
        _ = try await coordinator.signAndBroadcast(
            manager: manager,
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            beforeFirstBroadcast: { _ in XCTFail("An attempted payment must not be prepared again") }
        )

        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(funding.broadcastTransactions, [funding.signedTx.serializedTx, funding.signedTx.serializedTx])
    }

    func testAPaymentIsToldWhenAServerMayHaveHadItsTransactionBefore() async {
        let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: MockHwFunding(), connecting: MockHwConnecting())
        var told: [Bool] = []
        let failures: [Error] = [
            PreparedOnchainSendNotSubmitted(underlying: MockHwFunding.TestError()), HwTransferError.broadcastUncertain, MockHwFunding.TestError(),
        ]

        for failure in failures {
            await assertThrowsAsync {
                _ = try await coordinator.signAndBroadcast(
                    manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                    broadcast: { _, wasHandedOver in
                        told.append(wasHandedOver)
                        throw failure
                    }
                )
            }
        }

        XCTAssertEqual(told, [false, false, true], "Only the second one may have reached a server")
    }

    func testAPaymentIsToldWhenTheTransactionBeforeCannotBeRead() async throws {
        _ = try storeCorruptRetainedSend()
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: MockHwFunding(), connecting: MockHwConnecting(), retainedSends: HwRetainedSendService()
        )
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        var told: [Bool] = []

        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                broadcast: { _, wasHandedOver in
                    told.append(wasHandedOver)
                    throw MockHwFunding.TestError()
                }
            )
        }

        XCTAssertEqual(told, [true], "It may have been the same one")
    }

    func testCoordinatorRetriesPreparationFailureBeforeBroadcast() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: MockHwConnecting())
        var beforeFirstBroadcastCalls = 0

        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: manager,
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2,
                beforeFirstBroadcast: { _ in
                    beforeFirstBroadcastCalls += 1
                    throw MockHwFunding.TestError()
                }
            )
        }

        XCTAssertTrue(coordinator.hasPendingBroadcast)
        XCTAssertEqual(funding.broadcastCalls, 0)

        _ = try await coordinator.signAndBroadcast(
            manager: manager,
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            beforeFirstBroadcast: { _ in beforeFirstBroadcastCalls += 1 }
        )

        XCTAssertEqual(beforeFirstBroadcastCalls, 2)
        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(funding.broadcastCalls, 1)
    }

    private func assertCoordinatorRetryReusesSignedPayment(error: Error) async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: connecting)
        var preparationCalls = 0
        var authorizationCalls = 0
        var completedTransactionIds: [String] = []
        funding.broadcastError = error

        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: manager,
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2,
                beforeFirstBroadcast: { _ in preparationCalls += 1 },
                beforeBroadcastAttempt: { authorizationCalls += 1 },
                afterBroadcast: { completedTransactionIds.append($0.txId) }
            )
        }

        XCTAssertTrue(coordinator.hasPendingBroadcast)
        XCTAssertFalse(coordinator.isBroadcastUnresolved)
        XCTAssertFalse(coordinator.isSigning)

        funding.broadcastError = nil
        _ = try await coordinator.signAndBroadcast(
            manager: manager,
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            beforeFirstBroadcast: { _ in preparationCalls += 1 },
            beforeBroadcastAttempt: { authorizationCalls += 1 },
            afterBroadcast: { completedTransactionIds.append($0.txId) }
        )

        XCTAssertEqual(funding.composeCalls.count, 1)
        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(funding.broadcastCalls, 2)
        XCTAssertEqual(funding.broadcastTransactions, [funding.signedTx.serializedTx, funding.signedTx.serializedTx])
        XCTAssertEqual(preparationCalls, 1)
        XCTAssertEqual(authorizationCalls, 4, "Each attempt is checked before it is kept and right before its broadcast")
        XCTAssertEqual(completedTransactionIds, [funding.broadcastTxId])
    }

    // MARK: - Retained ordinary sends

    private enum Failure {
        static let unknown = BroadcastError.ElectrumError(errorDetails: "Broadcast failed: response lost")
        static let refused = BroadcastError.ElectrumError(errorDetails: "Broadcast failed: min relay fee not met")
        static let spent = BroadcastError.ElectrumError(errorDetails: "Broadcast failed: bad-txns-inputs-missingorspent")
        static let connect = BroadcastError.ElectrumError(errorDetails: "Failed to connect to Electrum: offline")
    }

    private func send(
        _ coordinator: HwSendCoordinator,
        address: String = "bc1qtest",
        sats: UInt64 = 42000,
        satsPerVByte: UInt64 = 2
    ) async throws {
        _ = try await coordinator.signAndBroadcast(manager: HwWalletManager(), address: address, sats: sats, satsPerVByte: satsPerVByte)
    }

    private func storeCorruptRetainedSend(walletId: String = "jade:wallet") throws -> Data {
        let corrupt = Data("not json".utf8)
        let key = KeychainEntryType.hwRetainedSend(walletId: walletId)
        try Keychain.upsert(key: key, data: corrupt)
        addTeardownBlock { try? Keychain.delete(key: key) }
        return corrupt
    }

    private func failSend(
        _ coordinator: HwSendCoordinator,
        address: String = "bc1qtest",
        sats: UInt64 = 42000,
        satsPerVByte: UInt64 = 2
    ) async {
        await assertThrowsAsync {
            try await self.send(coordinator, address: address, sats: sats, satsPerVByte: satsPerVByte)
        }
    }

    private func assertSingleSignature(_ funding: MockHwFunding, broadcasts: Int, line: UInt = #line) {
        XCTAssertEqual(funding.signCalls, 1, line: line)
        XCTAssertEqual(funding.composeCalls.count, 1, line: line)
        XCTAssertEqual(funding.broadcastTransactions, Array(repeating: funding.signedTx.serializedTx, count: broadcasts), line: line)
    }

    func testRetainedSendOutlivesTheSheetAndRebroadcastsOriginalBytes() async throws {
        let errors: [Error] = [
            Failure.unknown, BroadcastError.TaskError(errorDetails: "task failed"), HwTransferError.broadcastUncertain, MockHwFunding.TestError(),
        ]
        for error in errors {
            let funding = MockHwFunding()
            let connecting = MockHwConnecting()
            let service = HwRetainedSendService.inMemory()
            funding.broadcastError = error
            await failSend(makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service))

            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(record, HwRetainedSend(
                walletId: "jade:wallet", address: "bc1qtest", sats: 42000, serializedTx: "rawtx",
                miningFeeSats: 141, feeRate: 1, totalSpent: 43186
            ))

            funding.broadcastError = nil
            let connects = connecting.ensureCalls
            let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
            let status = await reopened.retainedSendStatus(address: "bc1qtest", sats: 42000)
            XCTAssertEqual(status, .retry(funding.signedTx))
            _ = try await reopened.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                beforeFirstBroadcast: { _ in XCTFail("A retained payment must not be prepared again") }
            )

            assertSingleSignature(funding, broadcasts: 2)
            XCTAssertEqual(connecting.ensureCalls, connects, "A retry must not contact the device")
            let released = try await service.record(walletId: "jade:wallet")
            XCTAssertNil(released)
        }
    }

    func testWhatRunsBeforeSigningCanEndTheSendBeforeEachSignatureAndIsSkippedByARetry() async throws {
        let service = HwRetainedSendService.inMemory()
        var looks = 0
        func send(_ coordinator: HwSendCoordinator, endingAtLook ending: Int? = nil) async throws {
            looks = 0
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                beforeSigning: {
                    looks += 1
                    if looks == ending {
                        throw CancellationError()
                    }
                }
            )
        }
        let endings = [
            (look: 1, connects: 0, signatures: 0, name: "before the device is contacted"),
            (look: 2, connects: 1, signatures: 0, name: "once it is connected"),
            (look: 3, connects: 2, signatures: 1, name: "once it is connected again, as its session was gone"),
        ]
        for ending in endings {
            let (funding, connecting) = (MockHwFunding(), MockHwConnecting())
            funding.signErrors = [Bitkit.AppError(error: JadeError.DeviceDisconnected)]
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)

            await assertThrowsAsync { try await send(coordinator, endingAtLook: ending.look) } _: {
                XCTAssertTrue($0 is CancellationError, ending.name)
            }

            XCTAssertEqual(looks, ending.look, ending.name)
            XCTAssertEqual(connecting.ensureCalls, ending.connects, ending.name)
            XCTAssertEqual(funding.signCalls, ending.signatures, ending.name)
            XCTAssertEqual(funding.broadcastCalls, 0, ending.name)
            XCTAssertFalse(coordinator.isSigning, ending.name)
            XCTAssertFalse(coordinator.hasPendingBroadcast, ending.name)
            XCTAssertTrue(coordinator.canLeave, ending.name)
            let kept = try await service.record(walletId: "jade:wallet")
            XCTAssertNil(kept, ending.name)
        }

        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await assertThrowsAsync { try await send(coordinator) }
        XCTAssertEqual(looks, 2)

        funding.broadcastError = nil
        try await send(coordinator)
        XCTAssertEqual(looks, 0, "A retry asks for no signature")
        assertSingleSignature(funding, broadcasts: 2)
    }

    func testBroadcastTimeoutThenLeavingRebroadcastsOriginalBytes() async throws {
        let funding = MockHwFunding()
        funding.broadcastDelay = 0.4
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service, broadcastTimeout: 0.05
        )

        await assertThrowsAsync { try await self.send(coordinator) } _: { error in
            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
        }
        XCTAssertTrue(coordinator.canLeave)
        coordinator.cancel()
        XCTAssertTrue(coordinator.hasPendingBroadcast)

        funding.broadcastDelay = 0
        try await send(coordinator)

        assertSingleSignature(funding, broadcasts: 2)
    }

    func testChangedFeeOnTheSamePaymentRebroadcastsOriginalBytes() async throws {
        for reopensSheet in [false, true] {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let original = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            funding.broadcastError = Failure.unknown
            await failSend(original)

            funding.broadcastError = nil
            let retry = reopensSheet
                ? makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
                : original
            _ = try await retry.preparePreview(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 9
            )
            let status = await retry.retainedSendStatus(address: "bc1qtest", sats: 42000)
            XCTAssertEqual(status, .retry(funding.signedTx))
            try await send(retry, satsPerVByte: 9)

            assertSingleSignature(funding, broadcasts: 2)
        }
    }

    func testPreviewOfTheRetainedPaymentShowsItsFeeOverASeededCompose() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let manager = HwWalletManager()
        funding.broadcastError = Failure.unknown
        await failSend(makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service))
        let seededFee = funding.signedTx.miningFeeSats + 1

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
        reopened.seedPreview(
            walletId: "jade:wallet",
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 99,
            fundingState: manager.fundingStateFingerprint(walletId: "jade:wallet"),
            feeSats: seededFee
        )
        let fee = try await reopened.preparePreview(
            manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 99
        )

        XCTAssertEqual(fee, funding.signedTx.miningFeeSats)
        XCTAssertEqual(reopened.previewFeeSats, funding.signedTx.miningFeeSats)
        XCTAssertFalse(reopened.isPreviewLoading)
    }

    func testARetainedSendIsFoundBeforeAWalletIsSelected() async {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        funding.broadcastError = Failure.unknown
        await failSend(makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service))

        // The send sheet asks before any wallet is selected, so its Savings wait doesn't hide the retry
        let sheet = HwSendCoordinator(walletId: nil, retainedSends: service)
        XCTAssertFalse(sheet.isActive)
        let found = await sheet.hasRetainedSend(walletId: "jade:wallet", address: "bc1qtest", sats: 42000)
        let otherAmount = await sheet.hasRetainedSend(walletId: "jade:wallet", address: "bc1qtest", sats: 41000)
        let otherWallet = await sheet.hasRetainedSend(walletId: "trezor:other", address: "bc1qtest", sats: 42000)
        XCTAssertTrue(found)
        XCTAssertFalse(otherAmount)
        XCTAssertFalse(otherWallet)

        // A refused retry asks to sign again, which composes anew, so it doesn't lift the wait
        try? await service.markRetryRefused(walletId: "jade:wallet")
        let refused = await sheet.hasRetainedSend(walletId: "jade:wallet", address: "bc1qtest", sats: 42000)
        XCTAssertFalse(refused)
    }

    func testPreviewOfTheRetainedPaymentSkipsCompositionEvenWhenItWouldFail() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        funding.broadcastError = Failure.unknown
        await failSend(makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service))
        funding.composeError = MockHwFunding.TestError()
        let connects = connecting.ensureCalls

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
        reopened.selectWallet("trezor:other")
        reopened.selectWallet("jade:wallet", showsLoading: true)
        let fee = try await reopened.preparePreview(
            manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 99
        )

        XCTAssertEqual(fee, funding.signedTx.miningFeeSats)
        XCTAssertEqual(reopened.previewFeeSats, funding.signedTx.miningFeeSats)
        XCTAssertFalse(reopened.isFundingSourceLoading)
        XCTAssertFalse(reopened.isPreviewLoading)
        XCTAssertTrue(funding.estimateCalls.isEmpty)
        XCTAssertEqual(connecting.ensureCalls, connects, "A preview must not contact the device")
        assertSingleSignature(funding, broadcasts: 1)
    }

    func testPreviewOfAnotherPaymentStillComposesAndCanFail() async throws {
        let payments: [(address: String, sats: UInt64)] = [("bc1qother", 42000), ("bc1qtest", 50000)]
        for payment in payments {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            funding.broadcastError = Failure.unknown
            await failSend(coordinator)

            funding.composeError = MockHwFunding.TestError()
            await assertThrowsAsync {
                _ = try await coordinator.preparePreview(
                    manager: HwWalletManager(), address: payment.address, sats: payment.sats, satsPerVByte: 9
                )
            } _: { error in
                XCTAssertTrue(error is MockHwFunding.TestError)
            }
            XCTAssertEqual(funding.estimateCalls.count, 1)
            XCTAssertEqual(coordinator.previewFeeSats, 0)

            funding.composeError = nil
            let fee = try await coordinator.preparePreview(
                manager: HwWalletManager(), address: payment.address, sats: payment.sats, satsPerVByte: 9
            )
            XCTAssertEqual(fee, funding.funding.miningFeeSats)
            XCTAssertEqual(funding.estimateCalls.count, 2)
        }
    }

    func testRetainedRetrySatsOnlyCoversARetryToTheSameAddress() async {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: HwRetainedSendService(store: store)
        )
        let noRecord = await coordinator.retainedRetrySats(address: "bc1qtest")
        XCTAssertNil(noRecord)

        funding.broadcastError = Failure.unknown
        await failSend(coordinator)

        let sameAddress = await coordinator.retainedRetrySats(address: "bc1qtest")
        let otherAddress = await coordinator.retainedRetrySats(address: "bc1qother")
        XCTAssertEqual(sameAddress, 42000)
        XCTAssertNil(otherAddress)

        store.setFailures(load: true)
        let unreadable = await coordinator.retainedRetrySats(address: "bc1qtest")
        XCTAssertNil(unreadable)
    }

    func testARetainedSendComparesAddressesAsEverywhere() async throws {
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        for (address, other, isSame) in [("bc1qtest", "BC1QTEST", true), (legacy, legacy.lowercased(), false)] {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            funding.broadcastError = Failure.unknown
            await failSend(coordinator, address: address)
            let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)

            for coordinator in [coordinator, reopened] {
                let isRetained = await coordinator.hasRetainedSend(walletId: "jade:wallet", address: other, sats: 42000)
                XCTAssertEqual(isRetained, isSame, other)
                let status = await coordinator.retainedSendStatus(address: other, sats: 42000)
                XCTAssertEqual(status, isSame ? .retry(funding.signedTx) : .blocking, other)
            }

            if isSame {
                funding.broadcastError = nil
                try await send(coordinator, address: other)
                assertSingleSignature(funding, broadcasts: 2)
            }
        }
    }

    func testAConsentComparesAddressesAsEverywhere() async {
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        for (address, other, isSame) in [("bc1qother", "BC1QOTHER", true), (legacy, legacy.lowercased(), false)] {
            let funding = MockHwFunding()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
            funding.broadcastError = Failure.unknown
            await failSend(coordinator)

            coordinator.consentToNewSignature(address: address, sats: 42000)

            let status = await coordinator.retainedSendStatus(address: other, sats: 42000)
            XCTAssertEqual(status, isSame ? .none : .blocking, other)
        }
    }

    func testAComposedPreviewComparesAddressesAsEverywhere() async throws {
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        for (address, other, isSame) in [("bc1qtest", "BC1QTEST", true), (legacy, legacy.lowercased(), false)] {
            let funding = MockHwFunding()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
            let manager = HwWalletManager()

            for address in [address, other] {
                _ = try await coordinator.preparePreview(manager: manager, address: address, sats: 42000, satsPerVByte: 2)
            }

            XCTAssertEqual(funding.estimateCalls.count, isSame ? 1 : 2, other)
        }
    }

    func testRetainedRetrySatsIsNilAfterARefusedRetry() async {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastErrors = [Failure.unknown, Failure.refused]
        await failSend(coordinator)
        await failSend(coordinator)

        let refused = await coordinator.retainedRetrySats(address: "bc1qtest")
        XCTAssertNil(refused)
    }

    func testFirstAttemptRefusalReleasesAndTheNextAttemptSignsAnew() async throws {
        let errors: [Error] = [
            Failure.refused, Failure.spent,
            BroadcastError.InvalidHex(errorDetails: "bad hex"), BroadcastError.InvalidTransaction(errorDetails: "bad tx"),
        ]
        for error in errors {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            funding.broadcastError = error
            await failSend(coordinator)

            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertNil(record)
            XCTAssertFalse(coordinator.hasPendingBroadcast)

            funding.broadcastError = nil
            try await send(coordinator)
            XCTAssertEqual(funding.signCalls, 2)
        }
    }

    func testRetryRefusalKeepsTheRecordAndWarns() async throws {
        for refusal in [Failure.refused, Failure.spent] {
            let funding = MockHwFunding()
            let connecting = MockHwConnecting()
            let service = HwRetainedSendService.inMemory()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
            funding.broadcastErrors = [Failure.unknown, refusal]
            await failSend(coordinator)
            await assertThrowsAsync {
                try await self.send(coordinator)
            } _: { error in
                XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
            }

            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(record?.retryWasRefused, true)
            XCTAssertEqual(record?.serializedTx, funding.signedTx.serializedTx)
            XCTAssertTrue(coordinator.hasPendingBroadcast)
            XCTAssertFalse(coordinator.isBroadcastUnresolved)
            let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
            XCTAssertEqual(status, .blocking)
            assertSingleSignature(funding, broadcasts: 2)
        }
    }

    func testFirstAttemptConnectFailureLeavesNoRecordAndRetriesInThisSheet() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.connect
        await failSend(coordinator)

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(record)
        XCTAssertTrue(coordinator.hasPendingBroadcast, "The bytes stay in memory for Retry in this sheet")
        XCTAssertTrue(coordinator.canLeave)
        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .none)

        funding.broadcastError = nil
        try await send(coordinator)
        assertSingleSignature(funding, broadcasts: 2)
    }

    func testFirstAttemptConnectFailureDropsBytesOnLeave() async throws {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastError = Failure.connect
        await failSend(coordinator)

        coordinator.cancel()

        XCTAssertFalse(coordinator.hasPendingBroadcast)
        funding.broadcastError = nil
        try await send(coordinator)
        XCTAssertEqual(funding.signCalls, 2)
    }

    func testConnectFailureOnRetryKeepsTheRecord() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastErrors = [Failure.unknown, Failure.connect, nil]
        await failSend(coordinator)
        await failSend(coordinator)

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.retryWasRefused, false)
        coordinator.cancel()
        XCTAssertTrue(coordinator.hasPendingBroadcast)

        try await send(coordinator)
        assertSingleSignature(funding, broadcasts: 3)
    }

    func testDifferentPaymentWarnsWithZeroDeviceContact() async throws {
        for (address, sats) in [("bc1qother", UInt64(42000)), ("bc1qtest", UInt64(50000))] {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let original = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            funding.broadcastError = Failure.unknown
            await failSend(original)
            funding.broadcastError = nil

            let connecting = MockHwConnecting()
            let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
            for coordinator in [original, reopened] {
                let status = await coordinator.retainedSendStatus(address: address, sats: sats)
                XCTAssertEqual(status, .blocking)
                await assertThrowsAsync {
                    try await self.send(coordinator, address: address, sats: sats)
                } _: { error in
                    XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
                }
            }

            XCTAssertEqual(connecting.ensureCalls, 0)
            assertSingleSignature(funding, broadcasts: 1)
            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(record?.address, "bc1qtest")
        }
    }

    func testConsentThenSignsAndKeepsTheRecordUntilThen() async throws {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil
        let original = try await service.record(walletId: "jade:wallet")

        coordinator.consentToNewSignature(address: "bc1qother", sats: 50000)

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        XCTAssertTrue(store.deletedWalletIds.isEmpty)
        XCTAssertFalse(coordinator.hasPendingBroadcast)
        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 50000)
        XCTAssertEqual(status, .none)
        try await send(coordinator, address: "bc1qother", sats: 50000)
        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.composeCalls.last?.address, "bc1qother")
    }

    func testConsentCannotBeGrantedDuringAnInFlightBroadcast() async throws {
        let funding = MockHwFunding()
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        let payment = Task { try await self.send(coordinator) }
        await waitUntil { funding.broadcastCalls == 1 }

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNotNil(record)
        XCTAssertTrue(coordinator.hasPendingBroadcast)
        broadcast.open()
        await assertThrowsAsync { try await payment.value }
        let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(rebroadcastTx, funding.signedTx)
    }

    func testSuccessReleasesARecordWrittenBeforeDispatch() async throws {
        let funding = MockHwFunding()
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        let payment = Task { try await self.send(coordinator) }
        await waitUntil { funding.broadcastCalls == 1 }

        let duringDispatch = try await service.record(walletId: "jade:wallet")
        XCTAssertNotNil(duringDispatch)

        broadcast.open()
        try await payment.value
        let afterSuccess = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(afterSuccess)
    }

    // MARK: Observed retained sends

    private let observableTx = HwFundingSignedTx(
        serializedTx: "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300",
        miningFeeSats: 141,
        feeRate: 1,
        totalSpent: 43186
    )

    private func markObserved(_ service: HwRetainedSendService, walletId: String = "jade:wallet") async throws {
        try await service.markObserved(walletId: walletId, txIds: [SignedTransactionId.fromHex(observableTx.serializedTx)])
    }

    /// A first attempt that fails with an unknown outcome, whose transaction the watcher then sees.
    private func failThenObserve(
        funding: MockHwFunding,
        connecting: MockHwConnecting? = nil,
        service: HwRetainedSendService
    ) async throws -> HwSendCoordinator {
        funding.signedTx = observableTx
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: funding, connecting: connecting ?? MockHwConnecting(), retainedSends: service
        )
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil
        try await markObserved(service)
        return coordinator
    }

    func testForwardThenErrorThenObservedThenRetryRebroadcastsAndReleases() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, connecting: connecting, service: service)
        let connects = connecting.ensureCalls

        XCTAssertTrue(coordinator.hasPendingBroadcast, "The sign button stays Retry in the open sheet")
        let result = try await coordinator.signAndBroadcast(manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2)

        XCTAssertEqual(result.txId, funding.broadcastTxId)
        assertSingleSignature(funding, broadcasts: 2)
        XCTAssertEqual(connecting.ensureCalls, connects, "A retry must not contact the device")
        let released = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(released)
    }

    func testAnyRetryFailureOfAnObservedRecordIsASuccess() async throws {
        let errors: [Error] = [
            Failure.refused, Failure.spent, Failure.unknown, Failure.connect, HwTransferError.broadcastUncertain,
            BroadcastError.TaskError(errorDetails: "task"),
        ]
        for error in errors {
            let funding = MockHwFunding()
            let connecting = MockHwConnecting()
            let service = HwRetainedSendService.inMemory()
            let coordinator = try await failThenObserve(funding: funding, connecting: connecting, service: service)
            let connects = connecting.ensureCalls
            funding.broadcastError = error
            var afterBroadcastTxId: String?

            let result = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                afterBroadcast: { afterBroadcastTxId = $0.txId }
            )

            let expectedTxId = try SignedTransactionId.fromHex(observableTx.serializedTx)
            XCTAssertEqual(result, HwFundingBroadcastResult(txId: expectedTxId, miningFeeSats: 141, feeRate: 1, totalSpent: 43186), "\(error)")
            XCTAssertEqual(afterBroadcastTxId, expectedTxId, "\(error)")
            XCTAssertFalse(coordinator.isBroadcastUnresolved)
            assertSingleSignature(funding, broadcasts: 2)
            XCTAssertEqual(connecting.ensureCalls, connects, "\(error)")
            let released = try await service.record(walletId: "jade:wallet")
            XCTAssertNil(released, "\(error)")
        }
    }

    func testAnyFirstAttemptFailureOfAnObservedRecordIsASuccessWithOneSignature() async throws {
        let errors: [Error] = [Failure.refused, Failure.spent, Failure.unknown, Failure.connect, HwTransferError.broadcastUncertain]
        for error in errors {
            let funding = MockHwFunding()
            funding.signedTx = observableTx
            let broadcast = AsyncGate()
            funding.broadcastGate = broadcast
            funding.broadcastError = error
            let service = HwRetainedSendService.inMemory()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            let payment = Task {
                try await coordinator.signAndBroadcast(manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2)
            }
            await waitUntil { funding.broadcastCalls == 1 }

            try await markObserved(service)
            broadcast.open()
            let result = try await payment.value

            try XCTAssertEqual(result.txId, SignedTransactionId.fromHex(observableTx.serializedTx), "\(error)")
            assertSingleSignature(funding, broadcasts: 1)
            let released = try await service.record(walletId: "jade:wallet")
            XCTAssertNil(released, "\(error)")
        }
    }

    func testFirstAttemptRefusalOfAnUnobservedRecordStillReleasesAsAFailure() async throws {
        let funding = MockHwFunding()
        funding.signedTx = observableTx
        funding.broadcastError = Failure.refused
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)

        await failSend(coordinator)

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(record)
    }

    func testObservedRecordIsNotCompletedByACancelledAttempt() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)
        funding.broadcastError = CancellationError()

        await assertThrowsAsync {
            try await self.send(coordinator)
        } _: { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.observed, true)
    }

    func testRetryThatWasRefusedBeforeBeingObservedStaysARetryAndSucceeds() async throws {
        let funding = MockHwFunding()
        funding.signedTx = observableTx
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastErrors = [Failure.unknown, Failure.spent, Failure.spent]
        await failSend(coordinator)
        await failSend(coordinator)
        try await markObserved(service)

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.retryWasRefused, true)
        XCTAssertTrue(coordinator.hasPendingBroadcast)
        let rebroadcast = await coordinator.retainedRebroadcastTx(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(rebroadcast, observableTx, "The sign button stays Retry and needs no current fee rate")

        try await send(coordinator)

        assertSingleSignature(funding, broadcasts: 3)
        let released = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(released)
    }

    func testReopenedSamePaymentWithAnObservedRecordBlocksWithoutDeviceContact() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        _ = try await failThenObserve(funding: funding, connecting: connecting, service: service)
        let connects = connecting.ensureCalls

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
        let status = await reopened.retainedSendStatus(address: "bc1qtest", sats: 42000)

        XCTAssertEqual(status, .blocking)
        XCTAssertEqual(connecting.ensureCalls, connects)
        assertSingleSignature(funding, broadcasts: 1)
    }

    func testConsentOverAnObservedRecordSignsTheSamePaymentAnew() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        _ = try await failThenObserve(funding: funding, service: service)

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        reopened.consentToNewSignature(address: "bc1qtest", sats: 42000)

        let status = await reopened.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .none)
        funding.signedTx = newSignedTx
        try await send(reopened)
        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastTransactions.last, newSignedTx.serializedTx)
    }

    func testYesSendOverAFeeLockedReviewShowsTheCurrentFeeAndTheNextSwipeSignsWithoutWarning() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        funding.signedTx = observableTx
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil

        let locked = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(locked.retrySignedTx, observableTx)
        try await markObserved(service)
        let warned = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(warned, .blocking)
        let original = try await service.record(walletId: "jade:wallet")

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        coordinator.discardPreviewFee()

        // The fee reload must not lock again from the record that is still there.
        let reloaded = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: "bc1qtest", sats: 42000)
        let retrySats = await coordinator.retainedRetrySats(address: "bc1qtest")
        XCTAssertEqual(reloaded, .none, "No lock and no second warning")
        XCTAssertNil(rebroadcastTx, "Neither the fee nor the Retry label comes from the old bytes")
        XCTAssertNil(retrySats)
        XCTAssertFalse(coordinator.hasPendingBroadcast)
        XCTAssertEqual(coordinator.previewFeeSats, 0)
        let fee = try await coordinator.preparePreview(
            manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 9
        )
        XCTAssertEqual(funding.estimateCalls.count, 1)
        XCTAssertEqual(fee, funding.funding.miningFeeSats)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)

        funding.signedTx = newSignedTx
        try await send(coordinator, satsPerVByte: 9)
        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.composeCalls.last?.satsPerVByte, 9, "Signs the fee on screen")
        XCTAssertEqual(funding.broadcastTransactions.last, newSignedTx.serializedTx)
    }

    func testRetainedSendLocksNoFeeForAPaymentThatNoLongerMatches() async {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = MockHwFunding.TestError()
        await failSend(coordinator)

        let same = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertNotNil(same.retrySignedTx)
        for payment in [(address: "bc1qother", sats: UInt64(42000)), (address: "bc1qtest", sats: UInt64(50000))] {
            let status = await coordinator.retainedSendStatus(address: payment.address, sats: payment.sats)
            let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: payment.address, sats: payment.sats)
            XCTAssertNil(status.retrySignedTx)
            XCTAssertNil(rebroadcastTx)
        }
    }

    func testDifferentPaymentWithAnObservedRecordSignsWithNoWarning() async throws {
        let payments: [(address: String, sats: UInt64)] = [("bc1qother", 42000), ("bc1qtest", 50000)]
        for reopensSheet in [false, true] {
            for payment in payments {
                let funding = MockHwFunding()
                let service = HwRetainedSendService.inMemory()
                let original = try await failThenObserve(funding: funding, service: service)
                let coordinator = reopensSheet
                    ? makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
                    : original

                let status = await coordinator.retainedSendStatus(address: payment.address, sats: payment.sats)
                XCTAssertEqual(status, .none)
                try await send(coordinator, address: payment.address, sats: payment.sats)

                XCTAssertEqual(funding.signCalls, 2)
                XCTAssertEqual(funding.composeCalls.last?.address, payment.address)
                XCTAssertEqual(funding.composeCalls.last?.sats, payment.sats)
                let record = try await service.record(walletId: "jade:wallet")
                XCTAssertNil(record)
            }
        }
    }

    func testPreviewOfADifferentPaymentDropsTheObservedAttemptSoTheButtonIsNotRetry() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)
        XCTAssertTrue(coordinator.hasPendingBroadcast)

        _ = try await coordinator.preparePreview(
            manager: HwWalletManager(), address: "bc1qother", sats: 50000, satsPerVByte: 2
        )

        XCTAssertFalse(coordinator.hasPendingBroadcast)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNotNil(record, "The record is replaced only once that send has signed")
    }

    func testFailedNewSendOverAnObservedRecordLeavesTheOriginalGuarded() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = try await failThenObserve(funding: funding, connecting: connecting, service: service)
        let original = try await service.record(walletId: "jade:wallet")

        connecting.connectError = MockHwFunding.TestError()
        await failSend(coordinator, address: "bc1qother")
        connecting.connectError = nil

        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertTrue(store.deletedWalletIds.isEmpty)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
        let status = await reopened.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .blocking)
        try await send(reopened)
        XCTAssertEqual(funding.signCalls, 1, "Repeating the original rebroadcasts it and never signs again")
        XCTAssertEqual(funding.broadcastTransactions.last, observableTx.serializedTx)
    }

    func testFailedReplaceWriteOverAnObservedRecordDoesNotDispatch() async throws {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        _ = try await failThenObserve(funding: funding, service: service)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        store.setFailures(save: true)

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        await assertThrowsAsync {
            try await self.send(reopened, address: "bc1qother")
        } _: { error in
            XCTAssertTrue(error is MockHwRetainedSendStore.StoreError, "\(error)")
        }

        store.setFailures()
        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastCalls, 1, "The new bytes never go out")
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
    }

    func testNotSubmittedReplacementPutsTheOriginalBackForBothReplacementKinds() async throws {
        for consents in [false, true] {
            let funding = MockHwFunding()
            let store = MockHwRetainedSendStore()
            let service = HwRetainedSendService(store: store)
            _ = try await failThenObserve(funding: funding, service: service)
            let original = try await service.record(walletId: "jade:wallet")
            funding.signedTx = newSignedTx

            let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            if consents {
                reopened.consentToNewSignature(address: "bc1qother", sats: 42000)
            }
            funding.beforeDispatchErrors = [MockHwFunding.TestError()]
            await assertThrowsAsync {
                _ = try await reopened.signAndBroadcast(
                    manager: HwWalletManager(), address: "bc1qother", sats: 42000, satsPerVByte: 2
                )
            }

            XCTAssertEqual(funding.broadcastCalls, 1)
            XCTAssertTrue(store.deletedWalletIds.isEmpty)
            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(record, original)
        }
    }

    func testConsentThenSigningIdenticalBytesThatAreNotSubmittedKeepsTheRecord() async throws {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        _ = try await failThenObserve(funding: funding, service: service)
        let original = try await service.record(walletId: "jade:wallet")

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        reopened.consentToNewSignature(address: "bc1qtest", sats: 42000)
        funding.beforeDispatchErrors = [MockHwFunding.TestError()]
        await assertThrowsAsync {
            _ = try await reopened.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2
            )
        }

        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertTrue(store.deletedWalletIds.isEmpty)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
    }

    // MARK: Consent to a new signature

    private let newSignedTx = HwFundingSignedTx(serializedTx: "newtx", miningFeeSats: 300, feeRate: 9, totalSpent: 42300)

    private func consentAndSignIdenticalBytes(
        funding: MockHwFunding,
        service: HwRetainedSendService,
        failure: Error
    ) async throws -> (coordinator: HwSendCoordinator, error: Error?) {
        let original = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastErrors = [Failure.unknown]
        await failSend(original)

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        reopened.consentToNewSignature(address: "bc1qtest", sats: 42000)
        funding.broadcastErrors = [failure]
        var thrown: Error?
        await assertThrowsAsync {
            try await self.send(reopened)
        } _: { error in
            thrown = error
        }

        XCTAssertEqual(funding.signCalls, 2, "Consent signs anew")
        XCTAssertEqual(funding.broadcastTransactions, Array(repeating: funding.signedTx.serializedTx, count: 2))
        return (reopened, thrown)
    }

    func testConsentThenSigningIdenticalBytesThenRefusalKeepsTheRecordAndWarns() async throws {
        for refusal in [Failure.refused, Failure.spent] {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()

            let (coordinator, error) = try await consentAndSignIdenticalBytes(funding: funding, service: service, failure: refusal)

            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(record?.serializedTx, funding.signedTx.serializedTx)
            XCTAssertEqual(record?.retryWasRefused, true)
            XCTAssertTrue(coordinator.hasPendingBroadcast)
            let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
            XCTAssertEqual(status, .blocking)
        }
    }

    func testConsentThenSigningIdenticalBytesThenConnectFailureKeepsTheRecord() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()

        let (coordinator, error) = try await consentAndSignIdenticalBytes(funding: funding, service: service, failure: Failure.connect)

        XCTAssertEqual(error.map { "\($0)" }, "\(Failure.connect)", "A retry's connect failure keeps its own error")
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.serializedTx, funding.signedTx.serializedTx)
        XCTAssertEqual(record?.retryWasRefused, false)
        XCTAssertTrue(coordinator.hasPendingBroadcast)

        funding.broadcastErrors = []
        try await send(coordinator)
        XCTAssertEqual(funding.signCalls, 2, "Retry rebroadcasts the kept bytes")
        XCTAssertEqual(funding.broadcastTransactions, Array(repeating: funding.signedTx.serializedTx, count: 3))
    }

    func testConsentThenDeviceRejectionKeepsTheRecordAndWarnsAgain() async throws {
        let payments: [(address: String, sats: UInt64)] = [("bc1qother", 42000), ("bc1qtest", 42000)]
        for payment in payments {
            for isObserved in [false, true] {
                for leavesTheSignScreen in [false, true] {
                    let funding = MockHwFunding()
                    let service = HwRetainedSendService.inMemory()
                    funding.signedTx = observableTx
                    let original = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
                    funding.broadcastError = Failure.unknown
                    await failSend(original)
                    funding.broadcastError = nil
                    if isObserved {
                        try await markObserved(service)
                    }
                    try await service.markRetryRefused(walletId: "jade:wallet")
                    let before = try await service.record(walletId: "jade:wallet")

                    original.consentToNewSignature(address: payment.address, sats: payment.sats)
                    funding.signError = MockHwFunding.TestError()
                    await failSend(original, address: payment.address, sats: payment.sats)
                    funding.signError = nil

                    XCTAssertEqual(funding.signCalls, 2)
                    XCTAssertEqual(funding.broadcastCalls, 1)
                    let after = try await service.record(walletId: "jade:wallet")
                    XCTAssertEqual(after, before)

                    if leavesTheSignScreen {
                        original.cancel()
                        let status = await original.retainedSendStatus(address: payment.address, sats: payment.sats)
                        XCTAssertEqual(status, isObserved && payment.address == "bc1qother" ? .none : .blocking)
                    } else {
                        let rebroadcastTx = await original.retainedRebroadcastTx(
                            address: payment.address, sats: payment.sats
                        )
                        XCTAssertNil(rebroadcastTx, "The sign screen keeps its sign label, not Retry")
                        funding.signedTx = newSignedTx
                        try await send(original, address: payment.address, sats: payment.sats)
                        XCTAssertEqual(funding.signCalls, 3, "Tapping again asks the device for a new signature")
                        XCTAssertEqual(funding.broadcastTransactions, [observableTx.serializedTx, newSignedTx.serializedTx])
                    }
                }
            }
        }
    }

    func testConsentThenLeavingWarnsAgainWithNoSigning() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil
        let before = try await service.record(walletId: "jade:wallet")
        let connects = connecting.ensureCalls

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        coordinator.cancel()

        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .blocking)
        await assertThrowsAsync {
            try await self.send(coordinator, address: "bc1qother")
        } _: { error in
            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
        }
        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(connecting.ensureCalls, connects)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, before)
    }

    func testLeavingWhileConnectingAfterConsentKeepsTheRecord() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil
        let before = try await service.record(walletId: "jade:wallet")
        let connect = AsyncGate()
        connecting.connectGate = connect
        let connects = connecting.ensureCalls

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        let payment = Task { try await self.send(coordinator, address: "bc1qother") }
        await waitUntil { connecting.ensureCalls == connects + 1 }
        coordinator.cancel()
        connect.open()
        await assertThrowsAsync { try await payment.value }

        XCTAssertEqual(funding.signCalls, 1)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, before)
    }

    func testNewCoordinatorHasNoConsent() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)

        let restarted = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        let status = await restarted.retainedSendStatus(address: "bc1qtest", sats: 42000)

        XCTAssertEqual(status, .blocking)
    }

    private enum PreSigningFailure: CaseIterable {
        case deviceNotConnected
        case deviceRejection
        case signingTimeout
    }

    private func failBeforeSigning(
        _ failure: PreSigningFailure,
        coordinator: HwSendCoordinator,
        funding: MockHwFunding,
        connecting: MockHwConnecting,
        address: String,
        sats: UInt64
    ) async {
        switch failure {
        case .deviceNotConnected:
            connecting.connectError = MockHwFunding.TestError()
        case .deviceRejection:
            funding.signError = MockHwFunding.TestError()
        case .signingTimeout:
            funding.signDelay = 2
        }
        await assertThrowsAsync {
            try await self.send(coordinator, address: address, sats: sats)
        } _: { error in
            if failure == .signingTimeout {
                XCTAssertEqual(error as? HwTransferError, .signingTimeout)
            }
        }
        connecting.connectError = nil
        funding.signError = nil
        funding.signDelay = 0
    }

    func testConsentSurvivesAFailureBeforeSigningSoTheNextTapSignsAnew() async throws {
        let payments: [(address: String, sats: UInt64, isObserved: Bool)] = [("bc1qtest", 42000, true), ("bc1qother", 42000, false)]
        for payment in payments {
            for failure in PreSigningFailure.allCases {
                let funding = MockHwFunding()
                let connecting = MockHwConnecting()
                let service = HwRetainedSendService.inMemory()
                funding.signedTx = observableTx
                let coordinator = makeCoordinator(
                    walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service, signTimeout: 0.5
                )
                funding.broadcastError = Failure.unknown
                await failSend(coordinator)
                funding.broadcastError = nil
                if payment.isObserved {
                    try await markObserved(service)
                }
                let original = try await service.record(walletId: "jade:wallet")

                coordinator.consentToNewSignature(address: payment.address, sats: payment.sats)
                await failBeforeSigning(
                    failure, coordinator: coordinator, funding: funding, connecting: connecting, address: payment.address, sats: payment.sats
                )

                let held = try await service.record(walletId: "jade:wallet")
                XCTAssertEqual(held, original)
                let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: payment.address, sats: payment.sats)
                XCTAssertNil(rebroadcastTx, "\(failure): the button must not offer the old bytes as a Retry")
                XCTAssertFalse(coordinator.hasPendingBroadcast)
                let status = await coordinator.retainedSendStatus(address: payment.address, sats: payment.sats)
                XCTAssertEqual(status, .none)

                funding.signedTx = newSignedTx
                try await send(coordinator, address: payment.address, sats: payment.sats)

                XCTAssertEqual(funding.signCalls, failure == .deviceNotConnected ? 2 : 3, "\(failure)")
                XCTAssertEqual(funding.broadcastTransactions, [observableTx.serializedTx, newSignedTx.serializedTx], "\(failure)")
                let record = try await service.record(walletId: "jade:wallet")
                XCTAssertNil(record)
            }
        }
    }

    func testConsentIsUsedUpOnceTheNewBytesAreSignedAndRetained() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.signedTx = newSignedTx

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")
        funding.broadcastError = nil
        XCTAssertEqual(funding.signCalls, 2)

        let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: "bc1qother", sats: 42000)
        XCTAssertEqual(rebroadcastTx, newSignedTx, "Retry refers to the new bytes")
        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status.retrySignedTx, newSignedTx)

        try await send(coordinator, address: "bc1qother")
        XCTAssertEqual(funding.signCalls, 2, "No consent is left to sign with")
        XCTAssertEqual(funding.broadcastTransactions.suffix(2), [newSignedTx.serializedTx, newSignedTx.serializedTx])
    }

    func testConsentCoversOnlyItsOwnPaymentAndADifferentRequestEndsIt() async {
        let others: [(address: String, sats: UInt64)] = [("bc1qother", 50000), ("bc1qtest", 42000)]
        for other in others {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            funding.broadcastError = Failure.unknown
            await failSend(coordinator)
            funding.broadcastError = nil

            coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
            let different = await coordinator.retainedSendStatus(address: other.address, sats: other.sats)
            let back = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)

            XCTAssertNotEqual(different, .none)
            XCTAssertEqual(back, .blocking)
        }
    }

    func testSwitchingWalletEndsConsent() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)

        coordinator.selectWallet("trezor:wallet")
        coordinator.selectWallet("jade:wallet")

        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .blocking)
    }

    /// A sign screen left through Learn More gets no cancel, so starting the next transfer is what ends its consent.
    func testStartingANewTransferEndsConsentLeftWithoutACancel() async throws {
        for isObservedRepeat in [false, true] {
            let funding = MockHwFunding()
            let connecting = MockHwConnecting()
            let service = HwRetainedSendService.inMemory()
            let coordinator: HwSendCoordinator
            let address: String
            if isObservedRepeat {
                coordinator = try await failThenObserve(funding: funding, connecting: connecting, service: service)
                address = "bc1qtest"
            } else {
                coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
                funding.broadcastError = Failure.unknown
                await failSend(coordinator)
                funding.broadcastError = nil
                address = "bc1qother"
            }
            let before = try await service.record(walletId: "jade:wallet")
            coordinator.consentToNewSignature(address: address, sats: 42000)
            funding.signError = MockHwFunding.TestError()
            await failSend(coordinator, address: address)
            funding.signError = nil
            let signatures = funding.signCalls
            let connects = connecting.ensureCalls

            coordinator.selectWallet("jade:wallet", initialAvailableSats: 0, showsLoading: true)
            coordinator.endRetainedSendConsent()

            let status = await coordinator.retainedSendStatus(address: address, sats: 42000)
            XCTAssertEqual(status, .blocking)
            if !isObservedRepeat {
                await assertThrowsAsync {
                    try await self.send(coordinator, address: address)
                } _: { error in
                    XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
                }
            }
            XCTAssertEqual(funding.signCalls, signatures)
            XCTAssertEqual(connecting.ensureCalls, connects)
            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(record, before)
        }
    }

    func testEndingConsentKeepsTheBytesHeldForRetryOnThisScreen() async throws {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastError = Failure.connect
        await failSend(coordinator)

        coordinator.endRetainedSendConsent()

        XCTAssertTrue(coordinator.hasPendingBroadcast)
        funding.broadcastError = nil
        try await send(coordinator)
        assertSingleSignature(funding, broadcasts: 2)
    }

    private func assertPassphrasePromptedByConsentedSend(
        _ coordinator: HwSendCoordinator,
        address: String = "bc1qtest",
        line: UInt = #line
    ) async {
        await assertThrowsAsync(line: line) {
            try await self.send(coordinator, address: address)
        } _: { error in
            XCTAssertEqual(error as? HwPassphraseError, .required, line: line)
        }
        coordinator.requestPassphrase()
    }

    func testDismissingThePassphrasePromptKeepsConsentOnARepeatOfAnObservedPayment() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, connecting: connecting, service: service)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        connecting.connectError = HwPassphraseError.required
        await assertPassphrasePromptedByConsentedSend(coordinator)

        coordinator.dismissPassphrase()

        XCTAssertFalse(coordinator.isPassphraseRequired)
        let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: "bc1qtest", sats: 42000)
        XCTAssertNil(rebroadcastTx, "The button keeps its sign label, not Retry")
        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .none)

        await assertPassphrasePromptedByConsentedSend(coordinator)
        XCTAssertTrue(coordinator.isPassphraseRequired, "The next tap asks for the passphrase again")
        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(funding.broadcastTransactions, [observableTx.serializedTx], "The old bytes are not rebroadcast, so no false success")
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)

        connecting.connectError = nil
        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qtest")
        XCTAssertEqual(funding.broadcastTransactions, [observableTx.serializedTx, newSignedTx.serializedTx])
    }

    func testDismissingThePassphrasePromptKeepsConsentForADifferentPayment() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.signedTx = newSignedTx
        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        connecting.connectError = HwPassphraseError.required
        await assertPassphrasePromptedByConsentedSend(coordinator, address: "bc1qother")

        coordinator.dismissPassphrase()
        connecting.connectError = nil

        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qother")
    }

    func testLeavingAfterDismissingThePassphrasePromptEndsConsent() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, connecting: connecting, service: service)
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        connecting.connectError = HwPassphraseError.required
        await assertPassphrasePromptedByConsentedSend(coordinator)
        coordinator.dismissPassphrase()

        coordinator.cancel()

        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .blocking)
    }

    func testFailedPassphraseSubmitKeepsConsent() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, connecting: connecting, service: service)
        funding.signedTx = newSignedTx
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        connecting.connectError = HwPassphraseError.required
        await assertPassphrasePromptedByConsentedSend(coordinator)

        connecting.reconnectError = HwPassphraseError.mismatch
        await assertThrowsAsync {
            try await coordinator.reconnectWithPassphrase("wrong", manager: connecting)
        } _: { error in
            XCTAssertEqual(error as? HwPassphraseError, .mismatch)
        }

        XCTAssertEqual(connecting.reconnectCalls.map(\.passphrase), ["wrong"])
        XCTAssertTrue(coordinator.isPassphraseRequired, "The prompt stays open for another try")
        connecting.connectError = nil
        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qtest")
    }

    func testConsentReplacesTheRecordOnlyAfterSigningAndBeforeDispatch() async throws {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil
        let original = try await service.record(walletId: "jade:wallet")

        funding.signedTx = newSignedTx
        let sign = AsyncGate()
        funding.signGate = sign
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast
        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        let payment = Task { try await self.send(coordinator, address: "bc1qother") }

        await waitUntil { funding.signCalls == 2 }
        let whileSigning = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(whileSigning, original)

        sign.open()
        await waitUntil { funding.broadcastCalls == 2 }
        let whileDispatching = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(whileDispatching?.serializedTx, newSignedTx.serializedTx)
        XCTAssertEqual(whileDispatching?.address, "bc1qother")
        XCTAssertTrue(store.deletedWalletIds.isEmpty, "Replaced in one write, with no delete in between")

        broadcast.open()
        try await payment.value
    }

    func testFailedReplaceWriteWithConsentDoesNotDispatch() async throws {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        store.setFailures(save: true)
        await failSend(coordinator, address: "bc1qother")
        store.setFailures()

        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastCalls, 1)
        XCTAssertTrue(store.deletedWalletIds.isEmpty)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .none, "Nothing replaced the record, so the consent still stands")
        XCTAssertFalse(coordinator.hasPendingBroadcast)

        try await send(coordinator, address: "bc1qother")
        XCTAssertEqual(funding.signCalls, 3, "The next tap signs anew")
        XCTAssertEqual(funding.broadcastTransactions.last, newSignedTx.serializedTx)
    }

    // MARK: Restoring a replaced record

    private func assertSignsAnewWithConsent(
        _ coordinator: HwSendCoordinator,
        funding: MockHwFunding,
        address: String,
        line: UInt = #line
    ) async throws {
        let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: address, sats: 42000)
        XCTAssertNil(rebroadcastTx, "The button keeps its sign label, not Retry", line: line)
        let status = await coordinator.retainedSendStatus(address: address, sats: 42000)
        XCTAssertEqual(status, .none, line: line)
        XCTAssertFalse(coordinator.hasPendingBroadcast, line: line)

        let signatures = funding.signCalls
        let broadcasts = funding.broadcastTransactions.count
        funding.broadcastError = nil
        funding.broadcastErrors = []
        try await send(coordinator, address: address)

        XCTAssertEqual(funding.signCalls, signatures + 1, "The next tap asks the device for a new signature", line: line)
        XCTAssertEqual(funding.broadcastTransactions.dropFirst(broadcasts), [newSignedTx.serializedTx], "Only the new bytes go out", line: line)
    }

    func testRefusalOfARepeatOfAnObservedPaymentThenSignsAnewWithNoFalseSuccess() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        await assertThrowsAsync {
            try await self.send(coordinator)
        } _: { error in
            XCTAssertFalse(error is HwTransferError, "A first attempt refusal keeps its own error: \(error)")
        }

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qtest")
        XCTAssertEqual(funding.broadcastTransactions, [observableTx.serializedTx, newSignedTx.serializedTx, newSignedTx.serializedTx])
    }

    func testRefusalOfADifferentPaymentOverAnUnobservedRecordThenSignsAnew() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qother")
        XCTAssertEqual(funding.broadcastTransactions, ["rawtx", newSignedTx.serializedTx, newSignedTx.serializedTx])
    }

    func testLeavingAfterARefusedRepeatWarnsAgain() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        await failSend(coordinator)

        coordinator.cancel()

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .blocking)
    }

    func testLeavingWhileTheBroadcastIsInFlightIsNotUndoneByItsRefusal() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        let payment = Task { try await self.send(coordinator, address: "bc1qother") }
        await waitUntil { funding.broadcastCalls == 2 }
        coordinator.cancel()
        broadcast.open()
        await assertThrowsAsync { try await payment.value }

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .blocking)
        await assertThrowsAsync {
            try await self.send(coordinator, address: "bc1qother")
        } _: { error in
            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
        }
        XCTAssertEqual(funding.signCalls, 2)
    }

    func testRefusalAfterARetryOfAConsentedConnectFailureThenSignsAnew() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastErrors = [Failure.connect, Failure.refused]

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")
        let heldTx = await coordinator.retainedRebroadcastTx(address: "bc1qother", sats: 42000)
        XCTAssertEqual(heldTx, newSignedTx, "A connect failure keeps its in-memory Retry and gets no consent")
        await failSend(coordinator, address: "bc1qother")

        XCTAssertEqual(funding.signCalls, 2, "The Retry itself reused the held bytes")
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qother")
    }

    func testRefusalOnARetryOfTheNewBytesGetsNoConsent() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.signedTx = newSignedTx
        funding.broadcastErrors = [Failure.unknown, Failure.refused]

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")
        await failSend(coordinator, address: "bc1qother")

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.serializedTx, newSignedTx.serializedTx)
        XCTAssertEqual(record?.retryWasRefused, true)
        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .blocking)
        XCTAssertEqual(funding.signCalls, 2)
    }

    func testObservedReplacementWithNoConsentGetsNoConsentFromItsRefusal() async throws {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.signedTx = observableTx
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let beforeObserved = try await service.record(walletId: "jade:wallet")
        let unobserved = try XCTUnwrap(beforeObserved)
        try await markObserved(service)
        let observed = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused

        await failSend(coordinator, address: "bc1qother")

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, observed)
        // An observed record never warns for another payment, so only a record still in doubt shows whether consent is held.
        try store.save(unobserved)
        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .blocking)
    }

    func testNewBytesObservedBeforeTheRestoreStayTheRecordAndGetNoConsent() async throws {
        let funding = MockHwFunding()
        let store = ScriptedLoadRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        let payment = Task { try await self.send(coordinator) }
        await waitUntil { funding.broadcastCalls == 2 }
        // The send's own observed check misses it, and the restore then sees it.
        store.script([.markObservedAfterReading])
        broadcast.open()
        await assertThrowsAsync { try await payment.value }

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.serializedTx, newSignedTx.serializedTx)
        XCTAssertEqual(record?.observed, true)
        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .blocking)
        let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(rebroadcastTx, newSignedTx)
    }

    func testFailedReadAfterARestoreKeepsConsent() async throws {
        let funding = MockHwFunding()
        let store = ScriptedLoadRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        let payment = Task { try await self.send(coordinator, address: "bc1qother") }
        await waitUntil { funding.broadcastCalls == 2 }
        // The send's own observed check and the restore read normally, and the next read after settling fails.
        store.script([.read, .read, .fail])
        broadcast.open()
        await assertThrowsAsync { try await payment.value }

        await assertThrowsAsync { _ = try await service.record(walletId: "jade:wallet") }
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qother")
    }

    func testRefusedRepeatOfAnObservedPaymentSignsAnewDespiteALaterFailedRead() async throws {
        let funding = MockHwFunding()
        let store = ScriptedLoadRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = try await failThenObserve(funding: funding, service: service)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        let payment = Task { try await self.send(coordinator) }
        await waitUntil { funding.broadcastCalls == 2 }
        store.script([.read, .read, .fail])
        broadcast.open()
        await assertThrowsAsync { try await payment.value }

        let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: "bc1qtest", sats: 42000)
        XCTAssertNil(rebroadcastTx, "The old bytes are not offered as a Retry")

        // This tap's read is the one that fails, so it stops before any device contact and sends nothing.
        await assertThrowsAsync { try await self.send(coordinator) }
        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastTransactions, [observableTx.serializedTx, newSignedTx.serializedTx])
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)

        try await assertSignsAnewWithConsent(coordinator, funding: funding, address: "bc1qtest")
        XCTAssertEqual(funding.signCalls, 3)
        XCTAssertEqual(funding.broadcastTransactions, [observableTx.serializedTx, newSignedTx.serializedTx, newSignedTx.serializedTx])
    }

    func testFirstAttemptRefusalOfTheNewBytesRestoresTheOldRecord() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        XCTAssertEqual(record?.serializedTx, "rawtx")
        XCTAssertFalse(coordinator.hasPendingBroadcast)
        var status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .none, "The new bytes did not go out, so the consent still stands")
        status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status.retrySignedTx?.serializedTx, "rawtx")
        status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .blocking, "Changing to another payment ended the consent, so changing back warns again")

        funding.broadcastError = nil
        let signatures = funding.signCalls
        try await send(coordinator)
        XCTAssertEqual(funding.signCalls, signatures)
        XCTAssertEqual(funding.broadcastTransactions.last, "rawtx")
    }

    func testRefusalOfTheNewBytesRestoresAWarningOldRecordAsItWas() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastErrors = [Failure.unknown, Failure.refused]
        await failSend(coordinator)
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(original?.retryWasRefused, true)
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.refused

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        await failSend(coordinator)

        XCTAssertEqual(funding.signCalls, 2)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        var status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .none, "The new bytes did not go out, so the consent still stands")

        coordinator.cancel()
        status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .blocking)
    }

    func testFirstAttemptConnectFailureRestoresTheOldRecordAndRetryKeepsTheNewBytes() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.connect

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")

        var record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        XCTAssertTrue(coordinator.hasPendingBroadcast)
        let oldStatus = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(oldStatus.retrySignedTx?.serializedTx, "rawtx")
        let rebroadcast = await coordinator.retainedRebroadcastTx(address: "bc1qother", sats: 42000)
        XCTAssertEqual(rebroadcast, newSignedTx)

        // A second connect failure still restores, and the Retry never signs.
        await failSend(coordinator, address: "bc1qother")
        record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)

        funding.broadcastError = nil
        try await send(coordinator, address: "bc1qother", satsPerVByte: 9)
        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastTransactions.last, newSignedTx.serializedTx)
        record = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(record)
    }

    func testRetryOfTheSamePaymentAfterAConnectFailureSendsTheNewBytesNotTheRestoredOnes() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.connect

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        await failSend(coordinator)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)

        funding.broadcastError = nil
        try await send(coordinator)

        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastTransactions.last, newSignedTx.serializedTx)
    }

    func testLeavingAfterAConnectFailureDropsTheNewBytesAndKeepsTheOldRecord() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        let original = try await service.record(walletId: "jade:wallet")
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.connect
        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")

        coordinator.cancel()

        XCTAssertFalse(coordinator.hasPendingBroadcast)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record, original)
        let rebroadcast = await coordinator.retainedRebroadcastTx(address: "bc1qother", sats: 42000)
        XCTAssertNil(rebroadcast)
        funding.broadcastError = nil
        await assertThrowsAsync {
            try await self.send(coordinator, address: "bc1qother")
        } _: { error in
            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
        }
        XCTAssertEqual(funding.signCalls, 2, "A further signature needs a new warning")
    }

    func testFailureOfADifferentPaymentRestoresAnObservedOldRecord() async throws {
        for failure in [Failure.refused, Failure.connect] {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let coordinator = try await failThenObserve(funding: funding, service: service)
            let original = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(original?.observed, true)
            funding.signedTx = newSignedTx
            funding.broadcastError = failure

            await failSend(coordinator, address: "bc1qother")

            XCTAssertEqual(funding.signCalls, 2)
            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertEqual(record, original)
            XCTAssertEqual(record?.serializedTx, observableTx.serializedTx)
            let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
            XCTAssertEqual(status, .blocking)
        }
    }

    func testRetryAfterAConnectFailureOverAnObservedRecordSendsTheNewBytes() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)
        funding.signedTx = newSignedTx
        funding.broadcastError = Failure.connect
        await failSend(coordinator, address: "bc1qother")

        funding.broadcastError = nil
        try await send(coordinator, address: "bc1qother")

        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastTransactions.last, newSignedTx.serializedTx)
    }

    func testFailedRestoreKeepsTheNewBytesAsTheRecord() async throws {
        for failure in [Failure.refused, Failure.connect] {
            for storeFailure in ["save", "load"] {
                let funding = MockHwFunding()
                let store = MockHwRetainedSendStore()
                let service = HwRetainedSendService(store: store)
                let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
                funding.broadcastError = Failure.unknown
                await failSend(coordinator)
                funding.signedTx = newSignedTx
                funding.broadcastError = failure
                let broadcast = AsyncGate()
                funding.broadcastGate = broadcast

                coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
                let payment = Task { try await self.send(coordinator, address: "bc1qother") }
                await waitUntil { funding.broadcastCalls == 2 }
                store.setFailures(load: storeFailure == "load", save: storeFailure == "save")
                broadcast.open()
                await assertThrowsAsync { try await payment.value }
                store.setFailures()

                XCTAssertTrue(store.deletedWalletIds.isEmpty)
                let record = try await service.record(walletId: "jade:wallet")
                XCTAssertEqual(record?.serializedTx, newSignedTx.serializedTx)
                XCTAssertEqual(record?.address, "bc1qother")
                let oldStatus = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
                XCTAssertEqual(oldStatus, .blocking)
                let rebroadcastTx = await coordinator.retainedRebroadcastTx(address: "bc1qother", sats: 42000)
                XCTAssertEqual(rebroadcastTx, newSignedTx, "No consent comes back, so a Retry refers to the new bytes")
            }
        }
    }

    func testNewBytesObservedDuringAFailedBroadcastCompleteAsSuccessWithNoRestore() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.signedTx = observableTx
        funding.broadcastError = Failure.refused
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        let payment = Task { try await self.send(coordinator, address: "bc1qother") }
        await waitUntil { funding.broadcastCalls == 2 }
        try await markObserved(service)
        broadcast.open()
        try await payment.value

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(record)
    }

    func testUnknownOutcomeOfTheNewBytesKeepsThemAsTheRecord() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.signedTx = newSignedTx

        coordinator.consentToNewSignature(address: "bc1qother", sats: 42000)
        await failSend(coordinator, address: "bc1qother")

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.serializedTx, newSignedTx.serializedTx)
        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status.retrySignedTx, newSignedTx)
    }

    func testDifferentPaymentOverAnUnobservedRecordStaysBlocked() async {
        let funding = MockHwFunding()
        funding.signedTx = observableTx
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)

        let status = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(status, .blocking)
        await assertThrowsAsync {
            try await self.send(coordinator, address: "bc1qother")
        } _: { error in
            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
        }
        XCTAssertEqual(funding.signCalls, 1)
    }

    func testNewCoordinatorKeepsTheObservedFlag() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        _ = try await failThenObserve(funding: funding, service: service)

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        _ = await reopened.retainedSendStatus(address: "bc1qtest", sats: 42000)

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.observed, true)
        XCTAssertEqual(record?.serializedTx, observableTx.serializedTx)
    }

    func testObservedRecordIsNotARetryForFundabilityGates() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = try await failThenObserve(funding: funding, service: service)

        let retrySats = await coordinator.retainedRetrySats(address: "bc1qtest")
        XCTAssertNil(retrySats)

        let fee = try await coordinator.preparePreview(
            manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 9
        )
        XCTAssertEqual(funding.estimateCalls.count, 1, "A genuine repeat composes at today's fee")
        XCTAssertEqual(fee, funding.funding.miningFeeSats)
    }

    func testSignScreenRebroadcastIsTheRecordOfTheSamePaymentOnly() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        _ = try await failThenObserve(funding: funding, service: service)

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        let same = await reopened.retainedRebroadcastTx(address: "bc1qtest", sats: 42000)
        let other = await reopened.retainedRebroadcastTx(address: "bc1qother", sats: 42000)

        XCTAssertEqual(same, observableTx)
        XCTAssertNil(other)
    }

    func testWalletRemovalReleasesAndTheNextAttemptSignsAnew() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        funding.broadcastError = Failure.unknown
        await failSend(makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service))
        funding.broadcastError = nil

        try await service.release(walletId: "jade:wallet")

        let reopened = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        try await send(reopened, address: "bc1qother")
        XCTAssertEqual(funding.signCalls, 2)
    }

    func testAnotherHardwareWalletIsUnaffected() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        funding.broadcastError = Failure.unknown
        await failSend(makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service))
        funding.broadcastError = nil

        let other = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        let status = await other.retainedSendStatus(address: "bc1qother", sats: 50000)
        XCTAssertEqual(status, .none)
        try await send(other, address: "bc1qother", sats: 50000)

        XCTAssertEqual(funding.signCalls, 2)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.address, "bc1qtest")
        let otherRecord = try await service.record(walletId: "trezor:wallet")
        XCTAssertNil(otherRecord)
    }

    func testOrdinaryBroadcastFailureNeverLocksNavigation() async {
        let errors: [Error] = [
            Failure.unknown, Failure.refused, Failure.connect, HwTransferError.broadcastUncertain, BroadcastError.TaskError(errorDetails: "task"),
        ]
        for error in errors {
            let funding = MockHwFunding()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
            funding.broadcastErrors = [Failure.connect, error, error]
            for _ in 0 ..< 3 {
                await failSend(coordinator)
                XCTAssertFalse(coordinator.isBroadcastUnresolved)
                XCTAssertTrue(coordinator.canLeave)
            }
        }
    }

    func testRetainWriteFailureAbortsBeforeDispatch() async {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        store.setFailures(save: true)
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: HwRetainedSendService(store: store)
        )

        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2
            )
        } _: { error in
            XCTAssertTrue(error is MockHwRetainedSendStore.StoreError, "\(error)")
        }

        XCTAssertEqual(funding.broadcastCalls, 0)
        XCTAssertFalse(coordinator.hasPendingBroadcast)
        XCTAssertTrue(coordinator.canLeave)
    }

    func testUnreadableRecordFailsClosedBeforeDeviceContact() async {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let store = MockHwRetainedSendStore()
        store.setFailures(load: true)
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: HwRetainedSendService(store: store)
        )

        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        await failSend(coordinator)

        XCTAssertEqual(status, .blocking)
        XCTAssertEqual(connecting.ensureCalls, 0)
        XCTAssertEqual(funding.signCalls, 0)
    }

    func testCorruptEntryBlocksOnlyItsOwnWalletWithoutDeviceContact() async throws {
        let corrupt = try storeCorruptRetainedSend()
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()

        let blocked = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: HwRetainedSendService())
        let blockedStatus = await blocked.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(blockedStatus, .blocking)

        let other = makeCoordinator(walletId: "trezor:wallet", funding: funding, connecting: connecting, retainedSends: HwRetainedSendService())
        let otherStatus = await other.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(otherStatus, .none)

        XCTAssertEqual(connecting.ensureCalls, 0)
        XCTAssertEqual(funding.signCalls, 0)
        XCTAssertEqual(try Keychain.load(key: .hwRetainedSend(walletId: "jade:wallet")), corrupt)
    }

    func testCorruptEntryFailsSigningClosedAndStaysInPlace() async throws {
        let corrupt = try storeCorruptRetainedSend()
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: HwRetainedSendService())

        await assertThrowsAsync {
            try await self.send(coordinator)
        } _: { error in
            guard case HwRetainedSendError.corruptStore = error else { return XCTFail("\(error)") }
        }

        XCTAssertEqual(connecting.ensureCalls, 0)
        XCTAssertEqual(funding.signCalls, 0)
        XCTAssertEqual(funding.broadcastCalls, 0)
        XCTAssertEqual(try Keychain.load(key: .hwRetainedSend(walletId: "jade:wallet")), corrupt)
    }

    func testConsentReplacesACorruptEntryOnlyAfterSigning() async throws {
        let corrupt = try storeCorruptRetainedSend()
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: HwRetainedSendService()
        )

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(status, .none)

        funding.signError = MockHwFunding.TestError()
        await failSend(coordinator)
        funding.signError = nil
        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(try Keychain.load(key: .hwRetainedSend(walletId: "jade:wallet")), corrupt, "Rejected on the device: nothing changes")
        coordinator.cancel()
        let warned = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(warned, .blocking)

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)

        XCTAssertEqual(funding.signCalls, 2)
        XCTAssertEqual(funding.broadcastCalls, 1)
        let record = try await HwRetainedSendService().record(walletId: "jade:wallet")
        XCTAssertEqual(record?.serializedTx, funding.signedTx.serializedTx)
    }

    func testNotSubmittedOverACorruptEntryKeepsTheNewBytesAsTheGuard() async throws {
        _ = try storeCorruptRetainedSend()
        let funding = MockHwFunding()
        let service = HwRetainedSendService()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)

        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        funding.beforeDispatchErrors = [MockHwFunding.TestError()]
        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2
            )
        }

        XCTAssertEqual(funding.broadcastCalls, 0)
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertEqual(record?.serializedTx, funding.signedTx.serializedTx)
    }

    func testReadFailureFailsClosedDespiteConsentAndRecoversOnItsOwn() async {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let store = MockHwRetainedSendStore()
        let coordinator = makeCoordinator(
            walletId: "jade:wallet", funding: funding, connecting: connecting, retainedSends: HwRetainedSendService(store: store)
        )
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil
        let connects = connecting.ensureCalls

        store.setFailures(load: true)
        coordinator.consentToNewSignature(address: "bc1qtest", sats: 42000)
        let unreadable = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(unreadable, .blocking)
        await failSend(coordinator)
        XCTAssertEqual(connecting.ensureCalls, connects)
        XCTAssertEqual(funding.signCalls, 1)
        XCTAssertEqual(funding.broadcastCalls, 1)
        XCTAssertTrue(store.deletedWalletIds.isEmpty)

        store.setFailures()
        let consented = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        XCTAssertEqual(consented, .none)
        coordinator.cancel()
        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        guard case .retry = status else { return XCTFail("\(status)") }
    }

    func testNotSubmittedFirstAttemptReleasesTheRecord() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)

        funding.beforeDispatchErrors = [MockHwFunding.TestError()]
        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2
            )
        }

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNil(record)
        XCTAssertFalse(coordinator.hasPendingBroadcast)
        XCTAssertEqual(funding.broadcastCalls, 0)
    }

    func testNotSubmittedRetryKeepsTheRecord() async throws {
        let funding = MockHwFunding()
        let service = HwRetainedSendService.inMemory()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)

        funding.beforeDispatchErrors = [MockHwFunding.TestError()]
        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2
            )
        }

        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNotNil(record)
        XCTAssertEqual(record?.retryWasRefused, false)
        XCTAssertTrue(coordinator.hasPendingBroadcast)
        XCTAssertEqual(funding.broadcastCalls, 1)
    }

    func testFailedReleaseBeforeDispatchKeepsTheAttemptWithoutLockingNavigation() async throws {
        let funding = MockHwFunding()
        let store = MockHwRetainedSendStore()
        let service = HwRetainedSendService(store: store)
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)

        funding.beforeDispatchErrors = [MockHwFunding.TestError()]
        store.setFailures(delete: true)
        await assertThrowsAsync {
            _ = try await coordinator.signAndBroadcast(
                manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2
            )
        }

        store.setFailures()
        let record = try await service.record(walletId: "jade:wallet")
        XCTAssertNotNil(record)
        XCTAssertTrue(coordinator.hasPendingBroadcast)
        XCTAssertFalse(coordinator.isBroadcastUnresolved)
        XCTAssertTrue(coordinator.canLeave)
    }

    func testOnlyAnOrdinaryRetryStatusCarriesTheRetainedBytes() async {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)

        let retry = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)
        let blocking = await coordinator.retainedSendStatus(address: "bc1qother", sats: 42000)
        XCTAssertEqual(retry.retrySignedTx, funding.signedTx)
        XCTAssertEqual(blocking, .blocking)
        XCTAssertNil(blocking.retrySignedTx)
    }

    func testNoWalletReportsNoRetainedSend() async {
        let coordinator = HwSendCoordinator(retainedSends: .inMemory())

        let status = await coordinator.retainedSendStatus(address: "bc1qtest", sats: 42000)

        XCTAssertEqual(status, .none)
    }

    func testKeptOrdinaryFailureThatIsNotConnectivitySurfacesAsUncertain() async throws {
        for firstError in [Failure.unknown, MockHwFunding.TestError()] as [Error] {
            let funding = MockHwFunding()
            let service = HwRetainedSendService.inMemory()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting(), retainedSends: service)
            funding.broadcastErrors = [firstError, firstError]

            for _ in 0 ..< 2 {
                await assertThrowsAsync {
                    _ = try await coordinator.signAndBroadcast(
                        manager: HwWalletManager(), address: "bc1qtest", sats: 42000, satsPerVByte: 2
                    )
                } _: { error in
                    XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
                }
            }

            let record = try await service.record(walletId: "jade:wallet")
            XCTAssertNotNil(record)
        }
    }

    func testOrdinaryRefusalAndConnectivityFailuresKeepTheirOwnErrors() async {
        let task = BroadcastError.TaskError(errorDetails: "task")
        let offline = BroadcastError.ElectrumError(errorDetails: "offline")
        let cases: [(first: Error, second: Error?)] = [
            (Failure.refused, nil), // First attempt refusal.
            (Failure.connect, nil), // First attempt connect failure.
            (task, nil), (offline, nil), // Kept, connectivity.
            (Failure.unknown, Failure.connect), // Retry connect failure.
            (Failure.unknown, task),
        ]
        for (first, second) in cases {
            let funding = MockHwFunding()
            let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
            funding.broadcastErrors = second.map { [first, $0] } ?? [first]
            if second != nil {
                await failSend(coordinator)
            }

            let expected = second ?? first
            await assertThrowsAsync {
                try await self.send(coordinator)
            } _: { error in
                XCTAssertEqual("\(error)", "\(expected)")
            }
        }
    }

    func testRecreatedCoordinatorCannotSignUntilCancelledOwnerFinishes() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let ownership = HardwarePaymentOwnership()
        let firstCoordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        let reopenedCoordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        let authorization = AsyncGate()
        var authorizationStarted = false
        let first = Task {
            try await ownership.withHardwarePaymentOwnership(walletId: "jade:wallet") {
                try await firstCoordinator.signAndBroadcast(
                    manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2,
                    beforeBroadcastAttempt: {
                        authorizationStarted = true
                        await authorization.wait()
                    }
                )
            }
        }
        await waitUntil { authorizationStarted }
        XCTAssertTrue(authorizationStarted)
        firstCoordinator.cancel()
        let sendFromReopenedSheet = {
            try await ownership.withHardwarePaymentOwnership(walletId: "jade:wallet") {
                try await reopenedCoordinator.signAndBroadcast(manager: manager, address: "bc1qtest", sats: 42000, satsPerVByte: 2)
            }
        }
        await assertThrowsAsync { _ = try await sendFromReopenedSheet() } _: { error in
            XCTAssertEqual(error as? HardwarePaymentInProgressError, HardwarePaymentInProgressError())
        }
        XCTAssertEqual(funding.signCalls, 1, "the recreated sheet must not sign while the old owner runs")
        XCTAssertEqual(funding.broadcastCalls, 0)
        let otherWallet = try await ownership.withHardwarePaymentOwnership(walletId: "jade:other-wallet") { true }
        XCTAssertTrue(otherWallet, "ownership is scoped to the original hardware wallet")
        authorization.open()
        await assertThrowsAsync { _ = try await first.value } _: { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        _ = try await sendFromReopenedSheet()
        XCTAssertEqual(funding.broadcastCalls, 1)
    }

    func testCancelledOrdinaryBroadcastStaysACancellation() async {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastError = CancellationError()

        await assertThrowsAsync {
            try await self.send(coordinator)
        } _: { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testPreviewOfADifferentPaymentKeepsAttemptedBytes() async throws {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil

        _ = try await coordinator.preparePreview(
            manager: HwWalletManager(), address: "bc1qother", sats: 50000, satsPerVByte: 9
        )

        XCTAssertTrue(coordinator.hasPendingBroadcast)
        await assertThrowsAsync { try await self.send(coordinator, address: "bc1qother", sats: 50000) } _: { error in
            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
        }
        try await send(coordinator)
        assertSingleSignature(funding, broadcasts: 2)
    }

    func testSwitchingWalletsAwayAndBackRebroadcastsOriginalBytes() async throws {
        let funding = MockHwFunding()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        funding.broadcastError = Failure.unknown
        await failSend(coordinator)
        funding.broadcastError = nil

        coordinator.selectWallet("trezor:wallet")
        try await send(coordinator, address: "bc1qother", sats: 50000)
        XCTAssertEqual(funding.signCalls, 2, "The other wallet must not inherit the retained bytes")
        coordinator.completeBroadcast()

        coordinator.selectWallet("jade:wallet")
        try await send(coordinator)

        XCTAssertEqual(funding.signCalls, 2, "The original wallet's durable record must survive the switch")
        XCTAssertEqual(funding.broadcastTransactions.count, 3)
    }

    // MARK: - Leaving the sign screen

    func testCoordinatorCanBeLeftWhileTheDeviceConnects() async throws {
        for walletId in ["jade:wallet", "trezor:wallet"] {
            let funding = MockHwFunding()
            let connecting = MockHwConnecting()
            let connect = AsyncGate()
            connecting.connectGate = connect
            let manager = HwWalletManager()
            let coordinator = makeCoordinator(walletId: walletId, funding: funding, connecting: connecting)

            let payment = Task { try await self.signAndBroadcast(coordinator, manager: manager) }
            await waitUntil { coordinator.isConnectingDevice }

            XCTAssertTrue(coordinator.isSigning, walletId)
            XCTAssertTrue(coordinator.isConnectingDevice, walletId)
            XCTAssertTrue(coordinator.canLeave, walletId)

            connect.open()
            _ = try await payment.value

            XCTAssertFalse(coordinator.isConnectingDevice, walletId)
            XCTAssertFalse(coordinator.isSigning, walletId)
            XCTAssertEqual(funding.broadcastCalls, 1, walletId)
        }
    }

    func testCoordinatorCannotBeLeftWhileTheDeviceSigns() async throws {
        let funding = MockHwFunding()
        let sign = AsyncGate()
        funding.signGate = sign
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())

        let payment = Task { try await self.signAndBroadcast(coordinator, manager: manager) }
        await waitUntil { funding.signCalls == 1 }

        XCTAssertTrue(coordinator.isSigning)
        XCTAssertFalse(coordinator.isConnectingDevice)
        XCTAssertFalse(coordinator.canLeave)

        sign.open()
        _ = try await payment.value
    }

    func testCoordinatorCannotBeLeftWhileABroadcastIsUnresolved() async throws {
        let funding = MockHwFunding()
        let broadcast = AsyncGate()
        funding.broadcastGate = broadcast
        let connecting = MockHwConnecting()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting)

        let payment = Task { try await self.signAndBroadcast(coordinator, manager: manager) }
        await waitUntil { funding.broadcastCalls == 1 }

        XCTAssertTrue(coordinator.isBroadcastUnresolved)
        XCTAssertFalse(coordinator.canLeave)

        coordinator.cancel()

        XCTAssertTrue(coordinator.isSigning, "a broadcast that may have gone out is not cancelled")
        XCTAssertTrue(connecting.staleDisconnects.isEmpty)

        broadcast.open()
        let result = try await payment.value

        XCTAssertEqual(result.txId, funding.broadcastTxId)
        XCTAssertFalse(coordinator.canLeave, "the outcome stays unresolved until the sheet records it")
        coordinator.completeBroadcast()
        XCTAssertTrue(coordinator.canLeave)
    }

    func testCancelWhileConnectingStopsBeforeSigningAndReleasesTheDevice() async throws {
        for walletId in ["jade:wallet", "trezor:wallet"] {
            let funding = MockHwFunding()
            let connecting = MockHwConnecting()
            let abandonedConnect = AsyncGate()
            connecting.connectGate = abandonedConnect
            let manager = HwWalletManager()
            let coordinator = makeCoordinator(walletId: walletId, funding: funding, connecting: connecting)

            let payment = Task { try await self.signAndBroadcast(coordinator, manager: manager) }
            await waitUntil { coordinator.isConnectingDevice }
            coordinator.cancel()

            XCTAssertEqual(connecting.staleDisconnects, [walletId], "leaving releases the device")
            XCTAssertFalse(coordinator.isSigning, walletId)
            XCTAssertFalse(coordinator.isConnectingDevice, walletId)
            XCTAssertTrue(coordinator.canLeave, walletId)
            await assertThrowsAsync {
                _ = try await payment.value
            } _: { error in
                XCTAssertTrue(error is CancellationError, "\(error)")
            }

            connecting.connectGate = nil
            abandonedConnect.open()
            await Task.yield()

            XCTAssertTrue(funding.composeCalls.isEmpty, walletId)
            XCTAssertEqual(funding.signCalls, 0, walletId)
            XCTAssertEqual(funding.broadcastCalls, 0, walletId)

            let result = try await signAndBroadcast(coordinator, manager: manager)

            XCTAssertEqual(result.txId, funding.broadcastTxId, walletId)
            XCTAssertEqual(funding.composeCalls.count, 1, walletId)
            XCTAssertEqual(funding.broadcastCalls, 1, walletId)
            XCTAssertEqual(connecting.staleDisconnects, [walletId], "the new attempt keeps its session")
        }
    }

    func testACancelledAttemptDoesNotResetANewerAttempt() async throws {
        let funding = MockHwFunding()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: MockHwConnecting())
        let preparations = JadeCallLog()
        let firstPreparation = AsyncGate()
        let secondPreparation = AsyncGate()

        let first = Task {
            try await self.signAndBroadcast(coordinator, manager: manager) { _ in
                preparations.record("first")
                await firstPreparation.wait()
            }
        }
        await waitUntil { preparations.contains("first") }
        coordinator.cancel()

        let second = Task {
            try await self.signAndBroadcast(coordinator, manager: manager) { _ in
                preparations.record("second")
                await secondPreparation.wait()
            }
        }
        await waitUntil { preparations.contains("second") }
        firstPreparation.open()
        await assertThrowsAsync {
            _ = try await first.value
        } _: { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        XCTAssertTrue(coordinator.isSigning, "the cancelled attempt must not end the newer one")
        XCTAssertFalse(coordinator.canLeave)
        XCTAssertEqual(funding.broadcastCalls, 0, "a cancelled attempt never broadcasts")

        secondPreparation.open()
        let result = try await second.value

        XCTAssertEqual(result.txId, funding.broadcastTxId)
        XCTAssertEqual(funding.broadcastCalls, 1)
        XCTAssertFalse(coordinator.isSigning)
    }

    func testCancelWithNothingInFlightKeepsTheSession() async throws {
        let funding = MockHwFunding()
        let connecting = MockHwConnecting()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: "jade:wallet", funding: funding, connecting: connecting)

        coordinator.cancel()

        XCTAssertTrue(connecting.staleDisconnects.isEmpty)

        _ = try await signAndBroadcast(coordinator, manager: manager)
        coordinator.completeBroadcast()
        coordinator.cancel()

        XCTAssertTrue(connecting.staleDisconnects.isEmpty, "a finished payment keeps its session")
    }

    func testCoordinatorCanBeLeftWhileTheDeviceReconnectsBeforeASignRetry() async {
        let walletId = "jade:wallet"
        let funding = MockHwFunding()
        funding.signErrors = [Bitkit.AppError(error: JadeError.DeviceDisconnected)]
        let sign = AsyncGate()
        funding.signGate = sign
        let connecting = MockHwConnecting()
        let manager = HwWalletManager()
        let coordinator = makeCoordinator(walletId: walletId, funding: funding, connecting: connecting)

        let payment = Task { try await self.signAndBroadcast(coordinator, manager: manager) }
        await waitUntil { funding.signCalls == 1 }
        let abandonedReconnect = AsyncGate()
        connecting.connectGate = abandonedReconnect
        sign.open()
        await waitUntil { coordinator.isConnectingDevice }

        XCTAssertTrue(coordinator.isSigning)
        XCTAssertTrue(coordinator.isConnectingDevice)
        XCTAssertTrue(coordinator.canLeave, "nothing is on the device to sign while it reconnects")

        coordinator.cancel()

        await assertThrowsAsync {
            _ = try await payment.value
        } _: { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(connecting.staleDisconnects, [walletId, walletId], "the failed sign and leaving each release the device")

        abandonedReconnect.open()
        await Task.yield()

        XCTAssertEqual(funding.signCalls, 1, "the abandoned reconnect never signs again")
        XCTAssertEqual(funding.broadcastCalls, 0)
    }

    func testConnectingIsReportedAroundEveryReconnect() async throws {
        let funding = MockHwFunding()
        funding.signErrors = [Bitkit.AppError(error: JadeError.DeviceDisconnected)]
        let connecting = MockHwConnecting()
        let signer = makeSigner(funding: funding, connecting: connecting)
        var reports: [Bool] = []

        _ = try await signer.prepareSignedPayment(
            walletId: "jade:wallet",
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            onConnectingDevice: { reports.append($0) }
        )

        XCTAssertEqual(connecting.ensureCalls, 2)
        XCTAssertEqual(reports, [true, false, true, false], "the reconnect before the sign retry is reported too")

        reports = []
        connecting.connectError = MockHwFunding.TestError()
        await assertThrowsAsync {
            _ = try await signer.prepareSignedPayment(
                walletId: "jade:wallet",
                address: "bc1qtest",
                sats: 42000,
                satsPerVByte: 2,
                onConnectingDevice: { reports.append($0) }
            )
        }

        XCTAssertEqual(reports, [true, false], "a failed reconnect still ends the report")
    }

    private func makeCoordinator(
        walletId: String,
        funding: MockHwFunding,
        connecting: MockHwConnecting,
        retainedSends: HwRetainedSendService = .inMemory(),
        signTimeout: Double = 5,
        broadcastTimeout: Double = 5
    ) -> HwSendCoordinator {
        HwSendCoordinator(
            walletId: walletId,
            signerFactory: { [self] _, address, satsPerVByte in
                makeSigner(
                    funding: funding,
                    connecting: connecting,
                    feeRate: satsPerVByte,
                    address: address,
                    timeouts: (compose: 5, sign: signTimeout, broadcast: broadcastTimeout)
                )
            },
            retainedSends: retainedSends
        )
    }

    private func signAndBroadcast(
        _ coordinator: HwSendCoordinator,
        manager: HwWalletManager,
        beforeFirstBroadcast: @escaping (HwFundingSignedTx) async throws -> Void = { _ in }
    ) async throws -> HwFundingBroadcastResult {
        try await coordinator.signAndBroadcast(
            manager: manager,
            address: "bc1qtest",
            sats: 42000,
            satsPerVByte: 2,
            beforeFirstBroadcast: beforeFirstBroadcast
        )
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - Availability

    func testAvailabilityUsesRealMaxSpendable() async throws {
        let funding = MockHwFunding()
        funding.account = HwFundingAccount(xpub: "zpubNS", addressType: .nativeSegwit, balanceSats: 1_000_000)
        funding.maxSpendable = 990_000
        let signer = makeSigner(funding: funding, connecting: MockHwConnecting(), feeRate: 2)

        let availability = try await signer.availability(walletId: "trezor:wallet")

        XCTAssertEqual(availability.balanceSats, 1_000_000)
        XCTAssertEqual(availability.available, 990_000, "available comes from the real sendMax estimate")
        XCTAssertEqual(funding.maxSpendableCalls.first?.satsPerVByte, 2)
        XCTAssertEqual(funding.maxSpendableCalls.first?.address, "bc1qtest")
    }

    func testAvailabilityClampsSpendableToBalance() async throws {
        let funding = MockHwFunding()
        funding.account = HwFundingAccount(xpub: "zpubNS", addressType: .nativeSegwit, balanceSats: 800_000)
        funding.maxSpendable = 990_000
        let signer = makeSigner(funding: funding, connecting: MockHwConnecting(), feeRate: 2)

        let availability = try await signer.availability(walletId: "trezor:wallet")

        XCTAssertEqual(availability.available, 800_000, "available is clamped to the device balance")
    }

    func testAvailabilityFallsBackToReserveWhenEstimateFails() async throws {
        let funding = MockHwFunding()
        funding.account = HwFundingAccount(xpub: "zpubNS", addressType: .nativeSegwit, balanceSats: 1_000_000)
        funding.maxSpendableError = MockHwFunding.TestError()
        let signer = makeSigner(funding: funding, connecting: MockHwConnecting(), feeRate: 2)

        let availability = try await signer.availability(walletId: "trezor:wallet")

        XCTAssertEqual(availability.available, 1_000_000 - 2 * 1200, "falls back to the reserve estimate")
    }

    func testAvailabilityFallsBackToReserveWhenAddressUnavailable() async throws {
        let funding = MockHwFunding()
        funding.account = HwFundingAccount(xpub: "zpubNS", addressType: .nativeSegwit, balanceSats: 1_000_000)
        let signer = makeSigner(funding: funding, connecting: MockHwConnecting(), feeRate: 2, address: nil)

        let availability = try await signer.availability(walletId: "trezor:wallet")

        XCTAssertTrue(funding.maxSpendableCalls.isEmpty, "no estimate without a destination address")
        XCTAssertEqual(availability.available, 1_000_000 - 2 * 1200)
    }

    // MARK: - Sign orchestration

    func testBroadcastTimeoutThrowsBroadcastUncertainWithoutClearingSession() async {
        let funding = MockHwFunding()
        funding.broadcastDelay = 0.4
        let connecting = MockHwConnecting()
        let signer = makeSigner(funding: funding, connecting: connecting, timeouts: (compose: 5, sign: 5, broadcast: 0.05))

        await assertThrowsAsync {
            _ = try await signer.broadcastSignedFunding(funding.signedTx)
        } _: { error in
            XCTAssertEqual(error as? HwTransferError, .broadcastUncertain)
        }
        XCTAssertEqual(funding.signCalls, 0, "retrying broadcast does not require signing")
        XCTAssertEqual(funding.broadcastCalls, 1)
        XCTAssertTrue(connecting.staleDisconnects.isEmpty, "a broadcast timeout must not tear down the device session")
    }

    func testRawBroadcastErrorPropagatesUnwrapped() async {
        let funding = MockHwFunding()
        funding.broadcastError = MockHwFunding.TestError()
        let connecting = MockHwConnecting()
        let signer = makeSigner(funding: funding, connecting: connecting)

        await assertThrowsAsync {
            _ = try await signer.broadcastSignedFunding(funding.signedTx)
        } _: { error in
            XCTAssertTrue(error is MockHwFunding.TestError, "a real broadcast error must propagate unwrapped")
            XCTAssertNil(error as? HwTransferError)
        }
        XCTAssertTrue(connecting.staleDisconnects.isEmpty)
    }

    func testAlreadyKnownBroadcastUsesCoreReturnedTransactionId() async throws {
        let funding = MockHwFunding()
        funding.broadcastTxId = "core-derived-txid"
        let signer = makeSigner(funding: funding, connecting: MockHwConnecting())
        let signed = HwFundingSignedTx(
            serializedTx: "rawtx",
            miningFeeSats: 141,
            feeRate: 1,
            totalSpent: 43186
        )

        let result = try await signer.broadcastSignedFunding(signed)

        XCTAssertEqual(result.txId, "core-derived-txid")
    }

    // MARK: - Vendor errors
}

/// Lets a test decide how the next loads behave, for what happens between the steps of settling a send.
private final class ScriptedLoadRetainedSendStore: HwRetainedSendStoring, @unchecked Sendable {
    enum LoadStep {
        case read
        case markObservedAfterReading
        case fail
    }

    private let lock = NSLock()
    private let base = MockHwRetainedSendStore()
    private var steps: [LoadStep] = []

    func script(_ steps: [LoadStep]) {
        lock.withLock { self.steps = steps }
    }

    func load(walletId: String) throws -> HwRetainedSend? {
        let step: LoadStep = lock.withLock { steps.isEmpty ? .read : steps.removeFirst() }
        let send = try base.load(walletId: walletId)
        switch step {
        case .read:
            return send
        case .markObservedAfterReading:
            if var observed = send {
                observed.observed = true
                try base.save(observed)
            }
            return send
        case .fail:
            throw MockHwRetainedSendStore.StoreError()
        }
    }

    func save(_ send: HwRetainedSend) throws {
        try base.save(send)
    }

    func delete(walletId: String) throws {
        try base.delete(walletId: walletId)
    }
}

/// Async variant of `XCTAssertThrowsError` using a plain (non-autoclosure) operation closure, so the
/// call site reads `await assertThrowsAsync { try await … }` without effect-hoisting ambiguity.
func assertThrowsAsync(
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> Void,
    _ errorHandler: (Error) -> Void = { _ in }
) async {
    do {
        try await operation()
        XCTFail(message.isEmpty ? "Expected error but none thrown" : message, file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
