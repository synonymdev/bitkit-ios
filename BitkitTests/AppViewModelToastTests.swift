@testable import Bitkit
import BitkitCore
import enum BreezSdkSpark.SdkError
import enum Paykit.DispatchApprovalError
import enum Paykit.HomeserverError
import enum Paykit.MethodError
import enum Paykit.StorageError
import enum Paykit.WalletError
import XCTest

@MainActor
final class AppViewModelToastTests: XCTestCase {
    func testPubkyErrorToastDoesNotExposeSdkDetails() {
        let error = PubkyError.Transport(
            reason: "Pubky write lock lost; operation outcome is uncertain (lease expired or clock unavailable)"
        )

        let description = AppViewModel.toastDescription(for: error)

        XCTAssertEqual(description, t("other__try_again"))
        XCTAssertFalse(description.contains("PubkyError"))
    }

    func testWrappedPubkyErrorToastDoesNotExposeSdkDetails() {
        let error = Bitkit.AppError(error: PubkyError.Transport(reason: "write lock lost"))

        XCTAssertEqual(AppViewModel.toastDescription(for: error), t("other__try_again"))
    }

    func testPaykitErrorToastsDoNotExposeSdkDetails() {
        let errors: [Error] = [
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "blocked")),
            WalletError.Storage(failure: .Unknown),
            WalletError.Closed,
            DispatchApprovalError.Unavailable,
            MethodError.NotSubmitted(reason: "no route"),
            HomeserverError.Timeout,
            StorageError.InUse,
            PaykitSignerRestoreUsed(),
        ]
        for error in errors {
            XCTAssertEqual(AppViewModel.toastDescription(for: error), t("other__try_again"), "\(error)")
            XCTAssertEqual(AppViewModel.toastDescription(for: Bitkit.AppError(error: error)), t("other__try_again"), "\(error)")
        }
    }

    func testAnAllowanceThatNoServerAnsweredForAsksForAConnection() {
        let app = AppViewModel()
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        let failure = { PaykitFakeFailure(code: $0) }
        let withoutConnection = ["transport", "transport_no_answer"].flatMap {
            // `NotSent` is for something kept before, which has to go out first.
            [WalletError.RetryLater(failure: failure($0)), .OutcomeUnknown(failure: failure($0)), .NotSent(failure: failure($0))]
        }
        let shown: [(error: Error, description: String?)] = withoutConnection.map { ($0, "Check your connection and try again.") } + [
            (WalletError.RetryLater(failure: failure("dispatch_rate_limited")), "Please try again."),
            (WalletError.RetryLater(failure: failure("wait_ended")), "Please try again."),
            (WalletError.OutcomeUnknown(failure: failure("invalid_data")), "Please try again."),
            (WalletError.NotSent(failure: failure("transport_refused")), "Please try again."),
            (PaykitAllowanceError.unavailable, "This allowance is not available right now."),
            (WalletError.Closed, nil),
            (CancellationError(), nil),
        ]
        for (error, description) in shown {
            ToastWindowManager.shared.hideToast()
            LocalizationHelper.inEnglish { app.toastAllowanceFailure(error) }
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.description, description, "\(error)")
        }
    }

    func testWhatAPausedWalletRefusesSaysWhy() {
        let paused = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), askForPause: {})
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }

        for error in [paused, Bitkit.AppError(error: paused)] as [Error] {
            ToastWindowManager.shared.hideToast()
            app.toast(error)
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, t("subscriptions__phone_paused_title"))
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.description, t("subscriptions__phone_paused_description"))
            XCTAssertEqual(AppViewModel.toastDescription(for: error), t("subscriptions__phone_paused_description"))
        }
        XCTAssertFalse(app.showWalletPaused(WalletError.Recovery(failure: PaykitFakeFailure(code: "stopped"))))
        for isRequest in [true, false] {
            let key = PaymentRequestDisplay.refusalKey("paused", isRequest: isRequest, otherwise: "other")
            XCTAssertEqual(key, "subscriptions__phone_paused_description")
        }
    }

    func testASwipeHidesOnlyTheToastThatWasSwiped() {
        let toasts = ToastWindowManager.shared
        addTeardownBlock { @MainActor in toasts.hideToast() }
        let (swiped, next) = (Bitkit.Toast(type: .success, title: "Copied"), Bitkit.Toast(type: .info, title: "Ended"))
        toasts.showToast(swiped)
        toasts.showToast(next)

        // The swipe's animation ends only now.
        toasts.hideToast(swiped)
        XCTAssertEqual(toasts.currentToast, next)

        toasts.hideToast(next)
        XCTAssertNil(toasts.currentToast)
    }

    func testNoToastIsShownAtOnceWhileAnotherOneIsNext() async {
        let toasts = ToastWindowManager.shared
        toasts.hideToast()
        addTeardownBlock { @MainActor in toasts.hideToast() }
        let next = Bitkit.Toast(type: .info, title: "Next")
        await eventually("nothing keeps a toast from the screen") { toasts.canShowNow }
        toasts.showToast(Bitkit.Toast(type: .warning, title: "Warning", interruptible: false))
        toasts.showToast(next)

        toasts.hideToast()

        XCTAssertNil(toasts.currentToast)
        XCTAssertFalse(toasts.canShowNow, "It would take the place of the next one, which nobody would see")
        await eventually("the next one shows") { toasts.currentToast == next }
        XCTAssertTrue(toasts.canShowNow)
    }

    /// Also those that wait, whose names and amounts the next identity isn't to read.
    func testTheMessagesAboutPaymentsGoWithTheirIdentity() async {
        let toasts = ToastWindowManager.shared
        await hideToasts()
        let expired = Bitkit.Toast(type: .error, title: "Session expired")
        let paid = Bitkit.Toast(type: .lightning, title: "Paid", accessibilityIdentifier: "AllowancePaidToast")
        let spent = Bitkit.Toast(type: .lightning, title: "Sent", accessibilityIdentifier: "PaymentSuccessToast", interruptible: false)
        for (waiting, left) in [(expired, [expired]), (paid, [])] {
            PaykitAppOutcomeEffects.show(.paid)
            PaykitAppOutcomeEffects.show(.contactPaymentFailed)
            toasts.showToast(waiting)

            toasts.removePaymentToasts()

            let shown = await hideToasts()
            XCTAssertEqual(shown, left)
        }
        toasts.showToast(spent)
        toasts.showToast(paid)

        toasts.removePaymentToasts()

        let shown = await hideToasts()
        XCTAssertEqual(shown, [spent], "The wallet that made it stays")
    }

    func testAToastShownRightAfterAnotherOneIsHiddenCanBeSwiped() async throws {
        let toasts = ToastWindowManager.shared
        addTeardownBlock { @MainActor in toasts.hideToast() }
        await eventually("a toast can show") { toasts.canShowNow }
        toasts.showToast(Bitkit.Toast(type: .success, title: "Copied"))
        toasts.hideToast()
        toasts.showToast(Bitkit.Toast(type: .info, title: "Ended"))
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        let window = try XCTUnwrap(windows.compactMap { $0 as? PassThroughWindow }.first { !$0.isHidden })
        toasts.updateToastFrame(globalFrame: CGRect(x: 16, y: 60, width: 300, height: 80))

        var losesFrame = false
        // Until the first one has faded out. The toast can tell its frame once more right after, as it settles.
        let end = ContinuousClock.now + .seconds(ToastMotion.exitSettleTime + 0.1)
        while !losesFrame, ContinuousClock.now < end {
            await Task.yield()
            losesFrame = window.toastFrame.isEmpty
        }

        XCTAssertFalse(losesFrame)
    }

    func testDeleteProfileOnAPausedPhoneSaysWhyInsteadOfAsking() {
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), askForPause: {})
        addTeardownBlock { @MainActor in
            PaykitWalletPause.shared.set(false)
            ToastWindowManager.shared.hideToast()
        }

        ToastWindowManager.shared.hideToast()
        PaykitWalletPause.shared.set(false)
        XCTAssertFalse(app.showWalletPaused(), "The confirmation opens")
        XCTAssertNil(ToastWindowManager.shared.currentToast)

        PaykitWalletPause.shared.set(true)
        XCTAssertTrue(app.showWalletPaused())
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, t("subscriptions__phone_paused_title"))
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.description, t("subscriptions__phone_paused_description"))
    }

    func testOnceTheUserReadsOfAPauseTheOpenWalletIsAskedForIt() async {
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        let asked = expectation(description: "asked")
        asked.expectedFulfillmentCount = 2
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), askForPause: { asked.fulfill() }
        )

        app.toast(WalletError.Closed)
        app.toast(WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")))
        PaymentRequestObstacle.walletPaused.toast(in: app)

        await fulfillment(of: [asked], timeout: 5)
    }

    func testOtherErrorsKeepTheirDescription() {
        let error = Bitkit.AppError(message: "Node not ready", debugMessage: nil)

        XCTAssertEqual(AppViewModel.toastDescription(for: error), error.localizedDescription)
    }

    func testARequestWhoseWayToPayCantBeMadeShowsARetryHint() async {
        let failure = SdkError.SparkError("transport error")
        for rail in PaykitPaymentOption.allCases {
            do {
                _ = try await PaymentRequestEndpoints.build(
                    sats: 1000, note: "", expiresAt: .distantFuture, rails: [rail],
                    invoice: { _, _, _ in throw failure }, address: { throw failure }, usdtAddress: { throw failure }
                )
                XCTFail("\(rail)")
            } catch {
                XCTAssertEqual(AppViewModel.toastDescription(for: error), t("other__try_again"), "\(rail)")
                XCTAssertTrue("\(error)".contains("transport error"), "The log names the cause of \(rail)")
            }
        }
    }

    func testARequestCancelledWhileItsInvoiceIsMadeReportsNothing() async {
        do {
            _ = try await PaymentRequestEndpoints.build(
                sats: 1000, note: "", expiresAt: .distantFuture, rails: [.spending],
                invoice: { _, _, _ in throw CancellationError() }, address: { "" }, usdtAddress: { "" }
            )
            XCTFail("Cancelled")
        } catch {
            XCTAssertTrue(PaykitRequestsError.isQuietEnd(error, isShown: true))
        }
    }
}
