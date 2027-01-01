import BitkitCore
import SwiftUI

struct LnurlPayConfirm: View {
    @Environment(PaykitPaymentRequestManager.self) private var paykitPaymentRequestManager
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var navigation: NavigationViewModel
    @Environment(PaykitAllowanceManager.self) private var allowances: PaykitAllowanceManager?

    @Binding var navigationPath: [SendRoute]
    @Binding var isSubmittingPayment: Bool
    let requestPinCheck: () async -> Bool
    let prepareIncomingPaymentRequest: () async throws -> Void
    let routingCacheResetAttempted: Bool
    /// Tells the sheet when a running swipe holds this screen, so its drag waits too.
    var onLockChange: (Bool) -> Void = { _ in }
    var onRunChange: (Bool) -> Void = { _ in }
    /// False once a link took Send over from this review.
    var ownsSend: () -> Bool = { true }
    /// Whether an earlier payment has to be asked about before one that starts by itself.
    var hasEarlierPayment: ((OnchainNewPayment) async -> Bool)?

    @State private var showWarningAlert = false
    @State private var alertContinuation: CheckedContinuation<Bool, Error>?
    @State private var showingBiometricError = false
    @State private var biometricErrorMessage = ""
    @State private var comment = ""
    @State private var hasStartedAutomaticPayment = false
    @State private var swipeLock = ConfirmSwipeLock()
    /// The first payment of a subscription waits for a swipe.
    @State private var requiresPaymentConfirmation = false
    @StateObject private var earlierPayments = EarlierPaymentFlow()
    /// Why an allowance left the request under review to the user.
    @State private var heldRequestNote: String?
    @FocusState private var isCommentFocused: Bool

    static func sendLightningPayment<Result>(
        request: PaykitPaymentRequest?,
        authorize: @escaping (PaykitPaymentRequest) async throws -> Void,
        onAuthorizationFailure: @escaping (Error) async -> Void,
        send: (_ recheckBeforeSubmission: @escaping () async throws -> Void) async throws -> Result
    ) async throws -> Result {
        if let request {
            do {
                try await authorize(request)
            } catch {
                await onAuthorizationFailure(error)
                throw error
            }
        }
        // The send runs it again after its last await before submission, so a contact blocked meanwhile isn't paid.
        do {
            return try await send {
                guard let request else { return }
                do {
                    try await authorize(request)
                } catch {
                    throw SubmissionRecheckRefusal(error: error)
                }
            }
        } catch let refusal as SubmissionRecheckRefusal {
            // Ended as a refusal only when the refusal comes back: a retry of a send still in doubt comes back pending,
            // and keeps its proof.
            await onAuthorizationFailure(refusal.error)
            throw refusal.error
        }
    }

    private var shouldAutomaticallyPay: Bool {
        !requiresPaymentConfirmation && app.contactPaymentContext?.isInitialSubscriptionPayment == true &&
            app.contactPaymentContext?.incomingPaymentRequest?.pricing.conversion == nil
    }

    var body: some View {
        ZStack {
            if let lnurlPayData = app.lnurlPayData {
                confirmationContent(lnurlPayData: lnurlPayData)
            }
            if shouldAutomaticallyPay {
                InitialSubscriptionPaymentProgress()
            }
        }
        .alert(t("common__are_you_sure"), isPresented: $showWarningAlert) {
            Button(t("common__dialog_cancel"), role: .cancel) {
                alertContinuation?.resume(returning: false)
                alertContinuation = nil
            }
            Button(t("wallet__send_yes")) {
                alertContinuation?.resume(returning: true)
                alertContinuation = nil
            }
        } message: {
            Text(t("wallet__send_dialog1"))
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
        .earlierPaymentAlert(earlierPayments.alert, of: app.sendStateGeneration)
        .task(id: app.contactPaymentContext?.incomingPaymentRequest?.id) {
            heldRequestNote = nil
            guard let requestId = app.contactPaymentContext?.incomingPaymentRequest?.id else { return }
            heldRequestNote = await earlierPayments.noteOnRequest(requestId) { currency.bitcoinAmountText(sats: $0) }
        }
        .task {
            guard !Task.isCancelled else { return }
            // PIN navigation can cancel the view task while authorization is awaiting its result.
            Task { @MainActor in await startAutomaticPaymentIfNeeded() }
        }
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

            if let heldRequestNote {
                BodySText(heldRequestNote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("HeldRequestNote")
                    .padding(.bottom, 16)
            }

            SwipeButton(
                title: app.contactPaymentContext?.isInitialSubscriptionPayment == true
                    ? t("subscriptions__swipe_to_subscribe_and_pay")
                    : t("wallet__send_swipe"),
                accentColor: .greenAccent,
                isLoading: hasStartedAutomaticPayment || isSubmittingPayment,
                isSubmitted: hasStartedAutomaticPayment,
                resetCount: swipeLock.idleReturns
            ) {
                swipeLock.begin()
                defer { swipeLock.end() }
                try await submitPayment()
            }
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
    }

    private var reviewTitle: String {
        paykitPaymentReviewTitle(context: app.contactPaymentContext, fallback: t("wallet__lnurl_p_title"))
    }

    @MainActor
    private func startAutomaticPaymentIfNeeded() async {
        guard let lnurlPayData = app.lnurlPayData,
              shouldAutomaticallyPay,
              !hasStartedAutomaticPayment
        else { return }
        hasStartedAutomaticPayment = true
        // It holds the send from here on: a review that replaces this one during the wait below pays instead of it
        guard !isSubmittingPayment, let swipe = app.swipeOwner.begin() else { return }
        defer { swipe.end() }
        let hasQuestion = await (hasEarlierPayment ?? earlierPayments.hasQuestion)(app.newOnchainPayment)
        guard swipe.isLatest else { return }
        if hasQuestion {
            Logger.info("Opening manual confirmation for first subscription payment: an earlier payment can still go through")
            hasStartedAutomaticPayment = false
            requiresPaymentConfirmation = true
            return
        }
        do {
            swipeLock.begin()
            defer { swipeLock.end() }
            try await submitPayment(as: swipe)
        } catch is CancellationError {
            // The review of the link that took Send over opens instead, or a later swipe goes on.
            guard ownsSend(), swipe.isLatest else { return }
            navigationPath.append(.failure(SendFailureContext(
                error: CancellationError(),
                retryRoute: .lnurlPayConfirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: app.scannedLightningInvoice?.bolt11,
                contactPaymentContext: app.contactPaymentContext
            )))
        } catch {
            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .lnurlPayConfirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: "LNURL: \(lnurlPayData.uri)",
                contactPaymentContext: app.contactPaymentContext
            )))
        }
    }

    @MainActor
    static func withSubmissionLock(isSubmitting: Binding<Bool>, operation: () async throws -> Void) async throws {
        guard !isSubmitting.wrappedValue else { return }
        isSubmitting.wrappedValue = true
        defer { isSubmitting.wrappedValue = false }
        try await operation()
    }

    private func submitPayment(as automatic: SendSwipe? = nil) async throws {
        try await Self.withSubmissionLock(isSubmitting: $isSubmittingPayment) {
            if let automatic {
                // Its start ends it
                try await authorizeAndPerformPayment(as: automatic)
                return
            }
            guard let swipe = app.swipeOwner.begin() else { throw CancellationError() }
            defer { swipe.end() }
            try await authorizeAndPerformPayment(as: swipe)
        }
    }

    private func authorizeAndPerformPayment(as swipe: SendSwipe) async throws {
        guard let reviewedGeneration = app.reviewedSendGeneration(ownsSend: ownsSend()) else { throw CancellationError() }
        try await earlierPayments.check(
            app.newOnchainPayment, request: app.contactPaymentContext?.incomingPaymentRequest, review: earlierPaymentReview(
                of: reviewedGeneration,
                swipe: swipe
            )
        )
        // Check if we need to show warning for amounts over $100 USD
        if settings.warnWhenSendingOver100 {
            let sats: UInt64 = if let invoice = app.scannedLightningInvoice {
                wallet.sendAmountSats ?? invoice.amountSatoshis
            } else {
                0
            }

            // Convert to USD to check if over $100
            if let usdAmount = currency.convert(sats: sats, to: "USD"), usdAmount.value > 100.0 {
                showWarningAlert = true
                // Wait for the alert to be dismissed
                let shouldProceed = try await waitForAlertDismissal()
                if !shouldProceed {
                    // User cancelled, throw error to reset SwipeButton
                    throw CancellationError()
                }
                // User confirmed, continue with authentication if needed
            }
        }
        // A link opened meanwhile is authorized on its own review.
        try app.ensurePaysReviewed(of: reviewedGeneration)

        try await authenticatePayment(of: reviewedGeneration, swipe: swipe)
        try await earlierPayments.notePaidAnyway(app.newOnchainPayment, request: app.contactPaymentContext?.incomingPaymentRequest) {
            try app.ensurePaysReviewed(of: reviewedGeneration)
        }
        try await performPayment()
    }

    /// The last step before the payment starts, as on Confirm.
    private func authenticatePayment(of reviewedGeneration: UUID, swipe: SendSwipe) async throws {
        try swipe.ensureIsLatest()
        try await askForAuthentication(of: reviewedGeneration)
        try app.ensurePaysReviewed(of: reviewedGeneration)
        try swipe.claim()
    }

    /// Asks for the PIN or biometrics when payments need them. Throws when they were not given.
    private func askForAuthentication(of reviewedGeneration: UUID) async throws {
        guard settings.requirePinForPayments && settings.pinEnabled else { return }
        guard settings.useBiometrics && BiometricAuth.isAvailable else {
            guard await requestPinCheck() else { throw CancellationError() }
            return
        }
        let result = await BiometricAuth.authenticate()
        try app.ensurePaysReviewed(of: reviewedGeneration)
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
    }

    private func earlierPaymentReview(of reviewedGeneration: UUID, swipe: SendSwipe) -> EarlierPaymentFlow.Review {
        EarlierPaymentFlow.Review(
            authorize: { try await $0.authorize(isApproved: $1, requests: paykitPaymentRequestManager, proofs: .shared) },
            toast: {
                app.toast(type: $0, title: t("wallet__send_again_title"), description: $1, accessibilityIdentifier: "SendAgainToast")
            },
            contactName: { contactsManager.name(ofAny: $0) },
            amountText: { currency.bitcoinAmountText(sats: $0) },
            isPaid: { allowances?.hasSentPayment($0) == true && allowances?.isPayingAutomatically($0) != true },
            authenticate: { try await authenticatePayment(of: reviewedGeneration, swipe: swipe) },
            ensureIsCurrent: {
                try app.ensurePaysReviewed(of: reviewedGeneration)
                try swipe.ensureIsLatest()
            },
            showPending: { txid, requestId in
                await navigationPath.append(SendConfirmationView.onchainPendingRoute(txid: txid, requestId: requestId))
            },
            showActivity: { activity in
                navigation.navigate(.activityDetail(.onchain(activity)))
                sheets.hideSheet()
            },
            close: { sheets.hideSheet() }
        )
    }

    private func waitForAlertDismissal() async throws -> Bool {
        return try await withCheckedThrowingContinuation { continuation in
            alertContinuation = continuation
        }
    }

    private func performPayment() async throws {
        guard let lnurlPayData = app.lnurlPayData else {
            throw NSError(domain: "LNURL", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing LNURL pay data"])
        }

        let reviewedAmount = wallet.sendAmountSats ?? lnurlPayData.minSendableSat
        guard lnurlPayData.accepts(amountSats: reviewedAmount) else {
            throw PaykitPaymentRequestError.amountMismatch
        }
        // Pending and Sent read the amount from here; a fixed request reaches this review without setting it
        wallet.sendAmountSats = reviewedAmount
        let amountMsats = lnurlPayData.callbackAmountMsats(userSats: reviewedAmount)
        let contactPaymentContext = app.contactPaymentContext
        let incomingPaymentRequest = contactPaymentContext?.incomingPaymentRequest
        let generation = app.sendStateGeneration
        let paymentTerms = app.paykitPaymentTerms
        let paymentActivity = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(paymentActivity) }
        var bolt11Invoice: String?
        var lightningPaymentHash: String?
        var shouldCancelPaymentProof = false
        var lightningPaymentSubmitted = false
        var isHandedOver = false
        var privatePaymentListOutcome = PrivatePaymentListSendOutcome.definitePreBroadcastFailure

        do {
            try validateIncomingPaymentRequest(contactPaymentContext, amountMsats: amountMsats)
            if let incomingPaymentRequest {
                let endpointIdentifier = PublicPaykitService.MethodId.bitcoinLightningLnurl.rawValue
                guard let privateContext = contactPaymentContext?.privatePaymentContext else {
                    throw PaykitPaymentRequestError.requestUnavailable
                }
                try await PaykitPaymentProofService.shared.prepare(
                    request: incomingPaymentRequest,
                    paymentAppId: privateContext.paymentAppId(for: endpointIdentifier),
                    paymentEndpointIdentifier: endpointIdentifier,
                    kind: .lightning,
                    paymentTerms: paymentTerms
                )
                shouldCancelPaymentProof = true
            }
            try await prepareIncomingPaymentRequest()
            // As on Confirm, a link opened meanwhile isn't a failure of this payment.
            try app.ensurePaysReviewed(of: generation)
            try validateIncomingPaymentRequest(contactPaymentContext, amountMsats: amountMsats)

            // Fetch the Lightning invoice from LNURL
            let bolt11 = try await LnurlHelper.fetchLnurlInvoice(
                data: lnurlPayData,
                amountMsats: amountMsats,
                comment: comment.isEmpty ? nil : comment
            )
            bolt11Invoice = bolt11

            let paymentHash = try Bolt11.parse(bolt11).paymentHash
            if let incomingPaymentRequest {
                try await PaykitPaymentProofService.shared.associateLightningPayment(
                    incomingPaymentRequest,
                    paymentHash: paymentHash
                )
            }

            // Perform the Lightning payment (10s timeout → navigate to pending for hold invoices)
            // LNURL server returns invoices with the amount baked in, so pass sats: nil
            // to let LDK use the invoice's native millisatoshi precision.
            _ = try await Self.sendLightningPayment(
                request: incomingPaymentRequest,
                authorize: { try await paykitPaymentRequestManager.ensurePaymentAllowed($0) },
                onAuthorizationFailure: { _ in
                    // A refusal at the recheck before submission sent nothing, so it ends as a refusal up front does.
                    lightningPaymentHash = nil
                    privatePaymentListOutcome = .definitePreBroadcastFailure
                    await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: paymentHash)
                }
            ) { recheckBeforeSubmission in
                lightningPaymentHash = paymentHash
                privatePaymentListOutcome = .uncertain
                try await wallet.sendWithTimeout(
                    bolt11: bolt11,
                    sats: nil,
                    paymentDeadline: incomingPaymentRequest?.submissionDeadline(quoteId: paymentTerms?.quoteId),
                    recheckBeforeSubmission: {
                        try await recheckBeforeSubmission()
                        isHandedOver = true
                    },
                    afterListening: { _ in lightningPaymentSubmitted = true },
                    onTimeout: { timedOutHash in
                        app.addPendingPaymentHash(timedOutHash, contactPaymentContext: contactPaymentContext)
                        navigationPath.append(.pending(paymentHash: timedOutHash, retryRoute: .lnurlPayConfirm, paymentRequest: bolt11))
                    }
                )
            }
            shouldCancelPaymentProof = false
            privatePaymentListOutcome = .succeeded
            await contactPaymentContext?.resolvePrivatePaymentListConsumption(privatePaymentListOutcome)
            app.addPendingContactPaymentContext(paymentHash, context: contactPaymentContext)
            Logger.info("LNURL payment successful: \(paymentHash)")
            navigationPath.append(.success(paymentId: paymentHash))
        } catch is PaymentTimeoutError {
            // onTimeout callback already navigated to .pending; suppress throw
            shouldCancelPaymentProof = false
            await contactPaymentContext?.resolvePrivatePaymentListConsumption(.uncertain)
            return
        } catch is CancellationError {
            if !isHandedOver {
                earlierPayments.takeBackNote()
            }
            if shouldCancelPaymentProof, let incomingPaymentRequest {
                await PaykitPaymentProofService.shared.cancelPreparation(incomingPaymentRequest)
            }
            await contactPaymentContext?.resolvePrivatePaymentListConsumption(privatePaymentListOutcome)
            // Resets the swipe of a review that a link replaced.
            guard app.sendStateGeneration == generation else { throw CancellationError() }
        } catch {
            if EarlierPaymentFlow.wasNotMade(error, isHandedOver: isHandedOver, isSubmitted: lightningPaymentSubmitted) {
                earlierPayments.takeBackNote()
            }
            if let lightningPaymentHash {
                if incomingPaymentRequest != nil, !lightningPaymentSubmitted {
                    let failed = await PaykitPaymentProofService.shared.failLightningPayment(
                        paymentHash: lightningPaymentHash,
                        submissionError: error
                    )
                    if !failed {
                        shouldCancelPaymentProof = false
                        await contactPaymentContext?.resolvePrivatePaymentListConsumption(.uncertain)
                        app.addPendingPaymentHash(lightningPaymentHash, contactPaymentContext: contactPaymentContext)
                        navigationPath.append(.pending(
                            paymentHash: lightningPaymentHash,
                            retryRoute: .lnurlPayConfirm,
                            paymentRequest: bolt11Invoice
                        ))
                        return
                    }
                    privatePaymentListOutcome = .definitePreBroadcastFailure
                } else {
                    await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: lightningPaymentHash)
                }
            }
            await contactPaymentContext?.resolvePrivatePaymentListConsumption(privatePaymentListOutcome)
            if shouldCancelPaymentProof, let incomingPaymentRequest {
                await PaykitPaymentProofService.shared.cancelPreparation(incomingPaymentRequest)
            }
            Logger.error("LNURL payment failed: \(error)")

            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .lnurlPayConfirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: bolt11Invoice ?? "LNURL: \(lnurlPayData.uri)",
                contactPaymentContext: contactPaymentContext
            )))
        }
    }

    private func validateIncomingPaymentRequest(_ context: ContactPaymentContext?, amountMsats: UInt64) throws {
        guard let context, let request = context.incomingPaymentRequest else { return }
        guard !request.isExpired(at: Date()) || paykitPaymentRequestManager.isApprovedForPayment(request) else {
            throw PaykitPaymentRequestError.requestExpired
        }
        guard app.ownsContactPaymentContext(context) else { throw PaykitPaymentRequestError.requestUnavailable }
        guard let amountSats = wallet.sendAmountSats,
              request.acceptsPaymentAmount(amountSats, method: .bitcoinLightningLnurl, paymentTerms: app.paykitPaymentTerms),
              request.acceptsLightningInvoiceAmount(milliSatoshis: amountMsats, paymentTerms: app.paykitPaymentTerms)
        else {
            throw PaykitPaymentRequestError.amountMismatch
        }
    }
}
