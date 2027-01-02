@testable import Bitkit
import LDKNode
import SwiftUI
import XCTest

final class SendConfirmationSwipeTests: XCTestCase {
    /// Far enough, on a button that is on, over what the finger came down on.
    @MainActor
    func testASwipeCompletesOnlyOverWhatItBeganOn() {
        let completes = { (way: CGFloat, isBusy: Bool, now: AnyHashable?) in
            SwipeButton.completes(way: way, width: 100, wasBusy: false, isBusy: isBusy, began: AnyHashable(1), now: now)
        }

        XCTAssertTrue(completes(71, false, AnyHashable(1)))
        XCTAssertFalse(completes(70, false, AnyHashable(1)))
        XCTAssertFalse(completes(71, true, AnyHashable(1)), "Off as the finger lifts")
        XCTAssertFalse(completes(71, false, AnyHashable(2)), "Another amount or fee by then")
        XCTAssertTrue(SwipeButton.completes(way: 71, width: 100, wasBusy: false, isBusy: false, began: nil, now: nil))
    }

    @MainActor
    func testASwipeBegunWhileItsButtonWasOffDoesNotComplete() {
        XCTAssertFalse(SwipeButton.completes(way: 71, width: 100, wasBusy: true, isBusy: false, began: nil, now: nil))
    }

    /// The button shows off while such a finger stays on it, as it can't complete the swipe.
    @MainActor
    func testAFingerThatCannotCompleteNoLongerCounts() {
        XCTAssertTrue(SwipeButton.counts(wasBusy: false, began: AnyHashable(1), now: AnyHashable(1)))
        XCTAssertFalse(SwipeButton.counts(wasBusy: true, began: AnyHashable(1), now: AnyHashable(1)), "Came down while off")
        XCTAssertFalse(SwipeButton.counts(wasBusy: false, began: AnyHashable(1), now: AnyHashable(2)), "Another amount or fee under it")
    }

    /// A contact's details read again can keep the callback, and the comment can be edited with another finger.
    @MainActor
    func testAnLnurlSwipeApprovesTheShownAddressAndComment() {
        let terms = { (uri: String, comment: String) in
            LnurlPayConfirm.swipeConfirms(
                sats: 1000, contactPaymentId: nil, callback: "https://example.com/callback", uri: uri, destination: nil, comment: comment
            )
        }

        XCTAssertEqual(terms("lnurl1", "Coffee"), terms("lnurl1", "Coffee"))
        XCTAssertNotEqual(terms("lnurl1", "Coffee"), terms("lnurl2", "Coffee"))
        XCTAssertNotEqual(terms("lnurl1", "Coffee"), terms("lnurl1", "Cake"))
    }

    @MainActor
    func testASwipeHiddenByTheOverlayStillHoldsItsSource() {
        let lock = ConfirmSwipeLock()
        var runs: [Bool] = []
        lock.onRunChange = { runs.append($0) }
        lock.setVisible(true)

        lock.begin()
        // The sync overlay replaces Confirm while the swipe waits on authentication
        lock.setVisible(false)
        XCTAssertFalse(lock.isLocked, "Back and the drag are not held for a hidden screen")
        XCTAssertTrue(lock.isRunning, "The swipe still runs, so the sheet keeps its source")

        lock.end()
        XCTAssertFalse(lock.isRunning)
        XCTAssertEqual(runs, [true, false], "One report as the swipe starts and one as it ends")
    }

    @MainActor
    func testConfirmRebuiltWhileValidatingWaitsForTheOldSwipeAndRequiresAFreshApproval() throws {
        let flow = SendPresentationState(initialRoute: .confirm)
        let app = AppViewModel()
        let original = ConfirmSwipeLock()
        let rebuilt = ConfirmSwipeLock()
        let visit = ConfirmScreenVisit()
        func start(_ lock: ConfirmSwipeLock) -> Bool {
            lock.onRunChange = { flow.confirmSwipeRuns($0) }
            return lock.beginReview(anotherRunning: flow.runningConfirmSwipes > 0, stillUnlocked: app.lockCheck())
        }

        XCTAssertTrue(start(original))
        visit.leave()
        XCTAssertThrowsError(try original.checkReview(visit))
        // Pushing the payment PIN intentionally hides Confirm, but an app lock revokes its approval.
        try original.checkReview(visit, approvedByPin: true)
        app.noteAppLocked()
        app.noteAppUnlocked()
        XCTAssertFalse(start(rebuilt))
        XCTAssertThrowsError(try original.checkReview(visit, approvedByPin: true))
        original.end()

        XCTAssertTrue(start(rebuilt))
        try rebuilt.checkReview(ConfirmScreenVisit())
        rebuilt.end()
        XCTAssertFalse(flow.swipeHoldsSource)
    }

    @MainActor
    func testLockingTwiceDuringOnePaymentReleasesItsSourceWhenItEnds() {
        let flow = SendPresentationState(initialRoute: .confirm)
        func showConfirm() -> ConfirmSwipeLock {
            let lock = ConfirmSwipeLock()
            lock.onLockChange = { flow.confirmSwipeHolds += $0 ? 1 : -1 }
            lock.onRunChange = { flow.confirmSwipeRuns($0) }
            lock.setSubmittingPayment(flow.isSubmittingPayment)
            lock.setVisible(true)
            return lock
        }

        let original = showConfirm()
        original.begin()
        flow.isSubmittingPayment = true
        original.setSubmittingPayment(true)
        original.setVisible(false)

        let rebuilt = showConfirm()
        XCTAssertTrue(flow.holdsDrag)
        rebuilt.setVisible(false)
        XCTAssertFalse(flow.holdsDrag)
        XCTAssertTrue(flow.swipeHoldsSource)

        // Only the original swipe can report completion while both screens are gone.
        original.end()
        XCTAssertEqual(flow.runningConfirmSwipes, 0)
        XCTAssertTrue(flow.swipeHoldsSource)
        flow.isSubmittingPayment = false
        original.setSubmittingPayment(false)
        XCTAssertFalse(flow.swipeHoldsSource)
    }

    @MainActor
    func testARunningSwipeHoldsConfirmUntilItMovesOnOrReturns() {
        let holdsBefore = SwipeBackState.confirmSwipeHolds
        let lock = ConfirmSwipeLock()
        var reported: [Bool] = []
        lock.onLockChange = { reported.append($0) }
        lock.setVisible(true)
        XCTAssertFalse(lock.isLocked)

        lock.begin()
        XCTAssertTrue(lock.isLocked, "A running swipe holds Back, the sheet's drag and the inputs")
        XCTAssertEqual(SwipeBackState.confirmSwipeHolds, holdsBefore + 1)
        lock.setVisible(false)
        XCTAssertFalse(lock.isLocked, "The screen the swipe moves on to, such as the PIN, is free")
        lock.end()
        lock.setVisible(true)
        XCTAssertFalse(lock.isLocked, "A swipe that stopped while the PIN covered Confirm leaves it free on return")

        lock.begin()
        lock.setVisible(false)
        lock.setVisible(true)
        XCTAssertTrue(lock.isLocked, "Returning to Confirm while the swipe still runs holds it again")
        lock.end()
        lock.setSubmittingPayment(true)
        XCTAssertTrue(lock.isLocked, "A payment still running holds a Confirm rebuilt without the swipe")
        lock.setSubmittingPayment(false)

        XCTAssertEqual(reported, [true, false, true, false, true, false, true, false])
        XCTAssertEqual(SwipeBackState.confirmSwipeHolds, holdsBefore, "Every hold is let go")
    }

    @MainActor
    func testReturningToConfirmWithNothingRunningResetsTheSwipe() {
        let lock = ConfirmSwipeLock()
        lock.setVisible(true)
        let shown = lock.idleReturns

        lock.begin()
        lock.setVisible(false)
        lock.setVisible(true)
        XCTAssertEqual(lock.idleReturns, shown, "A swipe still running keeps its knob")
        lock.setVisible(false)
        lock.end()
        lock.setSubmittingPayment(true)
        lock.setVisible(true)
        XCTAssertEqual(lock.idleReturns, shown, "A payment still running keeps its knob")
        lock.setVisible(false)
        lock.setSubmittingPayment(false)

        lock.setVisible(true)
        XCTAssertEqual(lock.idleReturns, shown + 1, "Try again or Back after a failed payment takes a new swipe")
        lock.setVisible(false)
    }

    @MainActor
    func testALeavingConfirmKeepsTheNextConfirmsHold() {
        let holdsBefore = SwipeBackState.confirmSwipeHolds
        let leaving = ConfirmSwipeLock()
        let next = ConfirmSwipeLock()
        leaving.setVisible(true)
        leaving.begin()
        next.setVisible(true)
        next.setSubmittingPayment(true)

        leaving.setVisible(false)
        XCTAssertEqual(SwipeBackState.confirmSwipeHolds, holdsBefore + 1, "The next confirm's payment still holds swipe back")

        leaving.end()
        next.setVisible(false)
        XCTAssertEqual(SwipeBackState.confirmSwipeHolds, holdsBefore)
    }

    @MainActor
    func testRestoredLoadingSwipeKeepsItsSpinnerInTheKnob() async throws {
        let confirmation = NavigationStack(path: .constant([true])) {
            Color.black
                .navigationDestination(for: Bool.self) { _ in
                    SwipeButton(title: "Swipe To Pay", accentColor: Color(red: 1, green: 0.4, blue: 0), isLoading: true) {
                        XCTFail("Restoring a loading control must not start another operation")
                    }
                    .frame(width: 343, height: 76)
                }
        }
        let controller = UIHostingController(rootView: AnyView(confirmation))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await assertSpinnerIsInsideKnob(window, name: "initial-loading-confirmation")
        controller.rootView = AnyView(Color.black)
        try await Task.sleep(for: .milliseconds(300))
        controller.rootView = AnyView(confirmation)
        try await assertSpinnerIsInsideKnob(window, name: "restored-loading-confirmation")
    }

    @MainActor
    private func assertSpinnerIsInsideKnob(_ window: UIWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(1500))
        let view = try XCTUnwrap(window.rootViewController?.view)
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let snapshot = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: snapshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let image = try XCTUnwrap(snapshot.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                              bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var orangePoints: [CGPoint] = []
        for y in 0 ..< image.height {
            for x in 0 ..< image.width {
                let offset = (y * image.width + x) * 4
                if pixels[offset] > 200, pixels[offset + 1] > 60, pixels[offset + 1] < 160, pixels[offset + 2] < 60 {
                    orangePoints.append(CGPoint(x: x, y: y))
                }
            }
        }
        let centerX = try Int((XCTUnwrap(orangePoints.map(\.x).min()) + XCTUnwrap(orangePoints.map(\.x).max())) / 2)
        let centerY = try Int((XCTUnwrap(orangePoints.map(\.y).min()) + XCTUnwrap(orangePoints.map(\.y).max())) / 2)
        var darkPixels = 0
        for y in centerY - 16 ..< centerY + 16 {
            for x in centerX - 16 ..< centerX + 16 {
                let offset = (y * image.width + x) * 4
                if pixels[offset] < 80, pixels[offset + 1] < 80, pixels[offset + 2] < 80 {
                    darkPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(darkPixels, 20, "The loading spinner must remain centered in its knob after navigation restoration")
    }

    func testManualSelectionFailureStopsSubmissionAndAllowsRetry() async throws {
        enum SelectionError: Error { case unavailable }
        var attempts = 0
        var openedSelection = false
        for shouldFail in [true, false] {
            do {
                try await SendConfirmationView.requireManualCoinSelection(
                    walletType: .onchain,
                    isHardwarePayment: false,
                    coinSelectionMethod: .manual,
                    selectedUtxos: nil
                ) {
                    attempts += 1
                    if shouldFail {
                        throw SelectionError.unavailable
                    }
                    openedSelection = true
                }
                XCTFail("Manual selection must stop before payment authorization")
            } catch SelectionError.unavailable {
                XCTAssertTrue(shouldFail)
            } catch is CancellationError {
                XCTAssertFalse(shouldFail)
            }
            XCTAssertEqual(openedSelection, !shouldFail)
        }
        XCTAssertEqual(attempts, 2)
    }

    func testManualSelectionInterruptsSubmissionUntilCoinsAreChosen() async throws {
        for selectedUtxos: [SpendableUtxo]? in [nil, []] {
            var openedSelection = false
            do {
                try await SendConfirmationView.requireManualCoinSelection(
                    walletType: .onchain,
                    isHardwarePayment: false,
                    coinSelectionMethod: .manual,
                    selectedUtxos: selectedUtxos
                ) {
                    openedSelection = true
                }
                XCTFail("Missing manual coins must stop before payment authorization")
            } catch is CancellationError {} catch {
                XCTFail("Expected cancellation to reset the swipe, got \(error)")
            }
            XCTAssertTrue(openedSelection)
        }
    }

    func testCoinSelectionGuardPreservesPreparedAndAutomaticPayments() async throws {
        let coins = [SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)]
        let cases: [(WalletType, Bool, CoinSelectionMethod, [SpendableUtxo]?)] = [
            (.onchain, false, .manual, coins),
            (.onchain, false, .autopilot, nil),
            (.lightning, false, .manual, nil),
            (.onchain, true, .manual, nil),
        ]
        for (walletType, isHardwarePayment, method, selectedUtxos) in cases {
            try await SendConfirmationView.requireManualCoinSelection(
                walletType: walletType,
                isHardwarePayment: isHardwarePayment,
                coinSelectionMethod: method,
                selectedUtxos: selectedUtxos
            ) {
                XCTFail("Prepared coins, automatic mode, Lightning and hardware must keep their existing payment path")
            }
        }
    }

    func testRequiredAmountReviewKeepsSwipeDisabledWithKnownFees() {
        for walletType in [WalletType.lightning, .onchain] {
            XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
                walletType: walletType,
                isHardwarePayment: false,
                isHardwareConfirmationUnavailable: false,
                feeRate: 5,
                isAmountReviewRequired: true
            ))
        }
    }

    func testWalletPreparationKeepsSwipeDisabledWithKnownFees() {
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: 5,
            isPreparingWallet: true
        ))
    }

    func testAScannedAmountCannotBeEditedFromConfirm() {
        XCTAssertFalse(SendConfirmationView.canEditScannedAmount(walletToPayFrom: .onchain, lightningAmountSats: nil, onchainAmountSats: 10000))
        XCTAssertFalse(SendConfirmationView.canEditScannedAmount(walletToPayFrom: .lightning, lightningAmountSats: 10000, onchainAmountSats: 0))
        XCTAssertTrue(SendConfirmationView.canEditScannedAmount(walletToPayFrom: .onchain, lightningAmountSats: 10000, onchainAmountSats: 0))
        XCTAssertTrue(SendConfirmationView.canEditScannedAmount(walletToPayFrom: .lightning, lightningAmountSats: 0, onchainAmountSats: 10000))
        XCTAssertTrue(SendConfirmationView.canEditScannedAmount(walletToPayFrom: .onchain, lightningAmountSats: nil, onchainAmountSats: nil))
    }

    func testASavingsFeeFailureBeforeTheFirstSyncWaitsForIt() {
        // No coins before the first on-chain sync, so the failure is not shown; the sync recalculates the fee.
        XCTAssertTrue(SendConfirmationView.defersFeeFailureUntilSync(isHardwarePayment: false, hasSyncedSavings: false))
        XCTAssertFalse(SendConfirmationView.defersFeeFailureUntilSync(isHardwarePayment: false, hasSyncedSavings: true))
        // A hardware wallet's coins do not depend on the node's sync.
        XCTAssertFalse(SendConfirmationView.defersFeeFailureUntilSync(isHardwarePayment: true, hasSyncedSavings: false))
    }

    func testAWalletSyncedOnAnEarlierRunHasSavingsHistoryBeforeThisRunSyncs() {
        XCTAssertTrue(WalletViewModel.hasSavingsHistory(isNodeRunning: true, hasSyncedSinceStart: false, latestOnchainSyncTimestamp: 1))
        XCTAssertTrue(WalletViewModel.hasSavingsHistory(isNodeRunning: true, hasSyncedSinceStart: true, latestOnchainSyncTimestamp: nil))
        // A new or restored wallet has no coins until its first sync ends
        XCTAssertFalse(WalletViewModel.hasSavingsHistory(isNodeRunning: true, hasSyncedSinceStart: false, latestOnchainSyncTimestamp: nil))
        XCTAssertFalse(WalletViewModel.hasSavingsHistory(isNodeRunning: false, hasSyncedSinceStart: false, latestOnchainSyncTimestamp: 1))
    }

    func testASyncLeavesASwipedOrPaidSendsFeeAlone() {
        XCTAssertFalse(SendConfirmationView.isSendApproved(isSwipeRunning: false, route: nil))
        XCTAssertFalse(SendConfirmationView.isSendApproved(isSwipeRunning: false, route: .confirm))
        XCTAssertFalse(SendConfirmationView.isSendApproved(isSwipeRunning: false, route: .feeRate))
        XCTAssertTrue(SendConfirmationView.isSendApproved(isSwipeRunning: true, route: .confirm))
        XCTAssertTrue(SendConfirmationView.isSendApproved(isSwipeRunning: false, route: .success(paymentId: "txid")))
    }

    func testASavingsSwipeWaitsUntilItsFeeIsKnown() {
        func awaits(hardware: Bool = false, history: Bool, synced: Bool, fee: Int) -> Bool {
            SendConfirmationView.awaitsSavingsSync(
                isHardwarePayment: hardware, hasSavingsHistory: history, hasSyncedOnchain: synced, transactionFee: fee
            )
        }
        XCTAssertTrue(awaits(history: false, synced: false, fee: 0))
        XCTAssertFalse(awaits(history: true, synced: false, fee: 143))
        XCTAssertTrue(awaits(history: true, synced: false, fee: 0))
        XCTAssertFalse(awaits(history: true, synced: true, fee: 0))
        XCTAssertFalse(awaits(hardware: true, history: false, synced: false, fee: 0))
    }

    func testCoinsFromStoredCoinsArePickedAgainAfterTheSyncUnlessApproved() {
        func reselects(
            predates: Bool = true, synced: Bool = true, approved: Bool = false, submitting: Bool = false, reapproval: Bool = false
        ) -> Bool {
            SendConfirmationView.reselectsStoredCoins(
                selectionPredatesSync: predates,
                hasSyncedOnchain: synced,
                isSendApproved: approved,
                isSubmittingPayment: submitting,
                hasFeeReapproval: reapproval
            )
        }
        XCTAssertTrue(reselects())
        XCTAssertFalse(reselects(predates: false))
        XCTAssertFalse(reselects(synced: false))
        XCTAssertFalse(reselects(approved: true))
        XCTAssertFalse(reselects(submitting: true))
        XCTAssertFalse(reselects(reapproval: true))
    }

    func testAmountRecalculatesTheSavingsMaximumOnTheFirstSync() {
        XCTAssertTrue(SendAmountView.recalculatesMaxAfterSync(hasSynced: true, isHardwarePayment: false, walletType: .onchain))
        XCTAssertFalse(SendAmountView.recalculatesMaxAfterSync(hasSynced: true, isHardwarePayment: true, walletType: .onchain))
        XCTAssertFalse(SendAmountView.recalculatesMaxAfterSync(hasSynced: true, isHardwarePayment: false, walletType: .lightning))
        XCTAssertFalse(SendAmountView.recalculatesMaxAfterSync(hasSynced: false, isHardwarePayment: false, walletType: .onchain))
    }

    func testSavingsSwipeWaitsForTheFirstSync() {
        // The fee is deferred until the first sync, so the payer cannot approve a send without one
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain, isHardwarePayment: false, isHardwareConfirmationUnavailable: false, feeRate: 2,
            isAwaitingSavingsSync: true
        ))
        XCTAssertFalse(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain, isHardwarePayment: false, isHardwareConfirmationUnavailable: false, feeRate: 2
        ))
    }

    func testTheSwipeWaitsForWhereTheContactsPaymentGoes() {
        for walletType in [WalletType.onchain, .lightning] {
            XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
                walletType: walletType, isHardwarePayment: false, isHardwareConfirmationUnavailable: false, feeRate: 2,
                isPreviewingContact: true
            ))
        }
    }

    func testTheSwipeWaitsForTheNewestRouteOfItsSource() {
        let (first, second) = (UUID(), UUID())
        var question = ConfirmRouteQuestion()
        XCTAssertFalse(question.isOpen(for: .lightning))

        question.ask(first, from: .lightning)
        XCTAssertTrue(question.isOpen(for: .lightning))
        XCTAssertFalse(question.isOpen(for: .onchain), "The payer can pay from another source meanwhile")

        question.ask(second, from: .lightning)
        question.end(first)
        XCTAssertTrue(question.isOpen(for: .lightning), "The router drops the older answer")

        question.end(second)
        XCTAssertFalse(question.isOpen(for: .lightning))
    }

    func testAFailedHardwarePreviewLeavesConfirmOnlyForItsInitialSource() {
        XCTAssertTrue(SendConfirmationView.leavesConfirmAfterFeeFailure(isHardwarePayment: true, isContactPayment: false, afterFundingSwitch: false))
        // A switch to a device that cannot pay keeps Confirm, so another source can be picked.
        XCTAssertFalse(SendConfirmationView.leavesConfirmAfterFeeFailure(isHardwarePayment: true, isContactPayment: false, afterFundingSwitch: true))
        XCTAssertFalse(SendConfirmationView.leavesConfirmAfterFeeFailure(isHardwarePayment: true, isContactPayment: true, afterFundingSwitch: false))
        XCTAssertFalse(SendConfirmationView.leavesConfirmAfterFeeFailure(
            isHardwarePayment: false,
            isContactPayment: false,
            afterFundingSwitch: false
        ))
    }

    func testAFixedAmountSavingsCannotPayMovesToAHardwareWalletThatCovers() {
        let balances: [(walletId: String, balanceSats: UInt64)] = [("small", 20000), ("large", 549_577)]
        XCTAssertEqual(
            SendConfirmationView.hardwareWalletCovering(amount: 300_000, savingsBalanceSats: 209_714, balances: balances),
            "large"
        )
        XCTAssertNil(SendConfirmationView.hardwareWalletCovering(amount: 600_000, savingsBalanceSats: 209_714, balances: balances))
        XCTAssertNil(SendConfirmationView.hardwareWalletCovering(amount: 300_000, savingsBalanceSats: 209_714, balances: []))
    }

    func testAFixedAmountSavingsCannotPayMovesToTheLargestHardwareWallet() {
        // The first wallet also covers the amount, but has less room for the fee.
        let balances: [(walletId: String, balanceSats: UInt64)] = [("smaller", 300_100), ("larger", 549_577)]
        XCTAssertEqual(
            SendConfirmationView.hardwareWalletCovering(amount: 300_000, savingsBalanceSats: 0, balances: balances),
            "larger"
        )
    }

    func testAFailedPreviewOfTheSavingsFallbackWalletIsInsufficientSavingsOnlyWhenTheFeeDoesNotFit() {
        func isShort(
            fallback: String?,
            wallet: String?,
            amount: UInt64,
            balance: UInt64 = 100_000,
            reserve: UInt64 = 1200,
            errorDetail: String? = "Electrum connection failed: Failed to connect to Electrum: Connection refused (os error 61)"
        ) -> Bool {
            SendConfirmationView.isSavingsFallbackShortOfFee(
                fallbackWalletId: fallback,
                walletId: wallet,
                previewErrorDetail: errorDetail,
                amountSats: amount,
                balanceSats: balance,
                feeReserveSats: reserve
            )
        }
        XCTAssertTrue(isShort(fallback: "trezor", wallet: "trezor", amount: 99970))
        XCTAssertTrue(isShort(fallback: "trezor", wallet: "trezor", amount: 1000, balance: 1100))
        // The fee fits, so the preview failed for another reason, such as Electrum being unreachable.
        XCTAssertFalse(isShort(fallback: "trezor", wallet: "trezor", amount: 50000))
        XCTAssertFalse(isShort(fallback: "trezor", wallet: "trezor", amount: 98800))
        // Many inputs can need more than the reserve; the compose then reports the shortfall itself.
        let shortfall = "Insufficient funds: 100000 sat available of 101310 sat needed"
        XCTAssertTrue(isShort(fallback: "trezor", wallet: "trezor", amount: 98000, errorDetail: shortfall))
        XCTAssertFalse(isShort(fallback: nil, wallet: "trezor", amount: 98000, errorDetail: shortfall))
        // A source the user picked, or none, keeps the Try again handling.
        XCTAssertFalse(isShort(fallback: nil, wallet: "trezor", amount: 99970))
        XCTAssertFalse(isShort(fallback: "trezor", wallet: "jade", amount: 99970))
        XCTAssertFalse(isShort(fallback: nil, wallet: nil, amount: 99970))
    }

    func testACoinSelectionFailureWithEnoughSavingsDoesNotMoveToAHardwareWallet() {
        let balances: [(walletId: String, balanceSats: UInt64)] = [("large", 549_577)]
        XCTAssertNil(SendConfirmationView.hardwareWalletCovering(amount: 10000, savingsBalanceSats: 209_714, balances: balances))
        XCTAssertNil(SendConfirmationView.hardwareWalletCovering(amount: 209_714, savingsBalanceSats: 209_714, balances: balances))
    }

    func testOnlyTheNewestFeeCalculationHoldsTheSwipe() {
        XCTAssertTrue(SendConfirmationView.isCalculatingOnchainFee(calculationId: 3, latestCalculationId: 3))
        // A funding switch starts a newer calculation that may not be on-chain at all.
        XCTAssertFalse(SendConfirmationView.isCalculatingOnchainFee(calculationId: 3, latestCalculationId: 4))
        XCTAssertFalse(SendConfirmationView.isCalculatingOnchainFee(calculationId: nil, latestCalculationId: 4))
    }

    func testOnchainPreparationKeepsSwipeDisabledWithKnownFeeRate() {
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: 5,
            isPreparingOnchainSend: true
        ))
    }

    func testPendingRequestPreparationKeepsSwipeDisabledAndLoadingWithKnownFees() {
        for (preparingRequest, setupPending) in [(true, false), (false, true)] {
            for walletType in [WalletType.lightning, .onchain] {
                XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
                    walletType: walletType,
                    isHardwarePayment: false,
                    isHardwareConfirmationUnavailable: false,
                    feeRate: 5,
                    isPreparingRequest: preparingRequest,
                    isSetupPending: setupPending
                ))
            }
            XCTAssertTrue(SendConfirmationView.isSwipeLoading(
                isFeeRateMissing: false,
                feeRateLoadFailed: false,
                isPreparingRequest: preparingRequest,
                isSetupPending: setupPending
            ))
        }
    }

    func testOnchainPaymentWithoutFeeRateDisablesSwipe() {
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: nil
        ))
    }

    func testOnchainPaymentWithFeeRateEnablesSwipe() {
        XCTAssertFalse(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: 5
        ))
    }

    func testLightningPaymentNeverWaitsForFeeRate() {
        XCTAssertFalse(SendConfirmationView.isSwipeDisabled(
            walletType: .lightning,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: nil
        ))
    }

    func testHardwarePaymentKeepsItsOwnRule() {
        XCTAssertFalse(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: true,
            isHardwareConfirmationUnavailable: false,
            feeRate: nil
        ))
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: true,
            isHardwareConfirmationUnavailable: true,
            feeRate: 5
        ))
    }

    func testSwipeShowsItsSpinnerWhileTheFeeRateLoads() {
        XCTAssertTrue(SendConfirmationView.isSwipeLoading(
            isFeeRateMissing: true,
            feeRateLoadFailed: false
        ))
    }

    func testManualPaymentKeepsTheSwipeBusyWhenConfirmationIsRecreated() {
        XCTAssertTrue(SendConfirmationView.isSwipeLoading(
            isFeeRateMissing: false,
            feeRateLoadFailed: false,
            isSubmittingPayment: true
        ))
        XCTAssertFalse(SendConfirmationView.isSwipeLoading(
            isFeeRateMissing: false,
            feeRateLoadFailed: false,
            isSubmittingPayment: false
        ))
    }

    func testSwipeStopsItsSpinnerOnceTheFeeRateLoadFailed() {
        XCTAssertFalse(SendConfirmationView.isSwipeLoading(
            isFeeRateMissing: true,
            feeRateLoadFailed: true
        ))
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: nil
        ))
    }

    func testFeeRateIsOnlyMissingForSoftwareOnchainPayments() {
        for walletType in [WalletType.lightning, .onchain] {
            for isHardwarePayment in [false, true] {
                for feeRate in [nil, UInt32(5)] {
                    XCTAssertEqual(
                        SendConfirmationView.isFeeRateMissing(walletType: walletType, isHardwarePayment: isHardwarePayment, feeRate: feeRate),
                        walletType == .onchain && !isHardwarePayment && feeRate == nil
                    )
                }
            }
        }
    }
}
