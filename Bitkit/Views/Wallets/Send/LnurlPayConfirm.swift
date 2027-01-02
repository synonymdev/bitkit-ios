import BitkitCore
import LDKNode
import SwiftUI

struct LnurlPayConfirm: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var tagManager: TagManager

    @Binding var navigationPath: [SendRoute]
    @Binding var isSubmittingPayment: Bool
    let requestPinCheck: () async -> Bool
    let routingCacheResetAttempted: Bool
    /// True while the send sheet is still choosing the funding source.
    var isSetupPending = false
    var firstPayment: SubscriptionFirstPayment?
    var paykit: PaykitRequestsHost = PaykitWalletRequests.shared
    var biometrics = PaymentBiometrics()
    /// Tells the sheet when a running swipe holds this screen, so its drag waits too.
    var onLockChange: (Bool) -> Void = { _ in }
    var onRunChange: (Bool) -> Void = { _ in }
    /// Shows the review of where the payment goes now, once the payee's details changed since this one.
    var onDestinationChanged: (ContactPaymentContext) async -> Void = { _ in }
    /// False once a link took Send over from this review.
    var ownsSend: () -> Bool = { true }

    @State private var showWarningAlert = false
    @State private var alertContinuation: CheckedContinuation<Bool, Never>?
    @State private var showingBiometricError = false
    @State private var biometricErrorMessage = ""
    @State private var comment = ""
    @State private var screenVisit = ConfirmScreenVisit()
    @State private var swipeLock = ConfirmSwipeLock()
    @State private var isPreviewingContact = false
    @FocusState private var isCommentFocused: Bool

    var body: some View {
        ZStack {
            if let lnurlPayData = app.lnurlPayData {
                confirmationContent(lnurlPayData: lnurlPayData)
            }
        }
        .covered(by: firstPayment)
        .onChange(of: isSetupPending, initial: true) { _, isPending in
            guard !isPending, let firstPayment else { return }
            // The PIN screen cancels this view's own tasks.
            Task {
                await firstPayment.pay(if: firstPayment.pays(app.contactPaymentContext) && app.lnurlPayData != nil) {
                    guard beginSwipe() else { throw CancellationError() }
                    try await paySwiped()
                }
            }
        }
        .alert(t("common__are_you_sure"), isPresented: $showWarningAlert) {
            Button(t("common__dialog_cancel"), role: .cancel) { resolveWarning(proceed: false) }
            Button(t("wallet__send_yes")) { resolveWarning(proceed: true) }
        } message: {
            Text(t("wallet__send_dialog1"))
        }
        .onAppear {
            if screenVisit.isLeft {
                screenVisit = ConfirmScreenVisit()
            }
        }
        .onDisappear {
            screenVisit.leave()
            resolveWarning(proceed: false)
        }
        .alert(
            t("security__bio_error_title"),
            isPresented: $showingBiometricError
        ) {
            Button(t("common__ok")) {
                // Error handled, user acknowledged
            }
        } message: {
            Text(biometricErrorMessage)
        }
        .task { await previewContactAmount() }
        .confirmSwipeLock(swipeLock, isSubmittingPayment: isSubmittingPayment, onLockChange: onLockChange, onRunChange: onRunChange)
    }

    private func confirmationContent(lnurlPayData: LnurlPayData) -> some View {
        VStack {
            SheetHeader(
                title: reviewTitle,
                showBackButton: !swipeLock.isLocked,
                action: AnyView(SendContactHeaderAvatar())
            )

            VStack(alignment: .leading) {
                MoneyStack(
                    sats: Int(wallet.sendAmountSats ?? lnurlPayData.minSendableSat),
                    showSymbol: true,
                    testIdPrefix: "ReviewAmount"
                )
                .padding(.bottom, 32)

                PaymentRequestHeldNote(request: app.contactPaymentContext?.incomingPaymentRequest)

                VStack(spacing: 0) {
                    VStack(alignment: .leading) {
                        CaptionMText(t("wallet__send_invoice"))
                            .padding(.bottom, 8)
                        BodySSBText(lnurlPayData.uri)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.vertical)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    VStack(alignment: .leading) {
                        CaptionMText(t("wallet__send_fee_and_speed"))
                            .padding(.bottom, 8)
                        HStack(spacing: 0) {
                            Image("bolt-hollow")
                                .foregroundColor(.purpleAccent)
                                .frame(width: 16, height: 16)
                                .padding(.trailing, 6)

                            // TODO: get actual fee
                            BodySSBText("Instant (±$0.02)")
                        }
                    }
                    .padding(.vertical)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    if let commentAllowed = lnurlPayData.commentAllowed, commentAllowed > 0 {
                        VStack(alignment: .leading) {
                            CaptionMText(t("wallet__lnurl_pay_confirm__comment"))
                                .padding(.bottom, 8)

                            TextField(
                                t("wallet__lnurl_pay_confirm__comment_placeholder"),
                                text: $comment,
                                axis: .vertical,
                                testIdentifier: "CommentInput",
                                submitLabel: .done
                            )
                            .focused($isCommentFocused)
                            .dismissKeyboardOnReturn(text: $comment, isFocused: $isCommentFocused)
                            .lineLimit(3 ... 3)
                            // The comment stays as swiped while the swipe runs
                            .disabled(swipeLock.isLocked)
                            .onChange(of: comment) { _, newValue in
                                let maxLength = Int(commentAllowed)
                                if newValue.count > maxLength {
                                    comment = String(newValue.prefix(maxLength))
                                }
                            }
                        }
                        .padding(.vertical)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            Spacer()

            SwipeButton(
                title: t("wallet__send_swipe"),
                accentColor: .greenAccent,
                isDisabled: isPreviewingContact,
                isLoading: isSubmittingPayment,
                resetCount: swipeLock.idleReturns,
                confirms: swipeConfirms,
                onSwipe: beginSwipe,
                onComplete: paySwiped
            )
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
    }

    /// What a swipe on this review approves, as shown. A contact's details can be read again under it, and the comment edited.
    private var swipeConfirms: AnyHashable {
        Self.swipeConfirms(
            sats: wallet.sendAmountSats ?? app.lnurlPayData?.minSendableSat,
            contactPaymentId: app.contactPaymentContext?.id,
            callback: app.lnurlPayData?.callback,
            uri: app.lnurlPayData?.uri,
            destination: app.paykitDestination,
            comment: comment
        )
    }

    static func swipeConfirms(
        sats: UInt64?, contactPaymentId: UUID?, callback: String?, uri: String?, destination: PaykitDestination?, comment: String
    ) -> AnyHashable {
        let terms: [AnyHashable?] = [sats, contactPaymentId, callback, uri, destination, comment]
        return AnyHashable(terms)
    }

    /// As the finger lifts, so that an app lock from then on ends this swipe.
    private func beginSwipe() -> Bool {
        !app.isLocked && !screenVisit.isLeft && !isSubmittingPayment
            && swipeLock.beginReview(anotherRunning: false, stillUnlocked: app.lockCheck())
    }

    private func paySwiped() async throws {
        defer {
            // A review replaced by the app lock no longer sees the binding change.
            swipeLock.setSubmittingPayment(isSubmittingPayment)
            swipeLock.end()
        }
        try await submitPayment()
    }

    private var reviewTitle: String {
        t(app.contactPaymentContext?.incomingPaymentRequest.map(\.titleKey) ?? "wallet__lnurl_p_title")
    }

    @MainActor
    static func withSubmissionLock(isSubmitting: Binding<Bool>, operation: () async throws -> Void) async throws {
        guard !isSubmitting.wrappedValue else { return }
        isSubmitting.wrappedValue = true
        defer { isSubmitting.wrappedValue = false }
        try await operation()
    }

    private func submitPayment() async throws {
        try await Self.withSubmissionLock(isSubmitting: $isSubmittingPayment) {
            do {
                try await authorizeAndPerformPayment()
            } catch is PaykitDestinationChanged {
                // While it counts as submitted, as Send closes at once for a request that is over, before the user was told why.
                if let context = app.contactPaymentContext {
                    await onDestinationChanged(context)
                }
                // Resets the swipe, so the details now shown get their own swipe.
                throw CancellationError()
            }
        }
    }

    /// An LNURL for one amount opens here without an amount screen, so where it goes is asked for that amount now.
    private func previewContactAmount() async {
        guard let sats = wallet.sendAmountSats ?? app.lnurlPayData?.minSendableSat else { return }
        if let context = app.contactPaymentContext, context.incomingPaymentRequest == nil {
            // Also what the contact's new review starts from, when it no longer takes an LNURL.
            wallet.sendAmountSats = sats
        }
        isPreviewingContact = true
        defer { isPreviewingContact = false }
        do {
            try await app.previewContactPayment(PaykitAmount(asset: .btc, atomic: sats))
        } catch is CancellationError {
        } catch {
            PaymentNavigationHelper.tellContactNotOpened(.error, AppViewModel.toastDescription(for: error), in: app)
        }
    }

    private func authorizeAndPerformPayment() async throws {
        let visit = screenVisit
        try swipeLock.checkReview(visit)
        let reviewedDestination = app.paykitDestination
        guard let reviewedGeneration = app.reviewedSendGeneration(ownsSend: ownsSend()) else { throw CancellationError() }
        if settings.warnWhenSendingOver100, Self.isOver100Usd(app: app, wallet: wallet, currency: currency) {
            let shouldProceed = await withCheckedContinuation { continuation in
                alertContinuation = continuation
                showWarningAlert = true
            }
            guard shouldProceed else { throw CancellationError() }
            try swipeLock.checkReview(visit)
        }
        // A link opened meanwhile is authorized on its own review.
        try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)

        // Check if authentication is required for payments
        var approvedByPin = false
        if settings.requirePinForPayments && settings.pinEnabled {
            if settings.useBiometrics && biometrics.isAvailable() {
                let result = await biometrics.authenticate()
                try swipeLock.checkReview(visit)
                try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
                switch result {
                case .success:
                    break
                case .cancelled:
                    throw CancellationError()
                case let .failed(message):
                    biometricErrorMessage = message
                    showingBiometricError = true
                    throw CancellationError()
                }
            } else {
                approvedByPin = await requestPinCheck()
                guard approvedByPin else { throw CancellationError() }
            }
        }

        // The PIN screen replaces this one on purpose, but an app lock meanwhile ends the approval.
        try swipeLock.checkReview(visit, approvedByPin: approvedByPin)
        try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
        try await performPayment(visit: visit, approvedByPin: approvedByPin)
    }

    /// Whether the payment is for over $100, whoever it pays. A contact's or a request's LNURL has no invoice yet.
    static func isOver100Usd(app: AppViewModel, wallet: WalletViewModel, currency: CurrencyViewModel) -> Bool {
        let sats: UInt64 = if let invoice = app.scannedLightningInvoice {
            wallet.sendAmountSats ?? invoice.amountSatoshis
        } else if app.contactPaymentContext != nil {
            wallet.sendAmountSats ?? app.lnurlPayData?.minSendableSat ?? 0
        } else {
            0
        }
        return currency.convert(sats: sats, to: "USD").map { $0.value > 100.0 } == true
    }

    private func resolveWarning(proceed: Bool) {
        guard let continuation = alertContinuation else { return }
        alertContinuation = nil
        showWarningAlert = false
        continuation.resume(returning: proceed)
    }

    private func performPayment(visit: ConfirmScreenVisit, approvedByPin: Bool) async throws {
        guard let lnurlPayData = app.lnurlPayData else {
            throw NSError(domain: "LNURL", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing LNURL pay data"])
        }

        let reviewedAmount = wallet.sendAmountSats ?? lnurlPayData.minSendableSat
        guard app.lnurlRefusal(lnurlPayData, amountSats: reviewedAmount) == nil else {
            throw AppError(message: t("other__try_again"), debugMessage: "LNURL amount outside the accepted range")
        }
        // Pending and Sent read the amount from here; a fixed request reaches this review without setting it
        wallet.sendAmountSats = reviewedAmount
        if let context = app.contactPaymentContext {
            try await payContact(context, sats: reviewedAmount, uri: lnurlPayData.uri)
            return
        }
        let amountMsats = lnurlPayData.callbackAmountMsats(userSats: reviewedAmount)
        var bolt11Invoice: String?

        do {
            // Fetch the Lightning invoice from LNURL
            let bolt11 = try await LnurlHelper.fetchLnurlInvoice(
                data: lnurlPayData,
                amountMsats: amountMsats,
                comment: comment.isEmpty ? nil : comment
            )
            bolt11Invoice = bolt11

            let parsedInvoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
            let paymentHash = String(describing: parsedInvoice.paymentHash())

            // The app can lock while the LNURL answers, and nothing is sent then.
            try swipeLock.checkReview(visit, approvedByPin: approvedByPin)

            // Perform the Lightning payment (10s timeout → navigate to pending for hold invoices)
            // LNURL server returns invoices with the amount baked in, so pass sats: nil
            // to let LDK use the invoice's native millisatoshi precision.
            _ = try await wallet.sendWithTimeout(
                bolt11: bolt11,
                sats: nil,
                onTimeout: { timedOutHash in
                    app.addPendingPaymentHash(timedOutHash)
                    navigationPath.append(.pending(paymentHash: timedOutHash, retryRoute: .lnurlPayConfirm, paymentRequest: bolt11))
                }
            )
            Logger.info("LNURL payment successful: \(paymentHash)")
            navigationPath.append(.success(paymentId: paymentHash))
        } catch is PaymentTimeoutError {
            // onTimeout callback already navigated to .pending; suppress throw
            return
        } catch let error as CancellationError {
            throw error
        } catch {
            Logger.error("LNURL payment failed: \(error)")

            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .lnurlPayConfirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: bolt11Invoice ?? "LNURL: \(lnurlPayData.uri)"
            )))
        }
    }

    /// The LNURL is asked for its invoice, with the comment, before Paykit pays.
    private func payContact(_ context: ContactPaymentContext, sats: UInt64, uri: String) async throws {
        let send = PaykitSend(context: context, host: paykit)
        do {
            let plan = try send.plan(lnurlSats: sats, comment: comment, tags: tagManager.selectedTagsArray)
            guard let payment = try await send.pay(plan, isShown: { app.ownsContactPaymentContext(context) }) else {
                // Uncovers this screen, which no other one follows.
                if firstPayment != nil {
                    throw CancellationError()
                }
                return
            }
            guard let route = await send.nextScreen(
                after: payment, retryRoute: .lnurlPayConfirm, routingCacheResetAttempted: routingCacheResetAttempted, in: app
            ) else {
                throw CancellationError()
            }
            navigationPath.append(route)
        } catch let error as CancellationError {
            throw error
        } catch let error as PaykitDestinationChanged {
            throw error
        } catch let earlier as PaykitEarlierPaymentOpen {
            await app.askToPayAgain(earlier, for: context)
            throw CancellationError()
        } catch {
            Logger.error("Paykit LNURL payment not sent: \(error)")
            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .lnurlPayConfirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: "LNURL: \(uri)",
                contactPaymentContext: context
            )))
        }
    }
}
