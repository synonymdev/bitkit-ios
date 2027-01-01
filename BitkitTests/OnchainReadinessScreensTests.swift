@testable import Bitkit
import SwiftUI
import XCTest

/// The rules of the screens that read `OnchainReadiness`.
@MainActor
final class OnchainReadinessScreensTests: XCTestCase {
    func testAViewIsFreshOnlyAfterASyncOfThisRunThatWasNotFollowedByAFailedOne() {
        var readiness = OnchainReadiness.ready
        XCTAssertFalse(readiness.isViewFresh, "no sync yet")
        readiness.lastSyncAt = Date()
        XCTAssertTrue(readiness.isViewFresh)
        readiness.lastSyncFailed = true
        XCTAssertFalse(readiness.isViewFresh)
        readiness.lastSyncFailed = false
        readiness.state = .catchingUp
        XCTAssertFalse(readiness.isViewFresh)
        readiness.state = .ready
        readiness.isOpen = false
        XCTAssertFalse(readiness.isViewFresh)
    }

    func testAViewIsCompleteOnlyWhenNothingIsOwed() {
        var fresh = OnchainReadiness.ready
        XCTAssertFalse(fresh.isViewComplete, "no sync yet")
        fresh.lastSyncAt = Date()
        XCTAssertTrue(fresh.isViewComplete)
        for owed in [\OnchainReadiness.scanOwed, \.importOwed, \.syncOwed, \.scanRunning, \.lastSyncFailed] {
            var readiness = fresh
            readiness[keyPath: owed] = true
            XCTAssertFalse(readiness.isViewComplete, "\(owed)")
        }
    }

    private func drawn(
        _ address: String = "address", tab: ReceiveQr.ReceiveTab = .savings, isShown: Bool = true, isCovered: Bool = false, isActive: Bool = true,
        showsRequest: Bool = true, isWaiting: Bool = false
    ) -> String? {
        ReceiveQr.drawnOnchainAddress(
            address, tab: tab, isShown: isShown, isCovered: isCovered, isActive: isActive, showsRequest: showsRequest, isWaiting: isWaiting
        )
    }

    func testOnlyAnAddressOnTheScreenHoldsTheScanBackAndIsWatched() {
        XCTAssertEqual(drawn(), "address")
        XCTAssertEqual(drawn(tab: .unified), "address")
        for tab in [ReceiveQr.ReceiveTab.spending, .hardware, .usdt] {
            XCTAssertNil(drawn(tab: tab))
        }
        XCTAssertNil(drawn(""))
        XCTAssertNil(drawn(isShown: false))
        XCTAssertNil(drawn(isCovered: true))
        XCTAssertNil(drawn(isActive: false))
        XCTAssertNil(drawn(showsRequest: false))
        XCTAssertNil(drawn(isWaiting: true), "a screen that waits for the scan must not hold it back")
    }

    func testTheEndOfAScanOrAnImportAsksForTheAddressAgain() {
        let owed = OnchainReadiness(state: .ready, scanOwed: true, scanRunning: true, importOwed: true)
        var current = owed
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: owed, to: current))
        current.lastSyncAt = Date()
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: owed, to: current))
        current.importOwed = false
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: owed, to: current))
        current = owed
        current.scanOwed = false
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: owed, to: current))
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: current, to: owed))
        current = owed
        current.isOpen = true
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: owed, to: current))
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: current, to: owed))
        // A sync that only an index owed
        var synced = OnchainReadiness.ready
        synced.syncOwed = true
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: synced, to: .ready))
        // The index of a backup that is decided at a later sync, when nothing else changes
        var undecided = OnchainReadiness.ready
        undecided.isAddressUndecided = true
        XCTAssertEqual(undecided.addressWait(), .loading)
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: undecided, to: .ready))
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: .ready, to: undecided))
        // A restored wallet hands out addresses once it is complete, while its scan is still owed
        let catchingUp = OnchainReadiness(state: .catchingUp, scanOwed: true)
        var complete = catchingUp
        complete.state = .ready
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: catchingUp, to: complete))
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: complete, to: catchingUp))
    }

    func testARefusedRetryNeverSaysThatNothingWasSent() {
        let scanning = OnchainReadiness(state: .ready, scanOwed: true, scanRunning: true)
        let refused = OnchainSendAttemptError.preDispatch(OnchainSendCandidateUnavailable())
        XCTAssertEqual(SendPendingScreen.retryRefusalText(refused, readiness: .ready), t("wallet__send_retry_not_sent"))
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(refused, readiness: scanning),
            t("wallet__send_retry_not_sent") + "\n\n" + t("wallet__onchain_keep_open")
        )
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(OnchainSendAttemptError.retryConstruction, readiness: scanning),
            t("wallet__onchain_retry_construction") + "\n\n" + t("wallet__onchain_keep_open")
        )
        // As before
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(OnchainSendAttemptError.retryConstruction, readiness: .ready), t("wallet__onchain_retry_construction")
        )
        XCTAssertEqual(SendPendingScreen.retryRefusalText(OnchainError(.connection), readiness: .ready), t("wallet__onchain_retry_unavailable"))
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(OnchainSendAttemptError.retryFeeTooLow(minSatsPerVByte: 13), readiness: .ready),
            t("wallet__send_retry_fee_minimum", variables: ["rate": "13"])
        )
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(OnchainSendAttemptError.retryRefused(reason: "missingInputs"), readiness: .ready),
            t("wallet__send_again_refused")
        )
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(OnchainSendAttemptError.preDispatch(OnchainError(.coinsSpent)), readiness: .ready),
            t("wallet__send_again_coins_spent")
        )
        let catchingUp = OnchainReadiness(state: .catchingUp)
        XCTAssertEqual(SendPendingScreen.retryRefusalText(refused, readiness: catchingUp), catchingUp.sendRefusal)
    }

    func testOnlyAPaymentFromTheAppsOwnSavingsWaitsForThem() {
        func spends(_ type: WalletType = .onchain, hardware: Bool = false, usdt: Bool = false, routed: Bool = false) -> Bool {
            SendConfirmationView.spendsSavings(walletType: type, isHardwarePayment: hardware, usesUsdt: usdt, isRouted: routed)
        }
        XCTAssertTrue(spends())
        XCTAssertFalse(spends(.lightning))
        XCTAssertFalse(spends(hardware: true))
        XCTAssertFalse(spends(usdt: true))
        XCTAssertFalse(spends(routed: true))
    }

    func testConfirmHoldsTheSwipeAndSaysWhyUntilSavingsCanSend() {
        func waits(_ state: OnchainReadiness.State, spendsSavings: Bool = true) -> [Bool] {
            [
                SendConfirmationView.awaitsSavings(spendsSavings: spendsSavings, state: state),
                SendConfirmationView.showsSavingsWait(spendsSavings: spendsSavings, state: state),
            ]
        }
        XCTAssertEqual(waits(.catchingUp), [true, true])
        XCTAssertEqual(waits(.opening), [true, false], "no screen says anything in that moment")
        XCTAssertEqual(waits(.ready), [false, false], "also during the usual fee calculation")
        XCTAssertEqual(waits(.unavailable(.storage)), [false, false], "the swipe says it")
        XCTAssertEqual(waits(.catchingUp, spendsSavings: false), [false, false])
        XCTAssertEqual(waits(.opening, spendsSavings: false), [false, false])
        for isAwaitingSavings in [true, false] {
            XCTAssertEqual(SendConfirmationView.isSwipeDisabled(
                walletType: .onchain, isHardwarePayment: false, isHardwareConfirmationUnavailable: false, feeRate: 2,
                isAwaitingSavings: isAwaitingSavings
            ), isAwaitingSavings)
        }
    }

    /// A spinner undoes the dimming, see `SwipeButton`.
    func testTheSwipeIsDimmedFromTheFirstFrameWhileSavingsCannotSend() {
        func isLoading(_ state: OnchainReadiness.State, spendsSavings: Bool = true, rateMissing: Bool = false, preparing: Bool = false) -> Bool {
            SendConfirmationView.isSwipeLoading(
                hasStartedAutomaticPayment: false, isFeeRateMissing: rateMissing, feeRateLoadFailed: false, isPreparingWallet: preparing,
                isAwaitingSavings: SendConfirmationView.awaitsSavings(spendsSavings: spendsSavings, state: state)
            )
        }
        for state in [OnchainReadiness.State.opening, .catchingUp] {
            XCTAssertFalse(isLoading(state, rateMissing: true), "the fee rate still loads")
            XCTAssertFalse(isLoading(state, preparing: true), "just switched to savings")
            XCTAssertTrue(isLoading(state, spendsSavings: false, preparing: true))
        }
        // Savings that are ready are not dimmed meanwhile
        XCTAssertTrue(isLoading(.ready, rateMissing: true))
        XCTAssertTrue(isLoading(.ready, preparing: true))
        XCTAssertFalse(isLoading(.ready))
        // What was swiped keeps its spinner
        XCTAssertTrue(SendConfirmationView.isSwipeLoading(
            hasStartedAutomaticPayment: false, isFeeRateMissing: false, feeRateLoadFailed: false, isSubmittingPayment: true, isAwaitingSavings: true
        ))
    }

    func testTheSwipeOfReadySavingsIsNeverDimmedWhileThePaymentIsPrepared() {
        /// As `SwipeButton` decides it
        func isDimmed(_ state: OnchainReadiness.State, feeRate: UInt32?, isPreparing: Bool) -> Bool {
            let isAwaitingSavings = SendConfirmationView.awaitsSavings(spendsSavings: true, state: state)
            let isDisabled = SendConfirmationView.isSwipeDisabled(
                walletType: .onchain, isHardwarePayment: false, isHardwareConfirmationUnavailable: false, feeRate: feeRate,
                isPreparingOnchainSend: isPreparing, isAwaitingSavings: isAwaitingSavings
            )
            let isLoading = SendConfirmationView.isSwipeLoading(
                hasStartedAutomaticPayment: false, isFeeRateMissing: feeRate == nil, feeRateLoadFailed: false,
                isPreparingOnchainSend: isPreparing, isAwaitingSavings: isAwaitingSavings
            )
            return isDisabled && !isLoading
        }
        // The rate loads, the coins are picked and the fee is calculated, the fee is known
        let steps: [(feeRate: UInt32?, isPreparing: Bool)] = [(nil, false), (2, true), (2, false)]
        for step in steps {
            XCTAssertFalse(isDimmed(.ready, feeRate: step.feeRate, isPreparing: step.isPreparing), "\(step)")
            XCTAssertTrue(isDimmed(.catchingUp, feeRate: step.feeRate, isPreparing: step.isPreparing), "\(step)")
        }
    }

    func testTheShortNoteHasTheFirstParagraphOnly() {
        XCTAssertEqual(OnchainReadiness(state: .catchingUp).shortRefusal, t("wallet__onchain_catching_up"))
        XCTAssertNil(OnchainReadiness.ready.shortRefusal)
        XCTAssertNil(OnchainReadiness().shortRefusal)
        let unavailable = OnchainReadiness(state: .unavailable(.storage))
        XCTAssertEqual(unavailable.shortRefusal, unavailable.shownRefusal)
    }

    /// 343 points is the width of the text on the smallest iPhone.
    func testTheNoteOfConfirmNeverTakesMoreThanTheRoomLeft() {
        let source = OnchainReadinessSource.shared
        let before = source.current
        defer { source.current = before }
        source.current = OnchainReadiness(state: .catchingUp)
        func height(_ view: some View, in room: CGFloat = 10000) -> CGFloat {
            UIHostingController(rootView: view.frame(width: 343)).sizeThatFits(in: CGSize(width: 343, height: room)).height
        }
        let whole = height(SavingsNotReadyNote())
        let short = height(SavingsNotReadyNote(isShort: true))
        XCTAssertGreaterThan(short, 0)
        XCTAssertGreaterThan(whole, short)
        XCTAssertEqual(height(FittingSavingsNotReadyNote(), in: whole + 17), whole + 16, accuracy: 1)
        XCTAssertEqual(height(FittingSavingsNotReadyNote(), in: whole + 10), short + 16, accuracy: 1, "the first paragraph")
        XCTAssertEqual(height(FittingSavingsNotReadyNote(), in: short + 10), 0, accuracy: 1, "nothing")
        source.current = .ready
        XCTAssertEqual(height(SavingsNotReadyNote()), 0, accuracy: 1, "it goes by itself")
    }

    func testTheMaximumIsCalculatedAgainWhenSavingsAreReady() {
        var maximum = SavingsMaximum()
        XCTAssertFalse(maximum.refusalChanged(isRefused: false), "the screen opened with savings ready")
        XCTAssertEqual(maximum.available(balanceSats: 1000), 1000)
        maximum.calculated(900)
        XCTAssertEqual(maximum.available(balanceSats: 1000), 900)

        XCTAssertFalse(maximum.refusalChanged(isRefused: true))
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0)
        maximum.calculated(900)
        XCTAssertTrue(maximum.refusalChanged(isRefused: false))
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0, "neither the old maximum nor the balance without the fee")
        maximum.calculated(nil)
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0)
        maximum.calculated(4900)
        XCTAssertEqual(maximum.available(balanceSats: 5000), 4900)
        XCTAssertFalse(maximum.refusalChanged(isRefused: false))
    }

    /// Too many coins for one transaction say nothing of a payment that needs a few of them.
    func testAMaximumWithoutAPriceTurnsOnlyTheMaximumOff() {
        var send = SavingsMaximum()
        _ = send.refusalChanged(isRefused: true)
        send.failed()
        XCTAssertEqual(send.available(balanceSats: 5000), 0, "savings are still refused")
        XCTAssertFalse(send.hasFailed)
        _ = send.refusalChanged(isRefused: false)
        send.failed()
        XCTAssertTrue(send.hasFailed)
        XCTAssertEqual(send.available(balanceSats: 5000), 5000)
        send.calculated(4900)
        XCTAssertFalse(send.hasFailed)
    }

    func testAFeeThatSavingsCannotPriceStaysUnknown() {
        XCTAssertNil(SendFeeRate.feeWithoutPrice(satsPerVByte: 3, isHardwarePayment: false))
        XCTAssertEqual(SendFeeRate.feeWithoutPrice(satsPerVByte: 3, isHardwarePayment: true), 750)
    }

    @MainActor
    func testATransferWithoutAPriceShowsDashesAndNoZero() {
        func rows(_ quote: SparkTransferQuote?, isLoading: Bool = false) -> [FeeDisplayRow] {
            let fees = SpendingConfirmFees(quote: quote, speed: .later, isLoading: isLoading)
            return [fees.networkFeeRow, fees.serviceFeeRow, fees.amountRow, fees.totalRow]
        }
        XCTAssertEqual(rows(nil).map(\.showsDash), [true, true, true, true])
        XCTAssertEqual(rows(nil, isLoading: true).map(\.showsDash), [false, false, false, false], "It shimmers")
        let quote = SparkTransferQuote(
            address: "bcrt1qspark", satsPerVbyte: 3, networkFeeSats: 300, depositSats: 5000,
            claimFees: SparkClaimFees(instantMaxSats: 100, laterSats: 50)
        )
        XCTAssertEqual(rows(quote).map(\.amount), [300, 50, 4950, 5300])
        XCTAssertEqual(rows(quote).map(\.showsDash), [false, false, false, false])
    }

    func testASpeedWithoutAPriceIsOffOnlyAboveTheBalance() {
        func covers(_ amount: UInt64, fee: UInt64? = nil, maximum: UInt64? = nil) -> Bool {
            SendFeeRate.covers(amountSats: amount, feeSats: fee, maximumSats: maximum, balanceSats: 5000)
        }
        XCTAssertTrue(covers(5000))
        XCTAssertFalse(covers(5001))
        XCTAssertTrue(covers(4700, fee: 300))
        XCTAssertFalse(covers(4701, fee: 300))
        XCTAssertTrue(covers(4600, fee: 900, maximum: 4600))
        XCTAssertFalse(covers(4601, maximum: 4600))
    }

    func testATapOnTheAvailableAmountAsksAgainWhileTheMaximumHasNoPrice() {
        XCTAssertEqual(SendAmountView.availableTap(isMaximumOn: true, availableSats: 4900), .fill(4900))
        XCTAssertEqual(SendAmountView.availableTap(isMaximumOn: false, availableSats: 5000), .askAgain)
    }

    func testTwoCoinsOfOneTransactionArePickedOnTheirOwn() {
        let txid = String(repeating: "a", count: 64)
        let first = OnchainUtxo(outpoint: OnchainOutpoint(txid: txid, vout: 0), valueSats: 1000)
        let second = OnchainUtxo(outpoint: OnchainOutpoint(txid: txid, vout: 1), valueSats: 7000)
        let coins = [first, second]

        XCTAssertEqual(SendUtxoSelectionView.picked([second.outpoint], from: coins), [second])
        XCTAssertEqual(SendUtxoSelectionView.picked([first.outpoint], from: coins), [first])
        XCTAssertEqual(SendUtxoSelectionView.picked([first.outpoint, second.outpoint], from: coins), coins)
        XCTAssertEqual(SendUtxoSelectionView.picked([], from: coins), [])
    }

    func testATransferWithoutAMaximumStillTakesATypedAmount() {
        var transfer = SpendingAmountLimit()
        XCTAssertFalse(transfer.allows(1, spendableSats: 5000), "nothing was calculated yet")
        transfer.failed()
        XCTAssertNil(transfer.maximumSats)
        XCTAssertTrue(transfer.allows(5000, spendableSats: 5000))
        XCTAssertFalse(transfer.allows(5001, spendableSats: 5000))
        XCTAssertFalse(transfer.allows(0, spendableSats: 5000))
        XCTAssertFalse(transfer.isMaximum(5000))
        transfer.calculated(4900)
        XCTAssertTrue(transfer.allows(4900, spendableSats: 5000))
        XCTAssertFalse(transfer.allows(4901, spendableSats: 5000))
        XCTAssertTrue(transfer.isMaximum(4900))
        XCTAssertFalse(transfer.isMaximum(4899))
    }

    func testWithoutAFeeRateTheBalanceStandsInSoThatContinueCanLoadIt() {
        var maximum = SavingsMaximum()
        _ = maximum.refusalChanged(isRefused: true)
        maximum.rateIsMissing()
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0, "savings are still refused")
        XCTAssertTrue(maximum.refusalChanged(isRefused: false))
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0)
        maximum.rateIsMissing()
        XCTAssertEqual(maximum.available(balanceSats: 5000), 5000)
        maximum.calculated(4900)
        XCTAssertEqual(maximum.available(balanceSats: 5000), 4900)
    }

    func testTheScreenStaysOnUntilTheLastViewLetsItGo() {
        var isOn: [Bool] = []
        let awake = ScreenAwake { isOn.append($0) }
        let first = UUID(), second = UUID()
        awake.set(first, true)
        awake.set(second, true)
        awake.set(first, false)
        awake.set(first, false)
        awake.set(second, false)
        XCTAssertEqual(isOn, [true, true, true, true, false])
    }
}
