import BitkitCore
import BreezSdkSpark
import PhotosUI
import SwiftUI

struct UsdtSendView: View {
    let session: UsdtSendSession
    var onDetails: (String) -> Void
    var initialRecipient = ""
    var initialAmount = ""
    var embedded = false
    /// Shown inside the send sheet's navigation stack: back from the amount step returns to the address step.
    var hosted = false
    var paymentContext: ContactPaymentContext?
    var quotePayment: ((String, String, UsdtDestination) async throws -> UsdtQuote)?
    var authenticatePayment: (() async -> Bool)?
    var sendPayment: ((UsdtQuote) async throws -> Void)?
    var onReviewChange: ((Bool) -> Void)?
    var onBack: (() -> Void)?
    var onClose: (() -> Void)?
    /// Opens Payment Pending for an open send from Savings.
    var showOnchainPending: ((_ txid: String, _ requestId: PaykitPaymentRequest.ID?) async -> Void)?
    @Environment(UsdtWalletManager.self) private var usdt
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests: PaykitPaymentRequestManager?
    @Environment(PaykitAllowanceManager.self) private var allowances: PaykitAllowanceManager?
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewID = UUID()
    @State private var showingNetworks = false
    @State private var recipient = ""
    @State private var amount = ""
    @State private var destination: UsdtDestination = .arbitrum
    @State private var destinations = Env.usdtDestinations
    @State private var payment: UsdtSendPayment
    @State private var maximumQuote: UsdtQuote?
    @State private var preparedQuote: UsdtPreparedQuote?
    @State private var isMaximumAmount = false
    @State private var preparingMaximum = false
    @State private var editingRecipient = false
    @State private var editingAmount = false
    /// The recipient whose scanned or linked request named the amount; the payee set it, so it cannot be edited.
    @State private var fixedAmountRecipient: String?
    @State private var retryingRecovery = false
    @State private var pin = false
    @State private var hasStartedInitialPayment = false
    @State private var automaticPayment = false
    @State private var paymentComplete = false
    @State private var showDetails = false
    @State private var showFullRecipient = false
    @State private var warning: String?
    @State private var confirmedWarnings: Set<String> = []
    @State private var warningContinuation: CheckedContinuation<Bool, Never>?
    @State private var pinContinuation: CheckedContinuation<Bool, Never>?
    @State private var swipeProgress: CGFloat = 0
    @State private var fundingSource: SendFundingSource = .usdt
    /// The user picked USDT in Pay from, so it keeps its own error instead of going on from Spending.
    @State private var isSourcePicked = false
    @State private var showingFundingSources = false
    /// The route Spending pays the recipient over on the selected network; nil when Spending can't pay it.
    @State private var spendingRoute: CrossChainRoutePair?
    /// Spending became unavailable while a quote or send was busy, so the sheet switches to USDT once it ends.
    @State private var fallsBackToUsdt = false
    @State private var spendingMaximumQuote: SparkCrossChainQuote?
    @State private var requotedOnExpiry = false
    @State private var swipeLock = ConfirmSwipeLock()
    @StateObject private var earlierPayments = EarlierPaymentFlow()
    @FocusState private var recipientFocused: Bool

    init(
        session: UsdtSendSession,
        onDetails: @escaping (String) -> Void,
        initialRecipient: String = "",
        initialAmount: String = "",
        embedded: Bool = false,
        hosted: Bool = false,
        paymentContext: ContactPaymentContext? = nil,
        quotePayment: ((String, String, UsdtDestination) async throws -> UsdtQuote)? = nil,
        authenticatePayment: (() async -> Bool)? = nil,
        sendPayment: ((UsdtQuote) async throws -> Void)? = nil,
        onReviewChange: ((Bool) -> Void)? = nil,
        onBack: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil,
        showOnchainPending: ((_ txid: String, _ requestId: PaykitPaymentRequest.ID?) async -> Void)? = nil
    ) {
        self.session = session
        self.onDetails = onDetails
        self.initialRecipient = initialRecipient
        self.initialAmount = initialAmount
        self.embedded = embedded
        self.hosted = hosted
        self.paymentContext = paymentContext
        self.quotePayment = quotePayment
        self.authenticatePayment = authenticatePayment
        self.sendPayment = sendPayment
        self.onReviewChange = onReviewChange
        self.onBack = onBack
        self.onClose = onClose
        self.showOnchainPending = showOnchainPending
        // The app lock rebuilds the view, so a payment swiped before it goes on here with what the user entered. One that
        // failed meanwhile is tried again only from the same start.
        if let payment = session.payment, let entry = payment.entry,
           payment.isRunning || entry.initialRecipient == initialRecipient && entry.initialAmount == initialAmount
        {
            _payment = State(initialValue: payment)
            _recipient = State(initialValue: entry.recipient)
            _amount = State(initialValue: entry.amount)
            _destination = State(initialValue: entry.destination)
            _fundingSource = State(initialValue: entry.fundingSource)
            _isSourcePicked = State(initialValue: entry.isSourcePicked)
            _isMaximumAmount = State(initialValue: entry.isMaximumAmount)
            _fixedAmountRecipient = State(initialValue: entry.fixedAmountRecipient)
            _editingAmount = State(initialValue: true)
            _hasStartedInitialPayment = State(initialValue: true)
            return
        }
        _payment = State(initialValue: UsdtSendPayment())
        _recipient = State(initialValue: initialRecipient)
        _amount = State(initialValue: (try? usdtParseAmount(value: initialAmount)) == 0 ? "" : initialAmount)
        _editingAmount = State(initialValue: !initialRecipient.isEmpty)
        _fixedAmountRecipient = State(
            initialValue: (try? usdtParseAmount(value: initialAmount)).map { $0 > 0 } == true ? initialRecipient : nil
        )
    }

    private var quote: UsdtQuote? {
        get { payment.quote }
        nonmutating set { payment.quote = newValue }
    }

    private var spendingQuote: SparkCrossChainQuote? {
        get { payment.spendingQuote }
        nonmutating set { payment.spendingQuote = newValue }
    }

    private var spendingPayment: BreezSdkSpark.Payment? {
        get { payment.spendingPayment }
        nonmutating set { payment.spendingPayment = newValue }
    }

    private var busy: Bool {
        get { payment.isBusy }
        nonmutating set { payment.isBusy = newValue }
    }

    private var submitted: Bool {
        get { payment.isSubmitted }
        nonmutating set { payment.isSubmitted = newValue }
    }

    private var error: String? {
        get { payment.error }
        nonmutating set { payment.error = newValue }
    }

    private var submissionError: SubmissionFailure? {
        get { payment.submissionError }
        nonmutating set { payment.submissionError = newValue }
    }

    private var paymentRequest: PaykitPaymentRequest? {
        paymentContext?.incomingPaymentRequest
    }

    private var requestNote: String? {
        guard let note = paymentRequest?.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { return nil }
        return note
    }

    private var contact: PubkyContact? {
        guard let key = paymentContext?.publicKey else { return nil }
        return contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, key) }
    }

    private var contactName: String {
        contact?.displayName ?? PubkyPublicKeyFormat.displayTruncated(paymentContext?.publicKey ?? "")
    }

    private var submittedStatus: UsdtTransferStatus? {
        if let spendingPayment {
            return Self.transferStatus(of: spendingPayment)
        }
        return usdt.transfers.first { $0.id == quote?.id }?.status
    }

    /// A Spending payment's state in the USDT send sheet's terms: delivering until the order completes, and the bridge
    /// states for one that failed, waits for a refund or was refunded.
    static func transferStatus(of payment: BreezSdkSpark.Payment) -> UsdtTransferStatus {
        guard payment.status != .failed else { return .failed }
        switch payment.orchestraOrder.map({ SparkCrossChainStatus($0.status) }) {
        case .completed: return .confirmed
        case .failed: return .failed
        case .refundNeeded: return .bridgeNeedsAttention
        case .refunded: return .bridgeRefunded
        case .pending, nil: return .bridging
        }
    }

    /// Spending can pay this sheet's USDT address; never a contact payment, which settles with a USDT payment proof, nor
    /// a request that fixes the amount, which Orchestra's quote would deliver less its fee.
    private var canPayFromSpending: Bool {
        paymentContext == nil && !embedded && quotePayment == nil && sendPayment == nil && !isAmountFixed
    }

    private var fundingSources: [SendFundingSource] {
        canPayFromSpending && spendingRoute != nil && SparkManager.shared.canSendCrossChain ? [.usdt, .spending] : [.usdt]
    }

    private var paysFromSpending: Bool {
        fundingSource == .spending
    }

    /// Whether a payment USDT failed to quote, as with too little USDT, goes on from Spending: only where Spending can
    /// pay, never for a payment to the wallet's own address, and only when the user didn't pick USDT. The address is
    /// compared too, since an error such as a rate limit comes before USDT's own-address check.
    nonisolated static func fallsBackToSpending(
        _ error: Error,
        offersSpending: Bool,
        isSourcePicked: Bool,
        recipient: String = "",
        ownAddress: String = ""
    ) -> Bool {
        guard offersSpending, !isSourcePicked, !(error is CancellationError) else { return false }
        let recipient = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        if !recipient.isEmpty, recipient.caseInsensitiveCompare(ownAddress) == .orderedSame {
            return false
        }
        return (error as? UsdtWalletError).map { $0 != .selfSend } ?? true
    }

    /// Goes on from Spending after USDT failed to quote, dropping the USDT quotes. The amount shown is quoted as typed,
    /// so a USDT maximum that failed to quote again never becomes the whole Spending balance.
    private func continueFromSpending() async throws {
        fundingSource = .spending
        isMaximumAmount = false
        quote = nil
        maximumQuote = nil
        preparedQuote = nil
        error = nil
        try await prepareReview()
    }

    /// Spending is picked but its route is still loading, as after a network switch, so it can't quote yet.
    private var awaitsSpendingRoute: Bool {
        paysFromSpending && spendingRoute == nil
    }

    private var hasReview: Bool {
        quote != nil || spendingQuote != nil
    }

    private var reviewedAmount: UInt64? {
        spendingQuote?.usdtAmount ?? quote?.amount
    }

    private var currentSubmissionFailure: SubmissionFailure? {
        guard let submissionError, submissionError.isCurrent(for: submittedStatus) else { return nil }
        return submissionError
    }

    private var submissionFailed: Bool {
        submittedStatus == .failed || submittedStatus == .replaced
    }

    private var bridgeNeedsAttention: Bool {
        submittedStatus == .bridgeNeedsAttention || submittedStatus == .bridgeFailed
    }

    private var title: String {
        if showingNetworks {
            return t("usdt__receive_network_title")
        }
        if submitted, !busy {
            if submittedStatus == .confirmed {
                return t("usdt__payment_sent")
            }
            if let currentSubmissionFailure {
                return currentSubmissionFailure.title
            }
            if submittedStatus == .bridgeRefunded {
                return t("usdt__deposit_refunded")
            }
            if bridgeNeedsAttention {
                return t("usdt__bridge_attention")
            }
            return t(submissionFailed ? "wallet__send_error_tx_failed" : "usdt__submitted")
        }
        if hasReview || (editingAmount && isAmountFixed) {
            return t(paymentRequest == nil ? "wallet__send_review" : "wallet__payment_request")
        }
        return t(editingAmount ? "usdt__amount" : "usdt__send_title")
    }

    private var isReviewingPayment: Bool {
        paymentContext != nil && settings.isUsdtEnabled && quote != nil && !submitted
    }

    var body: some View {
        Group {
            if !settings.isUsdtEnabled, !submitted {
                UsdtIntroContent(isEnablePrompt: true, onDecline: {
                    if let onClose {
                        onClose()
                    } else {
                        dismiss()
                    }
                }, onEnable: { settings.usdtPreference = .enabled })
            } else if paymentContext?.isInitialSubscriptionPayment == true, submitted, !busy, submittedStatus == .confirmed {
                SubscriptionSuccessView(paymentProofKind: .usdt) {
                    if let onClose {
                        onClose()
                    } else {
                        dismiss()
                    }
                }
                .navigationBarHidden(true)
                .allowSwipeBack(false)
            } else if embedded || hosted {
                content
            } else {
                NavigationStack { content }
            }
        }
        .task(id: "\(scenePhase == .active)-\(submitted)") {
            await viewUpdated()
            guard !Task.isCancelled, scenePhase == .active, submitted else { return }
            if spendingPayment != nil {
                await trackSpendingPayment()
                return
            }
            if busy, let quote {
                if quote.destination == .arbitrum {
                    await usdt.waitForTransfer(quote.id)
                }
                if submittedStatus == .confirmed {
                    Task { await PaykitUsdtPaymentService.shared.reconcile(wallet: usdt) }
                    paymentComplete = true
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
                busy = false
            }
            while !Task.isCancelled, [.pending, .bridging, .bridgeNeedsAttention].contains(submittedStatus) {
                await usdt.refresh()
                guard [.pending, .bridging, .bridgeNeedsAttention].contains(submittedStatus) else { break }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
            await PaykitUsdtPaymentService.shared.reconcile(wallet: usdt)
        }
        .overlay {
            if automaticPayment, busy {
                InitialSubscriptionPaymentProgress()
            }
        }
        .preference(key: SheetBackgroundPreferenceKey.self, value: .gray7)
        .confirmSwipeLock(swipeLock, isSubmittingPayment: session.payment != nil, onLockChange: { _ in })
        .onAppear { usdt.shownSends.insert(viewID) }
        .onDisappear {
            usdt.shownSends.remove(viewID)
            preparedQuote = nil
            resolveWarning(proceed: false)
        }
        .onChange(of: usdt.recoveryGeneration) { _, _ in
            if submissionError?.canRetryRecovery == true {
                submissionError = nil
            }
        }
        .onChange(of: payment.isRunning, initial: true) { _, isRunning in
            // Its error shows here now, so the payment is this view's to edit and try again.
            if !isRunning, session.payment === payment {
                session.payment = nil
            }
        }
        .onChange(of: isReviewingPayment, initial: true) { _, reviewing in
            onReviewChange?(reviewing)
        }
        .onChange(of: busy) { _, isBusy in
            guard !isBusy, fallsBackToUsdt else { return }
            fallsBackToUsdt = false
            selectFundingSource(.usdt, isFallback: true)
        }
        .task(id: "\(recipient)-\(destination)-\(editingAmount)-\(isAmountFixed)-\(SparkManager.shared.canSendCrossChain)") {
            await loadSpendingRoute()
        }
        .task(id: settings.isUsdtEnabled) {
            await viewUpdated()
            if !embedded {
                do { destinations = try await usdt.sendDestinations() }
                catch { Logger.warn("Could not load USDT bridge destinations", context: "UsdtSendView") }
            }
            // Spending may have been picked while the destinations loaded; its fixed amount is quoted from there.
            guard !Task.isCancelled, settings.isUsdtEnabled, !busy, !submitted, !hasReview, maximumQuote == nil, !paysFromSpending,
                  editingAmount, !showingNetworks,
                  !initialRecipient.isEmpty, recipient == initialRecipient, amount == initialAmount, destination == .arbitrum,
                  (try? parsePaykitAmountInput(asset: .usdt, value: amount)) != nil else { return }
            automaticPayment = !hasStartedInitialPayment && paymentContext?.initialUsdtSubscriptionPayment()?.amount.value == amount
            hasStartedInitialPayment = true
            busy = true
            do { quote = try await prepareQuote() }
            catch { self.error = UsdtWalletManager.message(for: error) }
            busy = false
            if automaticPayment, await earlierPayments.hasQuestion(before: app.newOnchainPayment) {
                Logger.info("Opening manual confirmation for first subscription payment: an earlier payment can still go through")
                automaticPayment = false
            }
            if automaticPayment, !Task.isCancelled, quote != nil {
                // PIN navigation can cancel the view task while authorization is awaiting its result.
                Task { @MainActor in try? await confirmPayment() }
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: title, showBackButton: !submitted,
                        action: paymentContext == nil ? nil : AnyView(SendContactHeaderAvatar(publicKey: paymentContext?.publicKey)),
                        topPadding: 28, bottomPadding: 22, dragIndicatorTopPadding: 8, onBack: goBack)
                .disabled(busy)
            if showingNetworks {
                networkPicker
            } else if submitted, !busy {
                submittedContent
            } else if let spendingQuote {
                spendingConfirmation(spendingQuote)
            } else if let quote {
                confirmation(quote)
            } else if editingAmount, isAmountFixed {
                fixedAmountPreparation
            } else if editingAmount {
                amountContent
            } else if editingRecipient {
                manualContent
            } else {
                recipientContent
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if submitted, !busy, submittedStatus == .confirmed {
                PaymentCelebration(isOnchain: true, isReceived: false, confettiColor: .usdtAccent, isUsdt: true)
            }
        }
        .background(Color.gray7)
        .navigationBarHidden(true)
        .navigationDestination(isPresented: $pin) {
            SendPinScreen(onCancel: { resolvePin(verified: false) }, onPinVerified: { resolvePin(verified: true) })
        }
        .onChange(of: pin) { _, isShown in
            if !isShown {
                resolvePin(verified: false)
            }
        }
        .interactiveDismissDisabled(busy || pin)
        .alert(t("common__are_you_sure"), isPresented: .constant(warning != nil), presenting: warning) { _ in
            Button(t("common__cancel"), role: .cancel) { resolveWarning(proceed: false) }
            Button(t("wallet__send_yes")) { resolveWarning(proceed: true) }
        } message: { warning in
            Text(t(warning))
        }
        .earlierPaymentAlert(earlierPayments.alert, of: app.sendStateGeneration)
    }

    private var networkSelector: some View {
        SendSectionView(t("usdt__network")) { networkButton }
    }

    private var networkButton: some View {
        Button { recipientFocused = false; showingNetworks = true } label: {
            HStack(spacing: 8) {
                Image("usdt-network").resizable().scaledToFit().frame(width: 16, height: 16).foregroundColor(.usdtAccent)
                CaptionBText(destination.label, kerning: 0, lineHeight: 13)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 28)
            .background(Color.white01, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white16, lineWidth: 1))
        }
        .disabled(embedded || destinations.count < 2 || busy)
        .accessibilityIdentifier("UsdtNetwork")
    }

    private var networkPicker: some View {
        UsdtNetworkPicker(note: t("usdt__send_network_note")) {
            ForEach(destinations, id: \.self) { item in
                UsdtNetworkRow(title: item.label, selected: destination == item, identifier: "UsdtNetwork-\(item.label)") {
                    showingNetworks = false
                    guard destination != item else { return }
                    destination = item
                    if isMaximumAmount {
                        amount = ""
                    }
                    isMaximumAmount = false
                    maximumQuote = nil
                    quote = nil
                    spendingRoute = nil
                    spendingMaximumQuote = nil
                    spendingQuote = nil
                    error = nil
                    if !recipient.isEmpty, (try? usdtValidateRecipient(value: recipient, destination: item)) == nil {
                        editingAmount = false
                        editingRecipient = true
                    }
                }
            }
        }
    }

    private var recipientContent: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 8) {
                    networkSelector.padding(.bottom, 8)
                    Scanner(
                        accentColor: .usdtAccent,
                        permissionDescription: t("usdt__camera_permission"),
                        onScan: {
                            payload in if let value = payload.string {
                                useRecipient(value)
                            }
                        },
                        onImageSelection: readImage
                    )
                    .frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
                    RectangleButton(
                        icon: "clipboard", iconColor: .usdtAccent, title: t("common__paste"), testID: "UsdtPaste"
                    ) {
                        if let value = UIPasteboard.general.string, !value.isEmpty {
                            _ = ClipboardPromptHistory().recordInspection(
                                changeCount: UIPasteboard.general.changeCount,
                                supportedValue: value.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            useRecipient(value)
                        } else {
                            error = t("wallet__send_clipboard_empty_text")
                        }
                    }
                    RectangleButton(
                        icon: "pencil", iconColor: .usdtAccent, title: t("wallet__recipient_manual"), testID: "UsdtManual"
                    ) { editingRecipient = true }
                    if let error {
                        BodySText(error, textColor: .brandAccent)
                    }
                    BodySText(t("usdt__network_warning"), textColor: .textSecondary).padding(.top, 8)
                }
                .frame(minHeight: geometry.size.height)
            }
        }
    }

    private var manualContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            networkSelector.padding(.bottom, 8)
            CaptionMText(t("wallet__send_to"))
            PaymentAddressInput(
                text: $recipient, isFocused: $recipientFocused,
                placeholder: t("usdt__address"), testIdentifier: "UsdtRecipient"
            )
            if let error {
                BodySText(error, textColor: .brandAccent).accessibilityIdentifier("UsdtError")
            }
            Spacer(minLength: 16)
            CustomButton(title: t("common__continue"), isDisabled: recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                useRecipient(recipient)
            }
            .buttonBottomPadding(isFocused: recipientFocused)
            .accessibilityIdentifier("UsdtRecipientContinue")
        }
        .task { recipientFocused = true }
        .onChange(of: recipient) { _, _ in error = nil }
    }

    /// A fixed amount waits for its quote on the review, since Amount cannot change it.
    private var fixedAmountPreparation: some View {
        VStack(alignment: .leading, spacing: 0) {
            UsdtAmountHeader(amount: amount.isEmpty ? "0" : amount)
                .accessibilityIdentifier("UsdtAmount")
            Spacer(minLength: 0)
            PaymentReviewIllustration(swipeProgress: 0, imageSize: 329)
                .padding(.top, 16).frame(height: 256)
            Spacer(minLength: 0)
            if let error {
                BodySText(error, textColor: .brandAccent).accessibilityIdentifier("UsdtError").padding(.bottom, 16)
                CustomButton(title: t("common__try_again"), variant: .secondary, isDisabled: busy) {
                    await quoteFixedAmount()
                }
                .accessibilityIdentifier("UsdtRetryQuote")
                .padding(.bottom, 16)
            }
            SwipeButton(title: t("wallet__send_swipe"), accentColor: .usdtAccent, isDisabled: true, isLoading: busy) {}
        }
        .accessibilityIdentifier("UsdtConfirmLoading")
    }

    private func quoteFixedAmount() async {
        guard !busy, !hasReview else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await prepareReview()
            // A new review must ask again for warnings accepted on an earlier one.
            showDetails = false
            confirmedWarnings = []
        } catch is CancellationError {
        } catch {
            self.error = quoteErrorMessage(error)
        }
    }

    private var amountContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            UsdtAmountHeader(amount: amount.isEmpty ? "0" : amount)
                .accessibilityIdentifier("UsdtAmount")
            Spacer()
            if let error {
                BodySText(error, textColor: .brandAccent).accessibilityIdentifier("UsdtError").padding(.bottom, 16)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom) {
                    availableBalance
                    Spacer(minLength: 8)
                    amountActions
                }
                VStack(alignment: .leading, spacing: 16) {
                    availableBalance
                    HStack {
                        Spacer(minLength: 0)
                        amountActions
                    }
                }
            }
            .padding(.bottom, 16)
            CustomDivider()
            NumberPad(
                type: .decimal,
                isDisabled: busy || embedded || isAmountFixed,
                onDeleteLongPress: { amount = ""; maximumQuote = nil; spendingMaximumQuote = nil; isMaximumAmount = false; error = nil },
                onPress: enterAmount
            )
            CustomButton(title: t("common__continue"),
                         isDisabled: busy || awaitsSpendingRoute || (try? parsePaykitAmountInput(asset: .usdt, value: amount)) == nil,
                         isLoading: busy && !preparingMaximum, titleKerning: 0, titleLineHeight: 20)
            {
                guard !busy, !hasReview else { return }
                automaticPayment = false
                busy = true
                error = nil
                defer { busy = false }
                do {
                    if paysFromSpending {
                        try await prepareReview()
                    } else {
                        do {
                            if let maximumQuote {
                                let fresh = maximumQuote.expiresAt > UInt64(Date().timeIntervalSince1970) + 5
                                let prepared: UsdtQuote = if fresh {
                                    maximumQuote
                                } else {
                                    try await usdt.quoteMaximum(recipient: recipient, destination: destination)
                                }
                                quote = prepared
                                amount = usdtFormatAmount(amount: prepared.amount)
                            } else {
                                quote = try await prepareQuote()
                            }
                        } catch where Self.fallsBackToSpending(
                            error, offersSpending: fundingSources.contains(.spending), isSourcePicked: isSourcePicked,
                            recipient: recipient, ownAddress: usdt.address
                        ) {
                            try await continueFromSpending()
                        }
                    }
                    showDetails = false
                    confirmedWarnings = []
                } catch is CancellationError {
                } catch {
                    self.error = quoteErrorMessage(error)
                    Logger.warn("Failed to quote USDT: \(quoteErrorMessage(error))", context: "UsdtSendView")
                }
            }
            .accessibilityIdentifier("UsdtReview")
        }
    }

    private var availableBalance: some View {
        VStack(alignment: .leading, spacing: 4) {
            CaptionMText(t("wallet__send_available"), kerning: 1, lineHeight: 18)
            if paysFromSpending {
                MoneyText(sats: Int(clamping: SparkManager.shared.crossChainSendableSats), forceUnit: .bitcoin, size: .bodySSB, symbol: true,
                          enableHide: true, fillsWidth: false, kerning: 0, lineHeight: 20)
            } else {
                BodySSBText(settings.hideBalance ? " • • • • •" : "<accent>$</accent> " + (usdt.balance.map { usdtOverviewAmount($0) } ?? "—"),
                            accentColor: .textSecondary, kerning: 0, lineHeight: 20)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var amountActions: some View {
        HStack(spacing: 8) {
            fundingSourceButton
            if !embedded {
                NumberPadActionButton(
                    text: t("common__max"),
                    titleKerning: 1,
                    titleLineHeight: 18,
                    color: .usdtAccent,
                    disabled: busy || isAmountFixed || awaitsSpendingRoute,
                    isLoading: preparingMaximum
                ) {
                    Task { await useMaximum() }
                }
                .accessibilityIdentifier("UsdtMax")
                networkButton
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var reviewDetailsButton: some View {
        CustomButton(
            title: t(showDetails ? "common__hide_details" : "common__show_details"), size: .small,
            icon: Image(showDetails ? "eye-slash" : "currency-dollar").resizable().frame(width: 16, height: 16)
                .foregroundColor(.usdtAccent), background: Color.white06, showsHighlightShadow: false, titleKerning: 0, titleLineHeight: 13
        ) { showDetails.toggle() }
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("UsdtReviewDetails")
    }

    func confirmation(_ quote: UsdtQuote) -> some View {
        review(amount: quote.amount, showsFeeNote: true) { quoteDetails(quote) }
    }

    private func spendingConfirmation(_ quote: SparkCrossChainQuote) -> some View {
        review(amount: quote.usdtAmount, showsFeeNote: false) { spendingQuoteDetails(quote) }
    }

    private func review(amount: UInt64, showsFeeNote: Bool, @ViewBuilder details: @escaping () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        UsdtAmountHeader(amount: usdtFormatAmount(amount: amount), displayAmount: usdtExactAmount(amount))
                            .contentShape(Rectangle()).onTapGesture(perform: goBack)
                            .allowsHitTesting(!busy && !embedded && !isAmountFixed)
                        if !showDetails, fundingSources.count > 1 || paysFromSpending {
                            // As on Android, the wallet paying shows before the swipe, as after USDT falls back to Spending.
                            fundingSourceButton.frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 16)
                        }
                        Spacer().frame(height: 24)
                        if showDetails {
                            details()
                            if let requestNote {
                                PaymentRequestInvoiceNote(note: requestNote).padding(.top, 16)
                            }
                        } else {
                            if paymentRequest != nil {
                                PaymentRequestSummary(contactName: contactName, note: requestNote, accentColor: .usdtAccent).padding(.bottom, 16)
                            }
                            Spacer(minLength: 0)
                            PaymentReviewIllustration(
                                swipeProgress: busy || paymentComplete ? 1 : swipeProgress,
                                imageSize: 329
                            )
                            .padding(.top, 16).frame(height: 256)
                        }
                        if let error {
                            BodySText(error, textColor: .brandAccent).accessibilityIdentifier("UsdtError")
                        }
                        reviewDetailsButton.padding(.vertical, 24)
                        if showDetails, showsFeeNote {
                            Spacer(minLength: 0)
                            BodySText(t("usdt__fee_note"), textColor: .textSecondary, kerning: 0, lineHeight: 20)
                                .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.bottom, 24)
                        }
                    }
                    .frame(minHeight: geometry.size.height, alignment: .top)
                }
                .id(showDetails)
            }
            SwipeButton(
                title: t("wallet__send_swipe"), accentColor: .usdtAccent, isDisabled: busy,
                isLoading: busy, isSubmitted: submitted || busy, isComplete: paymentComplete, swipeProgress: $swipeProgress
            ) {
                automaticPayment = false
                try await confirmPayment()
                if !submitted {
                    throw CancellationError()
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("UsdtConfirm")
        }
    }

    func quoteDetails(_ quote: UsdtQuote) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                SendSectionView(t("usdt__pay_from"), dividerSpacing: 15, labelKerning: 1, labelLineHeight: 18) {
                    fundingSourceButton
                }
                UsdtDetailCell(title: t("usdt__network"), value: UsdtDestination.arbitrum.label, icon: "usdt-network", minimumValueHeight: 28)
            }
            HStack(alignment: .top, spacing: 16) {
                UsdtDetailCell(title: t("wallet__activity_payment"), value: usdtExactAmount(quote.amount), icon: "user")
                UsdtDetailCell(title: t("wallet__activity_fee"), value: usdtExactAmount(quote.maximumFee), icon: "speed-normal")
            }
            if quote.destination != .arbitrum {
                HStack(alignment: .top, spacing: 16) {
                    UsdtDetailCell(title: t("usdt__recipient_gets"),
                                   value: (quote.bridgeProvider == .orchestra ? "±" : "") + usdtExactAmount(quote.receivedAmount),
                                   icon: "arrow-down-right")
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("UsdtRecipientAmount")
                    UsdtDetailCell(
                        title: t("usdt__maximum_total"),
                        value: usdtExactAmount(quote.amount + quote.maximumFee),
                        icon: "arrow-up-right"
                    )
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("UsdtMaximumTotal")
                }
            }
            if paymentContext != nil {
                SendSectionView(t(paymentRequest?.isMerchantRequest == true ? "wallet__send_to" : "wallet__payment_request_contact")) {
                    HStack(spacing: 4) {
                        if let contact {
                            PubkyContactAvatar(contact: contact, size: 20)
                        }
                        BodySSBText(contactName).lineLimit(1)
                    }
                }
            }
            HStack(alignment: .top, spacing: 16) {
                reviewAddress(quote.recipient)
                if quote.destination != .arbitrum {
                    UsdtDetailCell(title: t("usdt__recipient_network"), value: quote.destination.label, icon: "usdt-network",
                                   alignDividerToBottom: true)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reviewAddress(_ recipient: String) -> some View {
        SendSectionView(t("wallet__activity_address"), dividerSpacing: 15, labelKerning: 1, labelLineHeight: 18,
                        alignDividerToBottom: true)
        {
            BodySSBText(recipient, kerning: 0, lineHeight: 20)
                .lineLimit(showFullRecipient ? nil : 1).truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .contentShape(Rectangle())
                .onTapGesture { showFullRecipient.toggle() }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(t(showFullRecipient ? "common__hide_details" : "common__show_details"))
                .accessibilityIdentifier("UsdtReviewAddress")
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func spendingQuoteDetails(_ quote: SparkCrossChainQuote) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                SendSectionView(t("usdt__pay_from"), dividerSpacing: 15, labelKerning: 1, labelLineHeight: 18) {
                    fundingSourceButton
                }
                UsdtDetailCell(title: t("usdt__network"), value: quote.destination.label, icon: "usdt-network", minimumValueHeight: 28)
            }
            HStack(alignment: .top, spacing: 16) {
                UsdtDetailCell(title: t("wallet__activity_payment"), value: usdtExactAmount(quote.usdtAmount), icon: "user")
                SendSectionView(t("wallet__activity_fee"), dividerSpacing: 15, labelKerning: 1, labelLineHeight: 18) {
                    HStack(spacing: 4) {
                        Image("speed-normal").resizable().scaledToFit().frame(width: 16, height: 16).foregroundColor(.usdtAccent)
                        BodySSBText(usdtExactAmount(quote.fee), kerning: 0.4, lineHeight: 20)
                        if quote.sourceTransferFeeSats > 0 {
                            BodySSBText("+", kerning: 0.4, lineHeight: 20)
                            MoneyText(sats: Int(clamping: quote.sourceTransferFeeSats), forceUnit: .bitcoin, size: .bodySSB, symbol: true,
                                      fillsWidth: false, kerning: 0.4, lineHeight: 20)
                        }
                    }
                    .frame(minHeight: 20, alignment: .leading)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("UsdtSpendingFee")
            }
            HStack(alignment: .top, spacing: 16) {
                UsdtDetailCell(title: t("usdt__recipient_gets"), value: "±" + usdtExactAmount(quote.estimatedOut), icon: "arrow-down-right")
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("UsdtRecipientAmount")
                SendSectionView(t("usdt__spending_debit"), dividerSpacing: 15, labelKerning: 1, labelLineHeight: 18) {
                    HStack(spacing: 4) {
                        Image("arrow-up-right").resizable().scaledToFit().frame(width: 16, height: 16).foregroundColor(.usdtAccent)
                        MoneyText(sats: Int(clamping: quote.totalDebitSats), forceUnit: .bitcoin, size: .bodySSB, symbol: true,
                                  fillsWidth: false, kerning: 0.4, lineHeight: 20)
                    }
                    .frame(minHeight: 20, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("UsdtSpendingDebit")
            }
            reviewAddress(quote.recipient)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var fundingSourceButton: some View {
        NumberPadActionButton(
            text: paysFromSpending ? t("wallet__spending__title") : "USDT",
            trailingImageName: fundingSources.count > 1 ? "chevron-down" : nil,
            titleKerning: 1,
            titleLineHeight: 18,
            color: paysFromSpending ? .purpleAccent : .usdtAccent,
            variant: .secondary,
            disabled: fundingSources.count < 2 || busy
        ) {
            showingFundingSources = true
        }
        .accessibilityIdentifier("UsdtPayFrom")
        .popover(isPresented: $showingFundingSources, arrowEdge: .bottom) {
            SendFundingSourceMenu(
                options: [
                    SendFundingSourceOption(source: .usdt, label: "USDT", icon: "tether-circle", color: .usdtAccent,
                                            balance: .usdt(usdt.balance), isEnabled: true),
                    SendFundingSourceOption(source: .spending, label: t("wallet__spending__title"), icon: "ln", color: .purpleAccent,
                                            balance: .sats(SparkManager.shared.crossChainSendableSats),
                                            isEnabled: fundingSources.contains(.spending)),
                ],
                selected: fundingSource
            ) { source in
                showingFundingSources = false
                isSourcePicked = source == .usdt
                selectFundingSource(source)
            }
            .presentationCompactAdaptation(.popover)
            .presentationBackground(Color.gray6)
        }
    }

    private var submittedContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let reviewedAmount {
                UsdtAmountHeader(amount: usdtFormatAmount(amount: reviewedAmount), displayAmount: usdtOverviewAmount(reviewedAmount))
                    .padding(.bottom, 32)
            }
            if let currentSubmissionFailure {
                BodyMText(currentSubmissionFailure.message, textColor: .textSecondary)
            } else if submittedStatus == .bridgeRefunded {
                BodyMText(t(spendingPayment == nil ? "usdt__bridge_refunded_description" : "usdt__spending_refunded_description"),
                          textColor: .textSecondary)
            } else if submittedStatus != .confirmed {
                BodyMText(t(bridgeNeedsAttention ? "usdt__bridge_attention" : submissionFailed ? "usdt__send_failed_description"
                              : quote?.destination == .arbitrum ? "usdt__submitted_description" : "usdt__bridge_submitted_description"),
                textColor: .textSecondary)
            }
            Spacer(minLength: 16)
            if submittedStatus == .confirmed {
                Image("check").resizable().aspectRatio(contentMode: .fit)
                    .frame(width: 256, height: 256).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("UsdtSendSuccess")
            } else if !submissionFailed, !bridgeNeedsAttention, submittedStatus != .bridgeRefunded {
                HourglassLoadingView()
            }
            Spacer(minLength: 16)
            if currentSubmissionFailure?.canRetryRecovery == true, submittedStatus == .pending {
                CustomButton(title: t("common__retry"), variant: .secondary, isDisabled: retryingRecovery, shouldExpand: true) {
                    Task { await retryRecovery() }
                }
                .accessibilityIdentifier("UsdtRetryRecovery")
                .padding(.bottom, 16)
            }
            HStack(spacing: 16) {
                CustomButton(title: t("wallet__send_details"), variant: .secondary, isDisabled: !hasReview, shouldExpand: true,
                             titleKerning: 0, titleLineHeight: 20)
                {
                    if let spendingPayment {
                        await showSpendingActivity(spendingPayment.id)
                    } else if let quote {
                        onDetails(quote.id)
                    }
                }
                CustomButton(title: t("common__close"), shouldExpand: true, titleKerning: 0, titleLineHeight: 20) {
                    if let onClose {
                        onClose()
                    } else {
                        dismiss()
                    }
                }
            }
        }
        // The outcome is on screen now, so the journal can close or mark it seen; a kill before this keeps the retry hold.
        .task(id: spendingPayment?.id) {
            guard let spendingPayment, let recipient = payment.unfinishedSpendingRecipient else { return }
            payment.unfinishedSpendingRecipient = nil
            await SparkManager.shared.finishCrossChainSend(spendingPayment, recipient: recipient)
        }
    }

    private func useRecipient(_ value: String) {
        guard !editingAmount, !hasReview, !submitted else { return }
        do {
            let request: UsdtPaymentRequest = if value.contains(":") {
                try usdtParsePaymentRequest(value: value)
            } else {
                try UsdtPaymentRequest(recipient: usdtValidateRecipient(value: value, destination: destination), amount: nil, chainId: nil)
            }
            if request.chainId != nil {
                destination = .arbitrum
            }
            fixedAmountRecipient = Self.fixedAmountRecipient(
                recipient: request.recipient,
                requestedAmount: request.amount,
                fixedRecipient: fixedAmountRecipient
            )
            recipient = request.recipient
            if let requestedAmount = request.amount {
                amount = requestedAmount == 0 ? "" : usdtFormatAmount(amount: requestedAmount)
            }
        } catch { self.error = UsdtWalletManager.message(for: error); return }
        maximumQuote = nil
        spendingMaximumQuote = nil
        isMaximumAmount = false
        recipientFocused = false
        editingAmount = true
        error = nil
        if isAmountFixed {
            // Spending never pays a fixed amount, so it is quoted from USDT.
            fundingSource = .usdt
            spendingQuote = nil
            Task { await quoteFixedAmount() }
        }
    }

    private var isAmountFixed: Bool {
        fixedAmountRecipient != nil
    }

    /// The recipient whose request fixes the amount. A positive requested amount fixes it for that recipient.
    /// Continuing with the same recipient and no amount, as after Back from review, keeps it; any other recipient clears it.
    static func fixedAmountRecipient(recipient: String, requestedAmount: UInt64?, fixedRecipient: String?) -> String? {
        if let requestedAmount {
            return requestedAmount > 0 ? recipient : nil
        }
        return fixedRecipient?.caseInsensitiveCompare(recipient) == .orderedSame ? fixedRecipient : nil
    }

    private func readImage(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            let payload = try await QRCodeImageDecoder.decode(item)
            guard let value = payload.string else { throw QRCodeImageDecoderError.noQRCode }
            useRecipient(value)
        } catch is CancellationError {
        } catch QRCodeImageDecoderError.invalidImage {
            error = t("other__qr_error_load_image")
        } catch {
            self.error = t("other__qr_error_process_image")
        }
    }

    private func goBack() {
        guard !busy else { return }
        if showingNetworks {
            showingNetworks = false; return
        }
        if let onBack, embedded || (hosted && !hasReview) {
            onBack(); return
        }
        if hasReview, isAmountFixed {
            // Amount cannot change the fixed amount, so Back leaves it as well.
            quote = nil
            spendingQuote = nil
            if let onBack, hosted {
                onBack(); return
            }
            editingAmount = false; editingRecipient = true
        } else if hasReview {
            quote = nil
            spendingQuote = nil
        } else if editingAmount {
            editingAmount = false; editingRecipient = true
        } else if editingRecipient {
            editingRecipient = false
        } else {
            dismiss()
        }
        error = nil
    }

    private func prepareQuote() async throws -> UsdtQuote {
        if let preparedQuote, preparedQuote.matches(recipient: recipient, amount: amount, destination: destination, sender: usdt.address) {
            return preparedQuote.quote
        }
        preparedQuote = nil
        let sender = usdt.address
        let result: UsdtQuote = if let quotePayment {
            try await quotePayment(recipient, amount, destination)
        } else {
            try await usdt.quote(recipient: recipient, amount: amount, destination: destination)
        }
        preparedQuote = UsdtPreparedQuote(quote: result, amount: amount, sender: sender)
        return result
    }

    private func useMaximum() async {
        guard !busy, !embedded else { return }
        busy = true
        preparingMaximum = true
        preparedQuote = nil
        error = nil
        defer { busy = false; preparingMaximum = false }
        do {
            if paysFromSpending {
                let prepared = try await prepareSpendingQuote(maximum: true)
                spendingMaximumQuote = prepared
                isMaximumAmount = true
                amount = usdtFormatAmount(amount: prepared.usdtAmount)
            } else {
                do {
                    let prepared = try await usdt.quoteMaximum(recipient: recipient, destination: destination)
                    maximumQuote = prepared
                    isMaximumAmount = true
                    amount = usdtFormatAmount(amount: prepared.amount)
                } catch where Self.fallsBackToSpending(
                    error, offersSpending: fundingSources.contains(.spending), isSourcePicked: isSourcePicked,
                    recipient: recipient, ownAddress: usdt.address
                ) {
                    // As with a typed amount, Max goes on from Spending when USDT can't quote it, unless USDT was picked.
                    fundingSource = .spending
                    maximumQuote = nil
                    isMaximumAmount = false
                    let prepared = try await prepareSpendingQuote(maximum: true)
                    spendingMaximumQuote = prepared
                    isMaximumAmount = true
                    amount = usdtFormatAmount(amount: prepared.usdtAmount)
                }
            }
        } catch is CancellationError {
        } catch { self.error = quoteErrorMessage(error) }
    }

    private func enterAmount(_ key: String) {
        guard !busy else { return }
        let updated = NumberPadInputHandler.handleInput(key: key, current: amount, maxLength: 21, maxDecimals: 6)
        guard updated != amount else { return }
        maximumQuote = nil
        spendingMaximumQuote = nil
        isMaximumAmount = false
        amount = updated
        error = nil
    }

    private func confirmPayment() async throws {
        guard hasReview, !busy, !submitted else { return }
        try await askAboutEarlierPayment()
        let warnings = if let spendingQuote {
            spendingWarnings(spendingQuote)
        } else if let quote {
            usdtWarnings(quote)
        } else {
            [String]()
        }
        // The swipe stays completed while each warning or the PIN is open; cancelling one resets it.
        for next in warnings where !confirmedWarnings.contains(next) {
            let proceed = await withCheckedContinuation { continuation in
                warningContinuation = continuation
                warning = next
            }
            guard proceed else { throw CancellationError() }
            confirmedWarnings.insert(next)
        }
        try await authenticateAndSend()
    }

    /// Asks before a contact is paid whom an earlier payment from Savings may still reach.
    private func askAboutEarlierPayment() async throws {
        guard let paymentContext, let paymentRequests else { return }
        var payment = app.newOnchainPayment
        payment.recipientName = contact?.displayName
        try await earlierPayments.check(payment, request: paymentContext.incomingPaymentRequest, review: EarlierPaymentFlow.Review(
            authorize: { try await $0.authorize(isApproved: $1, requests: paymentRequests, proofs: .shared) },
            toast: {
                app.toast(type: $0, title: t("wallet__send_again_title"), description: $1, accessibilityIdentifier: "SendAgainToast")
            },
            contactName: { contactsManager.name(ofAny: $0) },
            amountText: { currency.bitcoinAmountText(sats: $0) },
            isPaid: { allowances?.hasSentPayment($0) == true && allowances?.isPayingAutomatically($0) != true },
            authenticate: {
                guard try await authenticate() else { throw CancellationError() }
            },
            ensureIsCurrent: {
                guard app.ownsContactPaymentContext(paymentContext) else { throw CancellationError() }
            },
            showPending: { await showOnchainPending?($0, $1) },
            showActivity: { activity in
                navigation.navigate(.activityDetail(.onchain(activity)))
                onClose?()
            },
            close: { onClose?() }
        ))
    }

    private func usdtWarnings(_ quote: UsdtQuote) -> [String] {
        var warnings: [String] = []
        if let balance = usdt.balance, quote.amount > balance / 2 {
            warnings.append("wallet__send_dialog2_usdt")
        }
        if settings.warnWhenSendingOver100, quote.amount > 100_000_000 {
            warnings.append("wallet__send_dialog1")
        }
        if quote.totalCost > 10_000_000 {
            warnings.append("wallet__send_dialog4")
        }
        if quote.totalCost > quote.amount / 2 {
            warnings.append("wallet__send_dialog3")
        }
        return warnings
    }

    private func spendingWarnings(_ quote: SparkCrossChainQuote) -> [String] {
        Self.spendingWarnings(quote, spendingBalanceSats: SparkManager.shared.balanceSats, warnsOver100: settings.warnWhenSendingOver100)
    }

    /// The regular Spending send's warnings: the balance one in the sats Spending loses, transfer fee included, and the
    /// amount and fee ones in USDT, Orchestra's fee against the USDT amount, so they never wait on a rate.
    static func spendingWarnings(_ quote: SparkCrossChainQuote, spendingBalanceSats: UInt64, warnsOver100: Bool) -> [String] {
        spendingWarnings(
            debitSats: quote.totalDebitSats,
            spendingBalanceSats: spendingBalanceSats,
            warnsOver100: warnsOver100,
            feeUsdt: quote.fee,
            amountUsdt: quote.usdtAmount
        )
    }

    static func spendingWarnings(
        debitSats: UInt64,
        spendingBalanceSats: UInt64,
        warnsOver100: Bool,
        feeUsdt: UInt64,
        amountUsdt: UInt64
    ) -> [String] {
        var warnings: [String] = []
        if debitSats > spendingBalanceSats / 2 {
            warnings.append("wallet__send_dialog2")
        }
        if warnsOver100, amountUsdt > 100_000_000 {
            warnings.append("wallet__send_dialog1")
        }
        if feeUsdt > 10_000_000 {
            warnings.append("wallet__send_dialog4")
        }
        if feeUsdt > 0, feeUsdt > amountUsdt / 2 {
            warnings.append("wallet__send_dialog3")
        }
        return warnings
    }

    private func resolveWarning(proceed: Bool) {
        warningContinuation?.resume(returning: proceed)
        warningContinuation = nil
        warning = nil
    }

    private func resolvePin(verified: Bool) {
        pinContinuation?.resume(returning: verified)
        pinContinuation = nil
        pin = false
    }

    private func authenticateAndSend() async throws {
        guard !busy, try await authenticate() else { return }
        await send()
    }

    /// Asks for the PIN or biometrics when payments need them. A PIN that was not given throws, which resets the swipe.
    private func authenticate() async throws -> Bool {
        if let authenticatePayment {
            busy = true
            let authorized = await authenticatePayment()
            busy = false
            return authorized && !Task.isCancelled
        }
        guard settings.requirePinForPayments && settings.pinEnabled else { return true }
        guard settings.useBiometrics && BiometricAuth.isAvailable else {
            let verified = await withCheckedContinuation { continuation in
                pinContinuation = continuation
                pin = true
            }
            guard verified else { throw CancellationError() }
            return true
        }
        busy = true
        let result = await BiometricAuth.authenticate()
        busy = false
        switch result {
        case .success: return true
        case .cancelled: return false
        case let .failed(message):
            error = message
            return false
        }
    }

    struct SubmissionFailure {
        let title: String
        let message: String
        let transferStatus: UsdtTransferStatus?
        let canRetryRecovery: Bool
        let isDeadlineExpiry: Bool

        func isCurrent(for status: UsdtTransferStatus?) -> Bool {
            guard let status, status != .confirmed else { return false }
            return status == transferStatus || (isDeadlineExpiry && transferStatus == .pending && status == .failed)
        }
    }

    static func submissionFailure(for error: Error, transferStatus: UsdtTransferStatus? = nil, isRecoveryAttempt: Bool = false) -> SubmissionFailure {
        let isDeadlineExpiry = if case UsdtError.SubmissionDeadlineExpired = error {
            true
        } else {
            false
        }
        let title = isDeadlineExpiry ? t("wallet__payment_request_expired") : t("common__error")
        let message = if error is UsdtError {
            UsdtWalletManager.message(for: error)
        } else {
            (error as? LocalizedError)?.errorDescription ?? UsdtWalletManager.message(for: error)
        }
        let canRetryRecovery = if case UsdtError.BackupUnavailable = error {
            true
        } else {
            isRecoveryAttempt
        }
        return SubmissionFailure(
            title: title,
            message: message,
            transferStatus: transferStatus,
            canRetryRecovery: canRetryRecovery,
            isDeadlineExpiry: isDeadlineExpiry
        )
    }

    private func retryRecovery() async {
        guard let quote, submitted, !retryingRecovery, submittedStatus == .pending else { return }
        retryingRecovery = true
        defer { retryingRecovery = false }
        do {
            try await usdt.retryTransfer(quote.id)
        } catch {
            submissionError = Self.submissionFailure(for: error, transferStatus: submittedStatus, isRecoveryAttempt: true)
        }
    }

    private func send() async {
        guard hasReview, !busy else { return }
        if let running = session.payment, running !== payment, running.isRunning {
            // This review opened while an earlier view of the sheet still paid, so it goes on with that payment.
            payment = running
            return
        }
        payment.entry = UsdtSendPayment.Entry(
            initialRecipient: initialRecipient, initialAmount: initialAmount, recipient: recipient, amount: amount,
            destination: destination, fundingSource: fundingSource, isSourcePicked: isSourcePicked,
            isMaximumAmount: isMaximumAmount, fixedAmountRecipient: fixedAmountRecipient
        )
        session.payment = payment
        if spendingQuote != nil {
            await sendFromSpending()
            return
        }
        guard let quote, !busy else { return }
        let paymentActivity = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(paymentActivity) }
        busy = true
        error = nil
        submissionError = nil
        maximumQuote = nil
        preparedQuote = nil
        defer {
            if !submitted {
                busy = false
            }
        }
        // A Spending send whose outcome is unknown may still reach a recipient, so no USDT payment starts meanwhile.
        if let hold = await SparkManager.shared.crossChainSendHold(recipient: quote.recipient) {
            error = SparkCrossChain.message(for: hold)
            self.quote = nil
            return
        }
        await earlierPayments.notePaidAnyway(app.newOnchainPayment, request: paymentContext?.incomingPaymentRequest)
        do {
            if let sendPayment {
                try await sendPayment(quote)
            } else {
                try await usdt.send(quote, sendID: session.id)
            }
            submitted = true
            Task { await PaykitUsdtPaymentService.shared.reconcile(wallet: usdt) }
        } catch is CancellationError {
            if !usdt.transfers.contains(where: { $0.id == quote.id }) {
                earlierPayments.takeBackNote()
            }
        } catch {
            if let transfer = usdt.transfers.first(where: { $0.id == quote.id }) {
                submitted = true
                // A durable pending row prevents another send, but does not prove broadcast succeeded.
                submissionError = Self.submissionFailure(for: error, transferStatus: transfer.status)
                busy = false
            } else {
                earlierPayments.takeBackNote()
                self.error = Self.submissionFailure(for: error).message
                self.quote = nil
            }
            Logger.warn("Failed to send USDT: \(UsdtWalletManager.message(for: error))", context: "UsdtSendView")
        }
    }

    // MARK: Spending

    private static let spendingRouteRetryDelay: Duration = .seconds(2)
    private static let spendingRouteMaxRetryDelay: Duration = .seconds(30)

    private func quoteErrorMessage(_ error: Error) -> String {
        paysFromSpending ? SparkCrossChain.message(for: error) : UsdtWalletManager.message(for: error)
    }

    /// A task can begin while SwiftUI still updates the view, which can miss what changes in the payment until it is done: a
    /// payment that went out would show as being sent for good.
    private func viewUpdated() async {
        await Task.yield()
    }

    /// Finds the route Spending pays the recipient over on the selected network; without one, the sheet pays from USDT.
    /// A lookup that fails, as while offline, pays from USDT meanwhile and is tried again until it answers, so Spending
    /// is offered once it can pay.
    private func loadSpendingRoute() async {
        guard !submitted else { return }
        guard canPayFromSpending, editingAmount, !recipient.isEmpty, SparkManager.shared.canSendCrossChain else {
            spendingRoute = nil
            fallBackToUsdt()
            return
        }
        spendingRoute = nil
        var retryDelay = Self.spendingRouteRetryDelay
        let route: CrossChainRoutePair?
        while true {
            do {
                route = try await SparkManager.shared.crossChainRoute(recipient: recipient, destination: destination)
                break
            } catch is CancellationError {
                return
            } catch {
                Logger.warn("Could not load the Spending route for a USDT address: \(error)", context: "UsdtSendView")
                guard !Task.isCancelled, !submitted else { return }
                fallBackToUsdt()
                do { try await Task.sleep(for: retryDelay) } catch { return }
                guard !submitted else { return }
                retryDelay = min(retryDelay * 2, Self.spendingRouteMaxRetryDelay)
            }
        }
        guard !Task.isCancelled, !submitted else { return }
        spendingRoute = route
        if route == nil {
            fallBackToUsdt()
        } else {
            fallsBackToUsdt = false
        }
    }

    /// Pays from USDT; while a quote or send is busy, once it ends.
    private func fallBackToUsdt() {
        if busy, paysFromSpending {
            fallsBackToUsdt = true
        } else {
            selectFundingSource(.usdt, isFallback: true)
        }
    }

    /// Switches the source the payment is paid from, dropping its quotes; a review is quoted again from the new source.
    /// A fallback, when Spending can no longer pay, keeps an error shown, as a failed send's, and then quotes nothing
    /// until the user tries again.
    private func selectFundingSource(_ source: SendFundingSource, isFallback: Bool = false) {
        guard source != fundingSource, !busy, !submitted else { return }
        // A fixed amount waits on its quote, so it is quoted again from the new source as a review is.
        let wasReviewing = hasReview || (editingAmount && isAmountFixed)
        fundingSource = source
        quote = nil
        spendingQuote = nil
        maximumQuote = nil
        spendingMaximumQuote = nil
        preparedQuote = nil
        if isFallback {
            // Spending can no longer pay: a review, its Pay from maybe hidden, is never quoted again from USDT unseen,
            // so the user continues from USDT themselves. A shown error, as a failed send's, stays.
            if wasReviewing, error == nil {
                error = SparkCrossChain.message(for: SparkCrossChainError.routeUnavailable)
            }
        } else {
            error = nil
        }
        if isMaximumAmount {
            amount = ""
            isMaximumAmount = false
            return
        }
        guard wasReviewing, !isFallback else { return }
        Task { await requote() }
    }

    private func requote() async {
        // The user may have gone back, or paid, before this ran.
        guard !busy, !hasReview, editingAmount, !submitted else { return }
        busy = true
        defer { busy = false }
        do {
            try await prepareReview()
            confirmedWarnings = []
        } catch is CancellationError {
        } catch {
            self.error = quoteErrorMessage(error)
        }
    }

    /// Quotes the review from the selected source. A Spending maximum reuses its quote while it holds.
    private func prepareReview() async throws {
        guard paysFromSpending else {
            quote = try await prepareQuote()
            return
        }
        requotedOnExpiry = false
        if isMaximumAmount, let spendingMaximumQuote,
           spendingMaximumQuote.matches(recipient: recipient, usdtAmount: nil, destination: destination),
           spendingMaximumQuote.fitsBalance(SparkManager.shared.crossChainSendableSats)
        {
            spendingQuote = spendingMaximumQuote
            return
        }
        let prepared = try await prepareSpendingQuote(maximum: isMaximumAmount)
        spendingQuote = prepared
        if prepared.isMaximum {
            spendingMaximumQuote = prepared
            amount = usdtFormatAmount(amount: prepared.usdtAmount)
        }
    }

    /// Quotes the typed USDT amount from Spending, converted to sats at the rate the amount header shows; a maximum
    /// quotes the whole balance. A quote whose route went, or that Spending stopped paying from, while it was
    /// quoted ends as cancelled.
    private func prepareSpendingQuote(maximum: Bool) async throws -> SparkCrossChainQuote {
        guard let route = spendingRoute else { throw SparkCrossChainError.routeUnavailable }
        let prepared: SparkCrossChainQuote
        if maximum {
            prepared = try await SparkManager.shared.prepareCrossChainSend(
                recipient: recipient, route: route, destination: destination, usdtAmount: nil, amountSats: nil
            )
        } else {
            let usdtAmount = try usdtParseAmount(value: amount.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."))
            guard let sats = SparkCrossChain.sats(usdtAtomic: usdtAmount, rate: currency.paykitRate) else {
                throw PaykitAmountError.rateUnavailable
            }
            prepared = try await SparkManager.shared.prepareCrossChainSend(
                recipient: recipient, route: route, destination: destination, usdtAmount: usdtAmount, amountSats: sats
            )
        }
        guard paysFromSpending, spendingRoute == route else { throw CancellationError() }
        return prepared
    }

    private func sendFromSpending() async {
        guard let spendingQuote, !busy else { return }
        let paymentActivity = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(paymentActivity) }
        busy = true
        error = nil
        spendingMaximumQuote = nil
        defer {
            if !submitted {
                busy = false
            }
        }
        // A USDT payment to this recipient that is still pending may deliver too, so Spending doesn't pay meanwhile.
        do {
            if try await usdt.hasPendingSend(to: spendingQuote.recipient) {
                error = t("usdt__error_pending")
                self.spendingQuote = nil
                return
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = UsdtWalletManager.message(for: error)
            return
        }
        await earlierPayments.notePaidAnyway(app.newOnchainPayment, request: paymentContext?.incomingPaymentRequest)
        // A send that may have gone out stays in the journal
        defer {
            if !submitted, SparkManager.pendingCrossChainSend == nil {
                earlierPayments.takeBackNote()
            }
        }
        do {
            spendingPayment = try await SparkManager.shared.sendCrossChain(spendingQuote, sendID: session.id)
            payment.unfinishedSpendingRecipient = spendingQuote.recipient
            submitted = true
        } catch is CancellationError {
        } catch SparkCrossChainError.quoteExpired where !requotedOnExpiry {
            // One automatic requote; the swipe resets so the new fee gets its own warnings and authentication.
            requotedOnExpiry = true
            confirmedWarnings = []
            do {
                let requoted = try await prepareSpendingQuote(maximum: spendingQuote.isMaximum)
                self.spendingQuote = requoted
                if requoted.isMaximum {
                    amount = usdtFormatAmount(amount: requoted.usdtAmount)
                }
                error = t("usdt__error_quote_refreshed")
            } catch is CancellationError {
                self.spendingQuote = nil
            } catch {
                self.spendingQuote = nil
                self.error = SparkCrossChain.message(for: error)
            }
        } catch {
            self.spendingQuote = nil
            self.error = if case SparkCrossChainError.quoteExpired = error {
                t("usdt__error_expired")
            } else {
                SparkCrossChain.message(for: error)
            }
            Logger.warn("Failed to pay a USDT address from Spending: \(error)", context: "UsdtSendView")
        }
    }

    /// Follows a submitted Spending payment until its order completes, fails or is refunded; Orchestra refunds a
    /// failed order itself.
    private func trackSpendingPayment() async {
        guard let id = spendingPayment?.id else { return }
        if busy {
            if submittedStatus == .confirmed {
                paymentComplete = true
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            busy = false
        }
        while !Task.isCancelled, [.bridging, .bridgeNeedsAttention].contains(submittedStatus) {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            do {
                let fetched = try await SparkManager.shared.crossChainPayment(id: id)
                guard !Task.isCancelled else { return }
                spendingPayment = Self.latestPayment(spendingPayment, fetched: fetched)
            } catch is CancellationError {
                return
            } catch {
                Logger.warn("Could not read the Spending payment '\(id)': \(error)", context: "UsdtSendView")
            }
        }
    }

    /// The payment to show when a poll returns `fetched`: a settled one (delivered, failed or refunded) is never
    /// replaced by an older read of it that is still delivering.
    static func latestPayment(_ current: BreezSdkSpark.Payment?, fetched: BreezSdkSpark.Payment) -> BreezSdkSpark.Payment {
        let settled: Set<UsdtTransferStatus> = [.confirmed, .failed, .bridgeRefunded]
        guard let current, current.id == fetched.id, settled.contains(transferStatus(of: current)),
              !settled.contains(transferStatus(of: fetched))
        else { return fetched }
        return current
    }

    private func showSpendingActivity(_ paymentId: String) async {
        guard let activity = try? await CoreService.shared.activity.getActivity(id: paymentId) else {
            // Its row saves again at the next refresh.
            app.toast(type: .error, title: t("wallet__activity_details_unavailable"))
            return
        }
        navigation.navigate(.activityDetail(activity))
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }
}
