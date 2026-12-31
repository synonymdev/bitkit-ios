@testable import Bitkit
import LDKNode
import XCTest

@MainActor
final class WalletViewModelSendTests: XCTestCase {
    private struct FeeFetchError: Error {}

    func testFeeRateDoesNotApplyToAnExpiredSendContext() async throws {
        snapshotAppDefaultsDomain()
        FeeEstimatesManager().devOverrideFeeEstimates = true
        let wallet = WalletViewModel()

        do {
            try await wallet.setFeeRate(speed: .normal, isCurrentSend: { false })
            XCTFail("Expected the expired send preparation to be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        XCTAssertFalse(wallet.feeRateLoadFailed)
    }

    func testFeeRateFromAnEarlierChoiceOfTheSameSpeedIsDropped() async throws {
        snapshotAppDefaultsDomain()
        FeeEstimatesManager().devOverrideFeeEstimates = true
        let wallet = WalletViewModel()

        // Fast is picked while fees load, the send is reset for another contact, and Fast is picked again.
        let first = wallet.beginFeeRateChoice(.fast)
        wallet.resetSendState(speed: .normal)
        XCTAssertFalse(wallet.isCurrentFeeRateChoice(first, speed: .fast))
        let second = wallet.beginFeeRateChoice(.fast)

        // The selected speed alone cannot tell the two choices apart.
        XCTAssertEqual(wallet.selectedSpeed, .fast)
        do {
            try await wallet.setFeeRate(speed: .fast) { wallet.isCurrentFeeRateChoice(first, speed: .fast) }
            XCTFail("Expected the earlier choice to be dropped")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)

        try await wallet.setFeeRate(speed: .fast) { wallet.isCurrentFeeRateChoice(second, speed: .fast) }
        wallet.keepFeeRateChoice(second, speed: .fast)
        XCTAssertNotNil(wallet.selectedFeeRateSatsPerVByte)

        // Picking the same speed again on the same payment replaces the choice too.
        let third = wallet.beginFeeRateChoice(.fast)
        XCTAssertFalse(wallet.isCurrentFeeRateChoice(second, speed: .fast))
        XCTAssertTrue(wallet.isCurrentFeeRateChoice(third, speed: .fast))

        // A choice whose rate cannot be read takes back its speed and that of one still waiting, to the rate that stands.
        let waiting = wallet.beginFeeRateChoice(.slow)
        let failed = wallet.beginFeeRateChoice(.normal)
        wallet.dropFeeRateChoice(waiting, speed: .slow)
        XCTAssertEqual(wallet.selectedSpeed, .normal, "A later choice stands")
        wallet.dropFeeRateChoice(failed, speed: .normal)
        XCTAssertEqual(wallet.selectedSpeed, .fast)

        // A speed set without a choice is the one the next failed choice goes back to.
        _ = wallet.beginFeeRateChoice(.slow)
        wallet.selectedSpeed = .instant
        let afterInstant = wallet.beginFeeRateChoice(.normal)
        wallet.dropFeeRateChoice(afterInstant, speed: .normal)
        XCTAssertEqual(wallet.selectedSpeed, .instant)
    }

    /// A load nobody picked, such as the sheet's own, can write the rate while a pick still waits for it.
    func testARateLoadedWhileAPickWaitsLeavesThePickToBeTakenBack() async throws {
        snapshotAppDefaultsDomain()
        FeeEstimatesManager().devOverrideFeeEstimates = true
        let wallet = WalletViewModel()
        wallet.resetSendState(speed: .normal)

        // The same speed as before keeps the rate
        let same = wallet.beginFeeRateChoice(.normal)
        try await wallet.setFeeRate(speed: .normal)
        wallet.dropPendingFeeRateChoice()
        XCTAssertFalse(wallet.isCurrentFeeRateChoice(same, speed: .normal))
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 7)

        // Another speed's rate goes with its pick
        wallet.selectedFeeRateSatsPerVByte = nil
        _ = wallet.beginFeeRateChoice(.fast)
        try await wallet.setFeeRate(speed: .fast)
        wallet.dropPendingFeeRateChoice()
        XCTAssertEqual(wallet.selectedSpeed, .normal)
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)

        // A pick whose own rate came is kept
        let kept = wallet.beginFeeRateChoice(.slow)
        try await wallet.setFeeRate(speed: .slow) { wallet.isCurrentFeeRateChoice(kept, speed: .slow) }
        wallet.keepFeeRateChoice(kept, speed: .slow)
        wallet.dropPendingFeeRateChoice()
        XCTAssertEqual(wallet.selectedSpeed, .slow)
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 3)
    }

    func testFeeRateChoiceEndsWhenTheSpeedIsSetWithoutAChoice() async throws {
        snapshotAppDefaultsDomain()
        FeeEstimatesManager().devOverrideFeeEstimates = true
        let wallet = WalletViewModel()

        // Fast is picked while fees load, then the reopened picker selects the Lightning default without a choice.
        let choice = wallet.beginFeeRateChoice(.fast)
        XCTAssertTrue(wallet.isCurrentFeeRateChoice(choice, speed: .fast))
        wallet.selectedSpeed = .instant
        XCTAssertFalse(wallet.isCurrentFeeRateChoice(choice, speed: .fast))

        do {
            try await wallet.setFeeRate(speed: .fast) { wallet.isCurrentFeeRateChoice(choice, speed: .fast) }
            XCTFail("Expected the ended choice to be dropped")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        XCTAssertEqual(wallet.selectedSpeed, .instant)
    }

    /// Fee and Speed selects the instant speed for Spending, also when it is left without a pick, and the rate of the speed
    /// before it stays.
    func testASourceThatPaysOnchainPickedOnAmountTakesTheDefaultSpeedAndItsRate() async {
        snapshotAppDefaultsDomain()
        FeeEstimatesManager().devOverrideFeeEstimates = true
        SettingsViewModel.shared.defaultTransactionSpeed = .normal
        for source in [SendFundingSource.savings, .hardware(walletId: "trezor")] {
            let (app, wallet) = (AppViewModel(), WalletViewModel())
            app.selectedWalletToPayFrom = .lightning
            wallet.selectedSpeed = .instant
            wallet.selectedFeeRateSatsPerVByte = 10

            SendAmountView.selectWallet(of: source, app: app, wallet: wallet)

            XCTAssertEqual(wallet.selectedSpeed, .normal, "\(source)")
            await eventually("the rate of the default speed is there: \(source)") { wallet.selectedFeeRateSatsPerVByte == 7 }
        }
    }

    func testUtxoSelectionDoesNotOverwriteAnExpiredSendAfterAwait() async throws {
        for isMax in [false, true] {
            let wallet = WalletViewModel()
            wallet.sendAmountSats = isMax ? 99819 : 10000
            wallet.selectedFeeRateSatsPerVByte = 1
            wallet.isMaxAmountSend = isMax
            let original = SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 60000)
            let replacement = SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "b", count: 64), vout: 0), valueSats: 40000)
            wallet.selectedUtxos = [original]
            var isCurrent = true
            var crossedSelection = false
            let finishSelection = {
                await Task.yield()
                crossedSelection = true
                isCurrent = false
                return [replacement]
            }
            do {
                try await wallet.setUtxoSelection(
                    coinSelectionAlgorythm: .branchAndBound, isCurrentSend: { isCurrent },
                    listSpendable: {
                        XCTAssertTrue(isMax)
                        return await finishSelection()
                    },
                    selectForAmount: { _, _, _ in
                        XCTAssertFalse(isMax)
                        return await finishSelection()
                    }
                )
                XCTFail("An expired send must not apply the selection after its await")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertTrue(crossedSelection)
            XCTAssertEqual(wallet.selectedUtxos, [original])
        }
    }

    func testRestoringTheScannedAmountClearsCoinsChosenForAnEditedAmount() {
        let wallet = WalletViewModel()
        let utxo = SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 20000)

        wallet.sendAmountSats = 10000
        wallet.selectedUtxos = [utxo]
        wallet.isMaxAmountSend = true
        wallet.restoreScannedSendAmount(50000)
        XCTAssertEqual(wallet.sendAmountSats, 50000)
        XCTAssertNil(wallet.selectedUtxos)
        XCTAssertFalse(wallet.isMaxAmountSend)

        wallet.selectedUtxos = [utxo]
        wallet.restoreScannedSendAmount(50000)
        XCTAssertEqual(wallet.selectedUtxos?.map(\.valueSats), [20000])
    }

    func testSoftwareMaxUsesSpendableOutputsInsteadOfFixedAmountSelection() async throws {
        let wallet = WalletViewModel()
        wallet.sendAmountSats = 99819
        wallet.selectedFeeRateSatsPerVByte = 1
        wallet.isMaxAmountSend = true
        let coins = [60000, 40000].enumerated().map { index, value in
            SpendableUtxo(outpoint: OutPoint(txid: String(repeating: index == 0 ? "a" : "b", count: 64), vout: 0), valueSats: UInt64(value))
        }
        var fixedSelections = 0
        var listCalls = 0
        do {
            try await wallet.setUtxoSelection(
                coinSelectionAlgorythm: .branchAndBound,
                listSpendable: { listCalls += 1; return coins },
                selectForAmount: { amount, rate, _ in
                    fixedSelections += 1
                    XCTAssertEqual(amount, 99819)
                    XCTAssertEqual(rate, 1)
                    throw FeeFetchError()
                }
            )
        } catch {
            XCTFail("Max must use the drain inputs without fixed-payment selection: \(error)")
        }
        XCTAssertEqual(wallet.selectedUtxos, coins)
        XCTAssertEqual(fixedSelections, 0)
        XCTAssertEqual(listCalls, 1)
        wallet.isMaxAmountSend = false
        wallet.sendAmountSats = 10000
        try await wallet.setUtxoSelection(
            coinSelectionAlgorythm: .branchAndBound,
            listSpendable: { XCTFail("Fixed payment must retain its selected algorithm"); return coins },
            selectForAmount: { amount, rate, _ in
                fixedSelections += 1
                XCTAssertEqual(amount, 10000)
                XCTAssertEqual(rate, 1)
                return [coins[0]]
            }
        )
        XCTAssertEqual(wallet.selectedUtxos, [coins[0]])
        XCTAssertEqual(fixedSelections, 1)
    }

    func testCoinsPickedBeforeThisRunsSyncAreMarkedUntilPickedAgain() async throws {
        let wallet = WalletViewModel()
        wallet.sendAmountSats = 10000
        wallet.selectedFeeRateSatsPerVByte = 1
        let coin = SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 60000)
        let select: (UInt64, UInt32, CoinSelectionAlgorithm) async throws -> [SpendableUtxo] = { _, _, _ in [coin] }

        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound, selectForAmount: select)
        XCTAssertTrue(wallet.selectionPredatesSync)

        wallet.hasSyncedOnchainSinceStart = true
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound, selectForAmount: select)
        XCTAssertFalse(wallet.selectionPredatesSync)

        wallet.hasSyncedOnchainSinceStart = false
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound, selectForAmount: select)
        // A manual pick or a cleared selection is no longer the stored-coins pick
        wallet.selectedUtxos = [coin]
        XCTAssertFalse(wallet.selectionPredatesSync)
    }

    func testCoinsPickedWhileThisRunsSyncLandsStillPredateIt() async throws {
        let wallet = WalletViewModel()
        wallet.sendAmountSats = 10000
        wallet.selectedFeeRateSatsPerVByte = 1
        let coin = SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 60000)

        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound, selectForAmount: { _, _, _ in
            // The sync lands while the stored coins are being picked, so it did not see them
            wallet.hasSyncedOnchainSinceStart = true
            return [coin]
        })

        XCTAssertTrue(wallet.selectionPredatesSync, "Coins picked before the sync landed would never be picked again")
    }

    func testFeeRateLoadRetriesAFailedFetchAndRecovers() async throws {
        let wallet = WalletViewModel()
        var attempts = 0

        try await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .milliseconds(1), fetch: { _ in
            attempts += 1
            if attempts == 1 {
                throw FeeFetchError()
            }
        })

        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(wallet.feeRateLoadFailed)
    }

    func testFeeRateLoadGivesUpAndFlagsTheFailureSoTheSwipeCanOfferARetry() async {
        let wallet = WalletViewModel()
        var attempts = 0

        do {
            try await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .milliseconds(1), fetch: { _ in
                attempts += 1
                throw FeeFetchError()
            })
            XCTFail("Expected the fee rate load to fail")
        } catch {
            XCTAssertTrue(error is FeeFetchError)
        }

        XCTAssertEqual(attempts, WalletViewModel.feeRateLoadAttempts)
        XCTAssertTrue(wallet.feeRateLoadFailed)
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)

        wallet.resetSendState(speed: .normal)
        XCTAssertFalse(wallet.feeRateLoadFailed)
    }

    func testAReplacedFeeRateLoadLeavesTheNewSendsFailureFlag() async {
        let wallet = WalletViewModel()
        var isCurrent = true
        _ = try? await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .milliseconds(1), isCurrentSend: { isCurrent }, fetch: { _ in
            isCurrent = false // the payer went Back and opened another send meanwhile
            throw FeeFetchError()
        })
        XCTAssertFalse(wallet.feeRateLoadFailed)
    }

    func testFeeRateLoadRetryClearsAPreviousFailureBeforeFetching() async throws {
        let wallet = WalletViewModel()
        _ = try? await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .milliseconds(1), fetch: { _ in throw FeeFetchError() })
        XCTAssertTrue(wallet.feeRateLoadFailed)

        var flagWhileFetching: Bool?
        try await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .milliseconds(1), fetch: { _ in
            flagWhileFetching = wallet.feeRateLoadFailed
        })

        XCTAssertEqual(flagWhileFetching, false)
        XCTAssertFalse(wallet.feeRateLoadFailed)
    }

    func testFeeRateLoadDoesNotFlagCancellationAsAFailure() async {
        let wallet = WalletViewModel()
        var attempts = 0

        do {
            try await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .milliseconds(1), fetch: { _ in
                attempts += 1
                throw CancellationError()
            })
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(wallet.feeRateLoadFailed)
    }

    func testWaitForLightningPaymentTimeoutUnwindsWithoutEvent() async {
        let wallet = WalletViewModel()
        let unwound = expectation(description: "wait unwound after timeout")
        var timedOutHash: String?

        Task { @MainActor in
            do {
                _ = try await wallet.waitForLightningPayment(hash: "unwatched-hash", timeoutSeconds: 0.05) { hash in
                    timedOutHash = hash
                }
                XCTFail("Expected PaymentTimeoutError")
            } catch is Bitkit.PaymentTimeoutError {
                unwound.fulfill()
            } catch {
                XCTFail("Expected PaymentTimeoutError, got \(type(of: error)): \(error)")
            }
        }

        await fulfillment(of: [unwound], timeout: 2)
        XCTAssertEqual(timedOutHash, "unwatched-hash")
    }

    /// The end can come while the main thread is busy as the time runs out.
    func testAPaymentThatEndedAsItsTimeRanOutOpensNoPendingScreen() async throws {
        let wallet = WalletViewModel()
        let hash = "ended-hash"
        var pending: [String] = []
        // Its own time limit never ends it here.
        let wait = Task { try await wallet.waitForLightningPayment(hash: hash, timeoutSeconds: 3600) }
        await eventually("the wait began") { !wallet.watchSendContinuations.isEmpty }
        let id = try XCTUnwrap(wallet.watchSendContinuations.keys.first)

        wallet.notifyEventHandlers(.paymentFailed(paymentId: hash, paymentHash: hash, reason: .retriesExhausted))
        wallet.timeOutWatchSend(id: id, hash: hash) { pending.append($0) }

        do {
            _ = try await wait.value
            XCTFail("Expected the payment's failure")
        } catch {
            XCTAssertFalse(error is Bitkit.PaymentTimeoutError, "\(error)")
        }
        XCTAssertEqual(pending, [])
    }

    func testWaitForLightningPaymentUnwindsOnCancel() async {
        let wallet = WalletViewModel()
        let unwound = expectation(description: "wait unwound after cancel")

        let waitTask = Task { @MainActor in
            do {
                _ = try await wallet.waitForLightningPayment(hash: "unwatched-hash", timeoutSeconds: 60)
                XCTFail("Expected cancellation")
            } catch {
                unwound.fulfill()
            }
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        waitTask.cancel()
        await fulfillment(of: [unwound], timeout: 2)
    }
}
