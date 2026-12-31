import BitkitCore
import Foundation
import UIKit

@MainActor
struct PaymentNavigationHelper {
    /// Determines if quickpay should be used for the current app state
    /// - Parameters:
    ///   - app: The app view model containing the current invoice state
    ///   - settings: The settings view model
    ///   - currency: The currency view model
    /// - Returns: True if quickpay should be used, false otherwise
    static func shouldUseQuickpay(
        app: AppViewModel,
        settings: SettingsViewModel,
        currency: CurrencyViewModel,
        spendStore: QuickPaySpendStore = .shared,
        coordinator: QuickPayPaymentCoordinator? = nil
    ) -> Bool {
        guard !app.isRoutingDeepLinkFromLock, !app.isQuickPaySuppressed, app.wasSentBefore == false,
              let amountSats = QuickPayLimits.paymentAmountSats(app: app), amountSats > 0
        else {
            return false
        }

        let coordinator = coordinator ?? .shared
        if let hash = app.scannedLightningInvoice?.paymentHash.hex, coordinator.hasOpen(hash) {
            app.noteQuickPayChosen()
            return true
        }
        let canApply = spendStore.canApply(
            amountSats: amountSats,
            enabled: settings.enableQuickpay,
            thresholdUsd: settings.quickpayAmount,
            multiplier: settings.quickpayDailyLimitMultiplier,
            rates: .live(currency)
        )
        if canApply {
            app.noteQuickPayChosen()
        }
        return canApply
    }

    /// Centralized method to open the appropriate sheet based on the current state
    static func openPaymentSheet(
        app: AppViewModel,
        currency: CurrencyViewModel,
        settings: SettingsViewModel,
        sheetViewModel: SheetViewModel,
        spendStore: QuickPaySpendStore = .shared,
        coordinator: QuickPayPaymentCoordinator? = nil
    ) {
        if app.contactPaymentContext?.incomingPaymentRequest != nil,
           let route = contactPaymentRoute(app: app, currency: currency, settings: settings, spendStore: spendStore, coordinator: coordinator)
        {
            sheetViewModel.showSheet(.send, data: SendConfig(view: route))
            return
        }
        if app.contactPaymentPicksSource {
            sheetViewModel.showSheet(.send, data: SendConfig(view: .amount))
            return
        }

        // Handle LNURL withdraw
        if let lnurlWithdrawData = app.lnurlWithdrawData {
            Logger.info("LNURL withdraw data: \(lnurlWithdrawData)")
            if lnurlWithdrawData.isFixedAmount {
                sheetViewModel.showSheet(.lnurlWithdraw, data: LnurlWithdrawConfig(view: .confirm))
            } else {
                sheetViewModel.showSheet(.lnurlWithdraw, data: LnurlWithdrawConfig(view: .amount))
            }
            return
        }

        let shouldUseQuickpay = shouldUseQuickpay(
            app: app,
            settings: settings,
            currency: currency,
            spendStore: spendStore,
            coordinator: coordinator
        )

        // Handle Lightning address / LNURL pay
        if let lnurlPayData = app.lnurlPayData {
            if shouldUseQuickpay {
                sheetViewModel.showSheet(.send, data: SendConfig(view: .quickpay))
            } else if lnurlPayData.isFixedAmount {
                sheetViewModel.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
            } else {
                sheetViewModel.showSheet(.send, data: SendConfig(view: .lnurlPayAmount))
            }
            return
        }

        // Handle lightning invoice
        if app.scannedLightningInvoice != nil {
            let amount = app.scannedLightningInvoice!.amountSatoshis

            if amount > 0 && shouldUseQuickpay {
                sheetViewModel.showSheet(.send, data: SendConfig(view: .quickpay))
            } else if amount == 0 {
                sheetViewModel.showSheet(.send, data: SendConfig(view: .amount))
            } else {
                sheetViewModel.showSheet(.send, data: SendConfig(view: .confirm))
            }
            return
        }

        // Handle onchain invoice
        if app.scannedOnchainInvoice != nil {
            sheetViewModel.showSheet(.send, data: SendConfig(view: onchainInvoiceRoute(app: app)))
            return
        }
    }

    /// Returns the appropriate send route for navigation-based views
    /// This allows views using NavigationStack to get the correct route
    /// - Returns: The appropriate send route, or nil if no route should be shown
    static func appropriateSendRoute(
        app: AppViewModel,
        currency: CurrencyViewModel,
        settings: SettingsViewModel,
        spendStore: QuickPaySpendStore = .shared,
        coordinator: QuickPayPaymentCoordinator? = nil
    ) -> SendRoute? {
        if app.contactPaymentPicksSource, app.paykitPaymentTerms == nil {
            return .amount
        }
        if let lnurlWithdrawData = app.lnurlWithdrawData {
            if lnurlWithdrawData.isFixedAmount {
                return .lnurlWithdrawConfirm
            } else {
                return .lnurlWithdrawAmount
            }
        }

        let shouldUseQuickpay = shouldUseQuickpay(
            app: app,
            settings: settings,
            currency: currency,
            spendStore: spendStore,
            coordinator: coordinator
        )

        // Handle Lightning address / LNURL pay
        if let lnurlPayData = app.lnurlPayData {
            if shouldUseQuickpay {
                return .quickpay
            } else if lnurlPayData.isFixedAmount {
                return .lnurlPayConfirm
            } else {
                return .lnurlPayAmount
            }
        }

        // Handle lightning invoice
        if let invoice = app.scannedLightningInvoice {
            let amount = invoice.amountSatoshis

            if amount > 0 && shouldUseQuickpay {
                return .quickpay
            } else if amount == 0 {
                return .amount
            } else {
                return .confirm
            }
        }

        // Handle onchain invoice
        if app.scannedOnchainInvoice != nil {
            return onchainInvoiceRoute(app: app)
        }

        // No valid invoice data
        return nil
    }

    /// A BIP21 request with an amount skips Amount; the balance was already checked when it was scanned.
    /// Contact payments keep Amount because it records the reviewed amount for the payment.
    static func onchainInvoiceRoute(app: AppViewModel) -> SendRoute {
        // Below the on-chain minimum, Amount shows why it cannot be sent.
        guard let invoice = app.scannedOnchainInvoice, invoice.amountSatoshis >= UInt64(Env.dustLimit),
              app.contactPaymentContext == nil
        else {
            return .amount
        }
        return .confirm
    }

    static func confirmRouteAfterQuickPayCap(app: AppViewModel) -> SendRoute {
        if let lnurlPayData = app.lnurlPayData {
            return lnurlPayData.isFixedAmount ? .lnurlPayConfirm : .lnurlPayAmount
        }

        if let invoice = app.scannedLightningInvoice, invoice.amountSatoshis == 0 {
            return .amount
        }

        return .confirm
    }

    static func replacingQuickPay(
        in path: [SendRoute],
        root: SendRoute,
        with route: SendRoute
    ) -> (root: SendRoute, path: [SendRoute]) {
        if root == .quickpay {
            return (route, [])
        }

        if let index = path.lastIndex(of: .quickpay) {
            var nextPath = Array(path.prefix(index))
            nextPath.append(route)
            return (root, nextPath)
        }

        return (root, path + [route])
    }

    /// The sheet with `route` in place of the review a contact's payment was approved on, and of the screens after it. An
    /// amount screen already on the way there is gone back to, unless it was for an LNURL the payment no longer goes to.
    static func replacingReview(in path: [SendRoute], root: SendRoute, with route: SendRoute) -> (root: SendRoute, path: [SendRoute]) {
        func isReplaced(_ screen: SendRoute) -> Bool {
            switch screen {
            case .confirm, .lnurlPayConfirm, .hardwareSign, .usdt: true
            case .lnurlPayAmount: route != .lnurlPayAmount && route != .lnurlPayConfirm
            default: false
            }
        }
        guard !isReplaced(root) else { return (route, []) }
        guard root != route else { return (root, []) }
        let kept = Array(path.prefix { !isReplaced($0) && $0 != route })
        return (root, kept + [route])
    }

    static func contactPaymentRoute(
        app: AppViewModel,
        currency: CurrencyViewModel,
        settings: SettingsViewModel,
        spendStore: QuickPaySpendStore = .shared,
        coordinator: QuickPayPaymentCoordinator? = nil
    ) -> SendRoute? {
        if app.contactPaymentPicksSource {
            if app.paykitPaymentTerms == nil {
                return .amount
            }
            // LNURL confirmation has no funding selector, so keep both Bitcoin methods reachable here.
            if app.lnurlPayData != nil, app.scannedOnchainInvoice != nil {
                return .amount
            }
        }
        guard let route = appropriateSendRoute(
            app: app,
            currency: currency,
            settings: settings,
            spendStore: spendStore,
            coordinator: coordinator
        ) else {
            return nil
        }

        if app.contactPaymentContext?.incomingPaymentRequest != nil {
            switch route {
            case .quickpay, .amount:
                return app.lnurlPayData == nil ? .confirm : .lnurlPayConfirm
            case .lnurlPayAmount:
                return .lnurlPayConfirm
            default:
                return route
            }
        }

        switch route {
        case .quickpay:
            return confirmRouteAfterQuickPayCap(app: app)
        default:
            return route
        }
    }

    /// The payment of a request that only takes USDT and whose amount the user approved already, so Amount isn't shown first.
    static func approvedUsdtRoute(_ context: ContactPaymentContext) -> SendRoute? {
        guard let usdt = context.destination(.usdt), let price = usdt.price, context.destinations.allSatisfy({ $0.kind == .usdt }) else { return nil }
        return .usdt(recipient: usdt.value, amount: price.inputValue)
    }

    /// True while the user is still where they picked a contact: on the same `visit` of its screen, under the same sheet, with the
    /// app not locked and the identity not gone since. Reads all four now.
    static func contactPickCheck(app: AppViewModel, sheets: SheetViewModel, visit: @escaping () -> Int?) -> () -> Bool {
        let isBeforeLock = app.lockCheck()
        let pickedOn = visit()
        let presentationID = sheets.activeSheetConfiguration?.presentationID
        let removals = ToastWindowManager.paymentToastRemovals
        return {
            isBeforeLock() && visit() == pickedOn && sheets.activeSheetConfiguration?.presentationID == presentationID
                && ToastWindowManager.paymentToastRemovals == removals
        }
    }

    /// Says why a contact can't be paid now. It goes with the identity, see `ToastWindowManager.removePaymentToasts`.
    static func tellContactNotOpened(_ type: Toast.ToastType, _ description: String, in app: AppViewModel) {
        app.toast(
            type: type, title: t("slashtags__error_pay_title"), description: description,
            accessibilityIdentifier: "PaymentRequestContactNotOpenedToast"
        )
    }

    /// Says that what a contact lists couldn't be read, or that nothing says yet where it can be paid.
    static func tellContactUnread(_ error: Error, in app: AppViewModel) {
        tellContactNotOpened(.warning, (error as? PaykitSendRefused)?.message ?? t("slashtags__error_pay_not_opened_msg"), in: app)
    }

    /// What `resolve` finds, and what the user agreed to for it. Asks while earlier payments to the contact are open, which `resolve` says
    /// before it looks anything up. Nil when the user doesn't go on, one of those went through meanwhile, or `isCurrent` says that they left.
    static func askingToPayAgain(
        in app: AppViewModel, host: PaykitRequestsHost = PaykitWalletRequests.shared, isCurrent: () -> Bool,
        _ resolve: (_ agreed: PaykitPayAgain?) async throws -> PaykitContactPayment
    ) async throws -> (PaykitContactPayment, PaykitPayAgainConsent?)? {
        var agreed: PaykitPayAgainConsent?
        while true {
            let payment = try await resolve(agreed?.again)
            guard isCurrent() else { return nil }
            guard case let .earlierOpen(again) = payment else {
                let earlier = agreed.map { host.earlierPayments($0.again) } ?? []
                return earlier.contains(.paid) ? nil : (payment, agreed)
            }
            agreed = await app.agreesToPayAgain(again, host: host)
            guard agreed != nil, isCurrent() else { return nil }
        }
    }

    static func openPrivateContactPayment(
        publicKey: String,
        app: AppViewModel,
        currency: CurrencyViewModel,
        settings: SettingsViewModel,
        alternativeOnchainBalanceSats: UInt64,
        host: PaykitRequestsHost = PaykitWalletRequests.shared,
        isCurrent: @escaping () -> Bool = { true },
        resolvePayment: (_ agreed: PaykitPayAgain?) async throws -> PaykitContactPayment,
        present: (SendRoute, ContactPaymentContext) -> Void
    ) async {
        func canContinue() -> Bool {
            !Task.isCancelled && isCurrent()
        }
        guard canContinue() else { return }

        do {
            guard let (result, payAgain) = try await askingToPayAgain(in: app, host: host, isCurrent: canContinue, { agreed in
                try await PaykitDispatchWait.$isShown.withValue({ isCurrent() }) { try await resolvePayment(agreed) }
            }) else { return }
            switch result {
            case let .open(destinations):
                var context = ContactPaymentContext(publicKey: publicKey, destinations: destinations)
                context.payAgain = payAgain
                guard app.claimContactPaymentContext(context, isPreparationCurrent: isCurrent) else { return }
                var didHandOff = false
                defer {
                    if !didHandOff {
                        app.discardContactPaymentPreparation(id: context.id)
                    }
                }

                do {
                    try await app.handleScannedData(
                        PaykitDestination.paymentRequest(from: destinations),
                        claimedContactPaymentContext: context,
                        alternativeOnchainBalanceSats: alternativeOnchainBalanceSats,
                        isCurrentScan: canContinue
                    )
                } catch is CancellationError {
                    return
                } catch {
                    guard canContinue(), app.ownsContactPaymentContext(context) else { return }
                    Logger.warn("Failed to decode private contact payment request", context: "PaymentNavigationHelper")
                    tellContactUnread(error, in: app)
                    return
                }

                guard canContinue(),
                      app.ownsContactPaymentContext(context),
                      // An earlier payment can go through while the contact's details are read.
                      !app.leavePayingAgain(host: host),
                      let route = contactPaymentRoute(app: app, currency: currency, settings: settings)
                else { return }
                app.finishContactPaymentPreparation(id: context.id)
                didHandOff = true
                present(route, context)

            case let .failure(messageKey):
                tellContactNotOpened(.warning, t(messageKey), in: app)
            case .earlierOpen:
                return
            }
        } catch is CancellationError {
            return
        } catch {
            guard canContinue() else { return }
            Logger.error(
                "Failed to pay contact \(PubkyPublicKeyFormat.redacted(publicKey)): \(error)",
                context: "PaymentNavigationHelper"
            )
            if !app.showWalletPaused(error), let description = contactPaymentErrorDescription(error) {
                tellContactNotOpened(.error, description, in: app)
            }
        }
    }

    static func contactPaymentErrorDescription(_ error: Error) -> String? {
        let underlyingError = (error as? AppError)?.underlyingError ?? error
        if underlyingError is CancellationError {
            return nil
        }
        return AppViewModel.toastDescription(for: error)
    }
}
