import BitkitCore
import SwiftUI

struct SendConfirmationView: View {
    @ObservedObject private var onchain = OnchainReadinessSource.shared
    private static let providerKeyLength = 12

    @Environment(PaykitPaymentRequestManager.self) private var paykitPaymentRequestManager
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var activityList: ActivityListViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @EnvironmentObject var tagManager: TagManager
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(PaykitAllowanceManager.self) private var allowances: PaykitAllowanceManager?
    @EnvironmentObject private var navigation: NavigationViewModel

    @Binding var navigationPath: [SendRoute]
    @Binding var isSubmittingPayment: Bool
    let hwSend: HwSendCoordinator
    let requestPinCheck: () async -> Bool
    let prepareIncomingPaymentRequest: () async throws -> Void
    let routingCacheResetAttempted: Bool
    var preparingRequest: PaykitPaymentRequest?
    @Binding var isAmountReviewRequired: Bool
    var amountIsRoot = false
    /// True while the send sheet is still loading the fee rate and choosing the funding source.
    var isSetupPending = false
    /// Tells the sheet when a running swipe holds this screen, so its drag waits too.
    var onLockChange: (Bool) -> Void = { _ in }
    var onRunChange: (Bool) -> Void = { _ in }
    /// False once a link took Send over from this review.
    var ownsSend: () -> Bool = { true }
    @StateObject var earlierPayments = EarlierPaymentFlow()

    @State private var showDetails = false
    @State private var routedIncomingRequestId: PaykitPaymentRequest.ID?
    /// Set when Confirm picks a request's source itself, so that switch isn't routed twice.
    @State private var skipNextSourceReroute = false
    @State private var refusedRouteSource: WalletType?
    @State private var hasShownAmountReview = false
    @State private var showingBiometricError = false
    @State private var biometricErrorMessage = ""
    @State private var transactionFee: Int = 0
    @State private var feeCalculationId = 0
    @State private var currentWarning: WarningType?
    @State private var pendingWarnings: [WarningType] = []
    @State private var warningContinuation: CheckedContinuation<Bool, Error>?
    @State private var swipeProgress: CGFloat = 0
    @State private var hasStartedAutomaticPayment = false
    @State private var requiresPaymentConfirmation = false
    @State private var walletSwitchContext: ConfirmationContext?
    @State private var walletSwitchRun: WalletSwitchRun?
    @State private var manualCoinsRequestedContext: ConfirmationContext?
    @State private var isPreparingDirectOnchainSend = false
    @State private var directSelectionId = 0
    /// The hardware wallet Confirm switched to because Savings could not pay the fixed amount.
    @State private var savingsFallbackWalletId: String?
    @State private var onchainFeeCalculationId: Int?
    @State private var presentationID: UUID?
    @State private var retainedOrdinarySignedTx: HwFundingSignedTx?
    @State private var feeReapproval: FeeReapproval?

    /// The prepared transaction a swipe was refused for because it pays a higher mining fee than was shown, with the
    /// payment it was prepared for. The next swipe approves its actual fee and sends that same transaction.
    struct FeeReapproval: Equatable {
        let candidateTxid: String
        let address: String
        let requestedSats: UInt64
        let isMaxAmount: Bool
        let feeRate: UInt32
        let utxos: [OnchainUtxo]?
        let recipientAmountSats: UInt64
        let miningFeeSats: UInt64

        init(_ increased: OnchainSendFeeIncreased, address: String, requestedSats: UInt64, isMaxAmount: Bool, feeRate: UInt32,
             utxos: [OnchainUtxo]?)
        {
            candidateTxid = increased.candidateTxid
            self.address = address
            self.requestedSats = requestedSats
            self.isMaxAmount = isMaxAmount
            self.feeRate = feeRate
            self.utxos = utxos
            recipientAmountSats = increased.recipientAmountSats
            miningFeeSats = increased.miningFeeSats
        }

        /// It delivers another amount than the user confirmed, as a send of everything can.
        var hasOtherAmount: Bool {
            recipientAmountSats != requestedSats
        }

        /// Whether the payment on screen is still the one this transaction was prepared for.
        func covers(address: String, amountSats: UInt64, feeRate: UInt32?, utxos: [OnchainUtxo]?) -> Bool {
            self.address == address && recipientAmountSats == amountSats && self.feeRate == feeRate && self.utxos == utxos
        }
    }

    @State private var screenVisit = ConfirmScreenVisit()
    @State private var swipeLock = ConfirmSwipeLock()
    @State private var hasShown = false
    /// Why an allowance left the request under review to the user.
    @State private var heldRequestNote: String?
    /// Why no fee is shown at the selected rate, with the rate that works.
    @State private var feeRefusal: OnchainRefusal?

    private struct WalletSwitchRun {
        let id: UUID
        let context: ConfirmationContext
        let task: Task<Void, Never>
    }

    private struct ConfirmationContext: Equatable {
        let presentationID: UUID
        let walletType: WalletType
        let address: String?
        let amountSats: UInt64
        let contactID: UUID?
        let hardwareWalletID: String?
    }

    private var isRequestSetupPending: Bool {
        isSetupPending && app.contactPaymentContext?.incomingPaymentRequest != nil
    }

    private var requiresAmountReview: Bool {
        hasShownAmountReview || isAmountReviewRequired
    }

    private var confirmationContext: ConfirmationContext? {
        guard navigationPath.last == nil || navigationPath.last == .confirm else { return nil }
        return sendContext
    }

    private var sendContext: ConfirmationContext? {
        guard preparingRequest == nil, !isRequestSetupPending, !isSubmittingPayment, !requiresAmountReview,
              navigationPath.last == nil || navigationPath.last == .confirm || isEditingSendDetails,
              let sheet = sheets.activeSheetConfiguration,
              sheet.presentationID == presentationID,
              sheet.id == .send || sheet.id == .subscription,
              app.hasSendPaymentTarget,
              let amount = wallet.sendAmountSats, amount > 0
        else { return nil }

        return ConfirmationContext(
            presentationID: sheet.presentationID,
            walletType: app.selectedWalletToPayFrom,
            address: app.scannedOnchainInvoice?.address,
            amountSats: amount,
            contactID: app.contactPaymentContext?.id,
            hardwareWalletID: hwSend.walletId
        )
    }

    private var isEditingSendDetails: Bool {
        navigationPath.last == .feeRate || navigationPath.last == .feeCustom || navigationPath.last == .tag
    }

    var accentColor: Color {
        if let preparingRequest {
            return Self.preparingAccentColor(preparingRequest)
        }
        if hwSend.isActive {
            return .brandAccent
        }
        return app.selectedWalletToPayFrom == .lightning ? .purpleAccent : .brandAccent
    }

    private static func preparingAccentColor(_ request: PaykitPaymentRequest) -> Color {
        let methods = request.acceptedPaymentEndpointIdentifiers.compactMap(PublicPaykitService.MethodId.init(rawValue:))
        if methods.isEmpty {
            return .textSecondary
        }
        if methods.allSatisfy({ $0 == .usdtArbitrum }) {
            return .usdtAccent
        }
        if methods.allSatisfy({ $0 == .bitcoinLightningBolt11 || $0 == .bitcoinLightningLnurl }) {
            return .purpleAccent
        }
        if methods.allSatisfy({ $0.onchainNetwork != nil }) {
            return .brandAccent
        }
        return .textSecondary
    }

    private var fundingSources: [SendFundingSource] {
        Self.fundingSources(
            hasLightningInvoice: app.scannedLightningInvoice != nil,
            hasOnchainInvoice: app.scannedOnchainInvoice != nil,
            offersSparkLeg: app.paykitRoute?.offersSparkLeg == true,
            hardwareWalletIds: hwWalletManager.wallets.compactMap { hardwareWallet in
                guard hardwareWallet.fundingBalanceSats > 0 || hardwareWallet.walletId == hwSend.walletId else {
                    return nil
                }
                return hardwareWallet.walletId
            }
        )
    }

    /// The sources the amount screen offers: a Spark leg can carry an on-chain contact payment from Spending, whether or not
    /// Savings covers it.
    static func fundingSources(
        hasLightningInvoice: Bool,
        hasOnchainInvoice: Bool,
        offersSparkLeg: Bool,
        hardwareWalletIds: [String]
    ) -> [SendFundingSource] {
        var sources: [SendFundingSource] = []
        if hasLightningInvoice || offersSparkLeg {
            sources.append(.spending)
        }
        if hasOnchainInvoice {
            sources.append(.savings)
            sources.append(contentsOf: hardwareWalletIds.map { .hardware(walletId: $0) })
        }
        return sources
    }

    private var selectedFundingSource: SendFundingSource {
        if let walletId = hwSend.walletId {
            return .hardware(walletId: walletId)
        }
        return app.selectedWalletToPayFrom == .lightning ? .spending : .savings
    }

    private var retainedHardwareRetry: PendingPaykitPaymentProof? {
        guard let request = app.contactPaymentContext?.incomingPaymentRequest else { return nil }
        return paykitPaymentRequestManager.retainedHardwareRetries[request.id]
    }

    private var retainedSignedTx: HwFundingSignedTx? {
        retainedHardwareRetry?.retainedHardwareRetry?.signedTx ?? retainedOrdinarySignedTx
    }

    static func confirmationFeeRate(retained: HwFundingSignedTx?, selected: UInt32?) -> UInt32? {
        guard let retained else { return selected }
        return UInt32(exactly: retained.feeRate.rounded(.up))
    }

    static func canEditConfirmationFee(retained: HwFundingSignedTx?, isLoading: Bool) -> Bool {
        retained == nil && !isLoading
    }

    private var confirmationFeeRate: UInt32? {
        Self.confirmationFeeRate(retained: retainedSignedTx, selected: wallet.selectedFeeRateSatsPerVByte)
    }

    private var confirmationSpeed: TransactionSpeed {
        if retainedSignedTx != nil, let confirmationFeeRate {
            return .custom(satsPerVByte: confirmationFeeRate)
        }
        return wallet.selectedSpeed
    }

    private var canEditFee: Bool {
        Self.canEditConfirmationFee(retained: retainedSignedTx, isLoading: isHardwarePreparationLoading)
    }

    private var canSwitchFundingSource: Bool {
        Self.canSwitchFundingSource(hasRetainedHardwareRetry: retainedHardwareRetry != nil, fundingSources: fundingSources)
    }

    static func canSwitchFundingSource(hasRetainedHardwareRetry: Bool, fundingSources: [SendFundingSource]) -> Bool {
        !hasRetainedHardwareRetry && fundingSources.count > 1
    }

    /// What Confirm's FROM control shows and does.
    struct FromControl: Equatable {
        let titleKey: String
        let isSwitchable: Bool
    }

    /// A Spark leg pays from Spending, and the payer can still move a fixed request to Savings or a hardware wallet,
    /// which reroutes it.
    static func sparkRouteFromControl(canSwitchFundingSource: Bool) -> FromControl {
        FromControl(titleKey: "wallet__spending__title", isSwitchable: canSwitchFundingSource)
    }

    var canSwitchWallet: Bool {
        guard !hwSend.isActive, app.scannedOnchainInvoice != nil, app.scannedLightningInvoice != nil else { return false }
        let amount = wallet.sendAmountSats ?? app.scannedOnchainInvoice?.amountSatoshis ?? 0
        return wallet.canSwitchWalletForUnifiedInvoice(amountSats: amount)
    }

    private var hardwareWalletName: String? {
        guard let walletId = hwSend.walletId else { return nil }
        return hwWalletManager.wallets.first(where: { $0.id == walletId })?.name
            ?? hwWalletManager.vendor(walletId: walletId).modelName
    }

    private var isHardwarePreparationLoading: Bool {
        hwSend.isActive && (hwSend.isFundingSourceLoading || hwSend.isPreviewLoading)
    }

    private var isHardwareConfirmationUnavailable: Bool {
        hwSend.isActive && (isHardwarePreparationLoading || hwSend.previewFeeSats == 0)
    }

    private var displayedTransactionFee: Int {
        transactionFee > 0 ? transactionFee : Int(hwSend.previewFeeSats)
    }

    @MainActor
    private func ensureSendAmountFromScannedInvoicesIfNeeded() {
        if app.contactPaymentContext?.incomingPaymentRequest == nil, let amount = app.fixedLightningAmountSats {
            wallet.sendAmountSats = amount
            return
        }
        guard wallet.sendAmountSats == nil || wallet.sendAmountSats == 0 else { return }
        if let invoice = app.scannedOnchainInvoice, invoice.amountSatoshis > 0 {
            wallet.sendAmountSats = invoice.amountSatoshis
        } else if let lightning = app.scannedLightningInvoice, lightning.amountSatoshis > 0 {
            wallet.sendAmountSats = lightning.amountSatoshis
        }
    }

    /// Warning system
    enum WarningType: String, CaseIterable {
        case amount
        case balance
        case fee
        case feePercentage
        case minimumFee
        case retainedHardwarePayment

        var title: String {
            switch self {
            case .minimumFee: return t("wallet__send_dialog5_title")
            case .retainedHardwarePayment: return t("lightning__transfer_hw__broadcast_uncertain_title")
            default: return t("common__are_you_sure")
            }
        }

        var message: String {
            switch self {
            case .amount: return t("wallet__send_dialog1")
            case .balance: return t("wallet__send_dialog2")
            case .fee: return t("wallet__send_dialog4")
            case .feePercentage: return t("wallet__send_dialog3")
            case .minimumFee: return t("wallet__send_dialog5_description")
            case .retainedHardwarePayment: return t("lightning__transfer_hw__broadcast_uncertain_description")
            }
        }
    }

    private var canEditAmount: Bool {
        guard preparingRequest == nil, app.contactPaymentContext?.incomingPaymentRequest == nil else { return false }
        return Self.canEditScannedAmount(
            walletToPayFrom: app.selectedWalletToPayFrom,
            lightningAmountSats: app.scannedLightningInvoice?.amountSatoshis,
            onchainAmountSats: app.scannedOnchainInvoice?.amountSatoshis
        )
    }

    /// The payee set the amount of a scanned request that carries one, so Confirm does not offer Amount to change it.
    static func canEditScannedAmount(walletToPayFrom: WalletType, lightningAmountSats: UInt64?, onchainAmountSats: UInt64?) -> Bool {
        switch walletToPayFrom {
        case .lightning: lightningAmountSats.map { $0 == 0 } ?? true
        case .onchain: onchainAmountSats.map { $0 == 0 } ?? true
        }
    }

    private var contactPaymentContact: PubkyContact? {
        guard let publicKey = preparingRequest?.counterparty ?? app.contactPaymentContext?.publicKey else {
            return nil
        }

        return contactsManager.contacts.first(where: { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) })
    }

    private var shouldAutomaticallyPay: Bool {
        retainedHardwareRetry == nil && preparingRequest == nil && app.contactPaymentContext?.isInitialSubscriptionPayment == true &&
            !hwSend.isActive && !requiresPaymentConfirmation && app.contactPaymentContext?.incomingPaymentRequest?.pricing.conversion == nil &&
            !Self.hasManuallyChosenCoins(
                walletType: app.selectedWalletToPayFrom,
                isHardwarePayment: hwSend.isActive,
                coinSelectionMethod: settings.coinSelectionMethod,
                selectedUtxos: wallet.selectedUtxos
            )
    }

    /// The coin picker opens a new confirmation, which must wait for a swipe instead of paying by itself.
    static func hasManuallyChosenCoins(
        walletType: WalletType,
        isHardwarePayment: Bool,
        coinSelectionMethod: CoinSelectionMethod,
        selectedUtxos: [OnchainUtxo]?
    ) -> Bool {
        walletType == .onchain && !isHardwarePayment && coinSelectionMethod == .manual && selectedUtxos?.isEmpty == false
    }

    static func acceptedOnchainRoute(
        txid: String, requestId: PaykitPaymentRequest.ID?, localFollowupComplete: Bool,
        using attempts: OnchainSendAttemptService = .shared
    ) async -> SendRoute {
        guard localFollowupComplete else {
            return await onchainPendingRoute(txid: txid, requestId: requestId, using: attempts)
        }
        return .success(paymentId: txid)
    }

    static func onchainPendingRoute(
        txid: String? = nil, requestId: PaykitPaymentRequest.ID?,
        using attempts: OnchainSendAttemptService = .shared
    ) async -> SendRoute {
        if var context = try? await attempts.pendingContext(requestId: requestId, txid: txid) {
            context.isOwnPayment = txid != nil
            return requestId == nil ? .onchainPending(context) : .onchainOperationPending(context, requestId: requestId)
        }
        if let retained = try? await attempts.blockingAttempt() {
            let context = OnchainSendPendingContext(attemptId: retained.id, walletId: retained.walletId, txid: retained.txid)
            return .onchainOperationPending(context, requestId: retained.requestId)
        }
        return .pending(paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: requestId)
    }

    var body: some View {
        ZStack {
            confirmationContent
            if shouldAutomaticallyPay {
                InitialSubscriptionPaymentProgress()
            }
        }
    }

    private var confirmationLayout: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: reviewTitle,
                showBackButton: !navigationPath.isEmpty && !swipeLock.isLocked,
                action: AnyView(SendContactHeaderAvatar(publicKey: preparingRequest?.counterparty))
            )

            VStack(alignment: .leading, spacing: 0) {
                if let preparingRequest {
                    CaptionMText(t("wallet__payment_request_requested_amount"), textColor: .white64)
                        .padding(.bottom, 8)
                    if preparingRequest.amount.asset == .btc {
                        MoneyStack(sats: Int(clamping: preparingRequest.amount.atomic), showSymbol: true, testIdPrefix: "ReviewAmount")
                    } else {
                        PaykitAmountText(amount: preparingRequest.amount, size: .display)
                            .accessibilityIdentifier("ReviewAmount")
                    }
                } else if let quote = app.paykitSwapRoute?.quote {
                    MoneyStack(
                        sats: Int(wallet.sendAmountSats ?? quote.deliveredSat),
                        showSymbol: true,
                        testIdPrefix: "ReviewAmount",
                        onTap: navigateToAmount
                    )
                } else if let deliveredSat = app.paykitRoute?.deliveredSat {
                    MoneyStack(
                        sats: Int(wallet.sendAmountSats ?? deliveredSat),
                        showSymbol: true,
                        testIdPrefix: "ReviewAmount",
                        onTap: navigateToAmount
                    )
                } else if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
                    MoneyStack(
                        sats: Int(wallet.sendAmountSats ?? invoice.amountSatoshis),
                        showSymbol: true,
                        testIdPrefix: "ReviewAmount",
                        onTap: navigateToAmount
                    )
                } else if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
                    MoneyStack(
                        sats: Int(wallet.sendAmountSats ?? invoice.amountSatoshis),
                        showSymbol: true,
                        testIdPrefix: "ReviewAmount",
                        onTap: navigateToAmount
                    )
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, oneOffPaymentRequest == nil ? 44 : 24)

            if showDetails {
                if let route = app.paykitSwapRoute, let quote = route.quote {
                    swapRouteView(route, quote: quote)
                } else if let route = app.paykitRoute, let totalFeeSat = route.totalFeeSat {
                    paykitRouteView(route, totalFeeSat: totalFeeSat, note: oneOffPaymentRequestNote)
                } else if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
                    onchainView(invoice)
                } else if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
                    lightningView(invoice)
                }
            } else {
                if let request = oneOffPaymentRequest {
                    PaymentRequestSummary(
                        contactName: contactPaymentContact?.displayName ?? PubkyPublicKeyFormat.displayTruncated(request.counterparty),
                        note: oneOffPaymentRequestNote,
                        accentColor: accentColor
                    )
                    .padding(.bottom, 16)
                }

                PaymentReviewIllustration(swipeProgress: swipeProgress)
            }

            if showsSavingsWait, showDetails {
                // The details leave little room on a small phone
                FittingSavingsNotReadyNote()
                    .frame(minHeight: 16, maxHeight: .infinity, alignment: .bottom)
            } else {
                if showsSavingsWait {
                    SavingsNotReadyNote()
                }
                Spacer(minLength: 16)
            }

            if let feeRefusal, preparingRequest == nil, newOnchainPayment.isFromSavings {
                BodySText(feeRefusal.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("SendFeeRefusal")
                    .padding(.bottom, 16)
            }

            if let heldRequestNote, preparingRequest == nil {
                BodySText(heldRequestNote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("HeldRequestNote")
                    .padding(.bottom, 16)
            }

            if !UIScreen.main.isSmall || !showDetails {
                CustomButton(
                    title: showDetails ? t("common__hide_details") : t("common__show_details"),
                    size: .small,
                    icon: Image(showDetails ? "eye-slash" : accentColor == .purpleAccent ? "bolt-hollow" : "speed-normal")
                        .resizable()
                        .frame(width: 16, height: 16)
                        .foregroundColor(accentColor),
                    background: Color(hex: 0x151515)
                ) {
                    showDetails.toggle()
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, 62)
                .disabled(preparingRequest != nil)
                .accessibilityIdentifier("SendConfirmToggleDetails")
            }

            if preparingRequest == nil, isFeeRateMissing, wallet.feeRateLoadFailed {
                CustomButton(title: t("common__try_again"), size: .small) {
                    await retryFeeRate()
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, 16)
                .accessibilityIdentifier("SendConfirmRetryFeeRate")
            }

            SwipeButton(
                title: app.contactPaymentContext?.isInitialSubscriptionPayment == true
                    ? t("subscriptions__swipe_to_subscribe_and_pay")
                    : t("wallet__send_swipe"),
                accentColor: accentColor,
                isDisabled: isSwipeDisabled,
                isLoading: Self.isSwipeLoading(
                    hasStartedAutomaticPayment: hasStartedAutomaticPayment,
                    isFeeRateMissing: isFeeRateMissing,
                    feeRateLoadFailed: wallet.feeRateLoadFailed,
                    isPreparingRequest: preparingRequest != nil,
                    isSetupPending: isRequestSetupPending,
                    isSubmittingPayment: isSubmittingPayment || isPaidByEarlierConfirm,
                    isPreparingWallet: walletSwitchContext != nil,
                    isPreparingOnchainSend: isPreparingOnchainSend,
                    isAwaitingSavings: isAwaitingSavings
                ),
                isSubmitted: hasStartedAutomaticPayment,
                swipeProgress: $swipeProgress,
                resetCount: swipeLock.idleReturns
            ) {
                swipeLock.begin()
                defer { swipeLock.end() }
                try await submitPayment()
            }
        }
        // The payment's inputs stay as swiped while the swipe runs
        .allowsHitTesting(!swipeLock.isLocked)
    }

    private var confirmationPresentation: some View {
        confirmationLayout
            .navigationBarHidden(true)
            .padding(.horizontal, 16)
            .sheetBackground()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(preparingRequest == nil && app.contactPaymentContext?
                .incomingPaymentRequest == nil ? "SendConfirm" : "PaymentRequestConfirm")
    }

    private var confirmationPreparation: some View {
        confirmationPresentation
            .task(id: preparingRequest == nil && !isRequestSetupPending) {
                // A retiring confirmation must not adopt a replacement sheet's payment state.
                if presentationID == nil {
                    presentationID = sheets.activeSheetConfiguration?.presentationID
                }
                guard preparingRequest == nil, !isRequestSetupPending, !returnToAmountReviewIfNeeded() else { return }
                ensureSendAmountFromScannedInvoicesIfNeeded()
                await routeContactPaymentOnConfirm()
                if app.contactPaymentContext?.isInitialSubscriptionPayment == true, !shouldAutomaticallyPay {
                    showManualConfirmation(reason: "not automatic when opened")
                }
                if prepareRequestCoinsIfNeeded() {
                    return
                }
                // Back from the PIN pad the swiped payment goes on, and may hold the coins already
                if Self.needsFeeOnAppear(
                    isSendApproved: Self.isSendApproved(isSwipeRunning: swipeLock.isRunning, route: navigationPath.last),
                    spendsSavings: app.selectedWalletToPayFrom == .onchain && !hwSend.isActive
                ) {
                    await selectCoinsForDirectOnchainSendIfNeeded()
                    await calculateTransactionFee()
                }
                await calculateRoutingFee()
                guard !Task.isCancelled else { return }
                // PIN navigation can cancel the view task while authorization is awaiting its result.
                Task { @MainActor in await startAutomaticPaymentIfNeeded() }
            }
            .onChange(of: isSetupPending) { _, isPending in
                guard !isPending, preparingRequest == nil, app.contactPaymentContext?.incomingPaymentRequest == nil else { return }
                Task { @MainActor in
                    if app.contactPaymentContext?.isInitialSubscriptionPayment == true, !shouldAutomaticallyPay {
                        showManualConfirmation(reason: "not automatic after setup")
                    }
                    await startAutomaticPaymentIfNeeded()
                }
            }
            .onChange(of: onchain.current.sendRefusal == nil) { _, canSend in
                // Nothing could be picked or estimated before savings were ready
                if canSend {
                    refreshAfterSavingsSync()
                }
            }
            .onChange(of: wallet.hasSyncedOnchainSinceStart) { _, hasSynced in
                if hasSynced {
                    refreshAfterSavingsSync()
                }
            }
            .onChange(of: swipeLock.isRunning) { _, isRunning in
                if !isRunning, reselectsStoredCoins {
                    refreshAfterSavingsSync()
                }
            }
            .onChange(of: wallet.selectedFeeRateSatsPerVByte) {
                guard preparingRequest == nil, !prepareRequestCoinsIfNeeded() else { return }
                Task {
                    await selectCoinsForDirectOnchainSendIfNeeded()
                    await calculateTransactionFee()
                }
            }
            .onChange(of: wallet.feeRateLoadFailed, initial: true) { _, failed in
                if preparingRequest == nil, failed, isFeeRateMissing {
                    showFeeRateUnavailableToast()
                }
            }
            .onChange(of: app.selectedWalletToPayFrom) {
                guard preparingRequest == nil, !requiresAmountReview,
                      !returnToAmountReviewIfNeeded(rebindMethod: !hwSend.isActive) else { return }
                ensureSendAmountFromScannedInvoicesIfNeeded()
                walletSwitchContext = sendContext
                if skipNextSourceReroute {
                    skipNextSourceReroute = false
                } else if Self.sourceSwitchNeedsReroute(route: app.paykitRoute, walletType: app.selectedWalletToPayFrom) {
                    Task { await routeContactPaymentOnConfirm(sourceChanged: true) }
                }
            }
            .onChange(of: navigationPath) { previous, path in
                guard preparingRequest == nil, previous.last == .amount, path.isEmpty, requiresAmountReview, !amountIsRoot else { return }
                _ = returnToAmountReviewIfNeeded()
            }
    }

    private var confirmationContent: some View {
        confirmationPreparation
            .onChange(of: sendContext) {
                if sendContext != walletSwitchContext {
                    walletSwitchContext = nil
                }
            }
            .onChange(of: confirmationContext == walletSwitchContext ? walletSwitchContext : nil, initial: true) { _, context in
                startWalletSwitch(context: context)
            }
            .onChange(of: walletSwitchContext) { previous, context in
                // Clearing the context cancels the switch task, so the start runs outside it with the current setup state.
                guard previous != nil, context == nil, confirmationContext != nil, preparingRequest == nil else { return }
                Task { @MainActor in await startAutomaticPaymentIfNeeded() }
            }
            .onAppear {
                if !hasShown {
                    hasShown = true
                    app.swipeOwner.confirmShown()
                }
                if screenVisit.isLeft {
                    screenVisit = ConfirmScreenVisit()
                }
            }
            .confirmSwipeLock(
                swipeLock, isSubmittingPayment: isSubmittingPayment || isPaidByEarlierConfirm, onLockChange: onLockChange, onRunChange: onRunChange
            )
            .onDisappear {
                screenVisit.leave()
                warningContinuation?.resume(returning: false)
                warningContinuation = nil
                currentWarning = nil
                pendingWarnings = []
                startWalletSwitch(context: nil)
                if !isEditingSendDetails || sendContext != walletSwitchContext {
                    walletSwitchContext = nil
                }
                feeCalculationId += 1
            }
            .onChange(of: hwSend.walletId) {
                retainedOrdinarySignedTx = nil
                guard preparingRequest == nil else { return }
                Task { await calculateTransactionFee(afterFundingSwitch: true) }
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
            .alert(
                currentWarning?.title ?? "",
                isPresented: .constant(currentWarning != nil)
            ) {
                Button(t("common__dialog_cancel"), role: .cancel) {
                    warningContinuation?.resume(returning: false)
                    warningContinuation = nil
                    currentWarning = nil
                }
                Button(t("wallet__send_yes")) {
                    warningContinuation?.resume(returning: true)
                    warningContinuation = nil
                    currentWarning = nil
                }
            } message: {
                if let warning = currentWarning {
                    Text(warning.message)
                }
            }
            .earlierPaymentAlert(earlierPayments.alert, of: app.sendStateGeneration)
            .task(id: app.contactPaymentContext?.incomingPaymentRequest?.id) {
                heldRequestNote = nil
                guard let requestId = app.contactPaymentContext?.incomingPaymentRequest?.id else { return }
                heldRequestNote = await earlierPayments.noteOnRequest(requestId) { currency.bitcoinAmountText(sats: $0) }
            }
    }

    private var reviewTitle: String {
        preparingRequest == nil
            ? paykitPaymentReviewTitle(context: app.contactPaymentContext, fallback: t("wallet__send_review"))
            : t("wallet__payment_request")
    }

    @MainActor
    private func startAutomaticPaymentIfNeeded() async {
        guard !requiresAmountReview, Self.canStartAutomaticPayment(
            shouldAutomaticallyPay: shouldAutomaticallyPay,
            hasStartedAutomaticPayment: hasStartedAutomaticPayment,
            isSetupPending: isSetupPending,
            isPreparingWallet: walletSwitchContext != nil,
            isRouteRefused: refusedRouteSource == app.selectedWalletToPayFrom
        ) else { return }
        hasStartedAutomaticPayment = true
        do {
            swipeLock.begin()
            defer { swipeLock.end() }
            try await submitPayment(isAutomatic: true)
        } catch {
            // The review of the link that took Send over opens instead.
            guard ownsSend() else { return }
            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .confirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: app.scannedLightningInvoice?.bolt11,
                contactPaymentContext: app.contactPaymentContext
            )))
        }
    }

    func onchainView(_ invoice: OnChainInvoice) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                SendSectionView(t("wallet__send_from")) {
                    NumberPadActionButton(
                        text: hardwareWalletName ?? t("wallet__savings__title"),
                        imageName: canSwitchFundingSource ? "arrow-up-down" : nil,
                        color: hwSend.isActive ? .blueAccent : .brandAccent,
                        variant: canSwitchFundingSource ? .primary : .secondary,
                        disabled: !canSwitchFundingSource || isHardwarePreparationLoading,
                        isLoading: hwSend.isFundingSourceLoading
                    ) {
                        selectNextFundingSource()
                    }
                    .accessibilityIdentifier("SendConfirmAssetButton")
                }

                if let contact = contactPaymentContact {
                    SendSectionView(contactSectionTitle) {
                        contactRecipient(contact)
                    }
                } else {
                    Button {
                        navigateToManual(with: invoice.address)
                    } label: {
                        SendSectionView(t("wallet__send_to")) {
                            BodySSBText(invoice.address.ellipsis(maxLength: 18), contextualAlternates: false)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(height: 28)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ReviewUri")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(alignment: .top, spacing: 16) {
                Button(action: {
                    guard canEditFee else { return }
                    navigationPath.append(.feeRate)
                }) {
                    SendSectionView(t("wallet__send_fee_and_speed")) {
                        HStack(spacing: 0) {
                            Group {
                                if hwSend.isPreviewLoading {
                                    ActivityIndicator(size: 10, tint: confirmationSpeed.iconColor)
                                } else {
                                    Image(confirmationSpeed.iconName)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .foregroundColor(confirmationSpeed.iconColor)
                                }
                            }
                            .frame(width: 16, height: 16)
                            .padding(.trailing, 4)

                            HStack(spacing: 0) {
                                BodySSBText(confirmationSpeed.customSetSpeed ?? confirmationSpeed.title)
                                if displayedTransactionFee > 0 {
                                    BodySSBText(" (")
                                    MoneyText(
                                        sats: displayedTransactionFee,
                                        size: .bodySSB,
                                        symbol: true,
                                        symbolColor: .textPrimary
                                    )
                                    BodySSBText(")")
                                }
                            }

                            if canEditFee {
                                Image("pencil")
                                    .foregroundColor(.textPrimary)
                                    .frame(width: 12, height: 12)
                                    .padding(.leading, 6)
                            }
                        }
                    }
                }
                .disabled(!canEditFee)

                SendSectionView(t("wallet__send_confirming_in")) {
                    HStack(spacing: 0) {
                        Image("clock")
                            .foregroundColor(.brandAccent)
                            .frame(width: 16, height: 16)
                            .padding(.trailing, 4)

                        BodySSBText(
                            TransactionSpeed.getFeeTierLocalized(
                                feeRate: UInt64(confirmationFeeRate ?? 0),
                                feeEstimates: feeEstimatesManager.estimates,
                                variant: .range
                            )
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SendSectionView(t("wallet__tags")) {
                TagsListView(
                    tags: tagManager.selectedTagsArray,
                    icon: .close,
                    onAddTag: {
                        navigationPath.append(.tag)
                    },
                    onTagDelete: { tag in
                        tagManager.removeTagFromSelection(tag)
                    },
                    addButtonTestId: "TagsAddSend"
                )
            }

            if let note = oneOffPaymentRequestNote {
                PaymentRequestInvoiceNote(note: note)
            }

            if wallet.isMaxAmountSend, !hwSend.isActive, let note = onchain.current.maxSendNote {
                BodyMText(note)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("SendMaxStillScanning")
            }
        }
    }

    func swapRouteView(_ route: PaykitSwapRoute, quote: PubkySwapRouteQuote) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                SendSectionView(t("wallet__send_from")) {
                    NumberPadActionButton(
                        text: t("wallet__spending__title"),
                        color: .purpleAccent,
                        variant: .secondary,
                        disabled: true
                    ) {}
                        .accessibilityIdentifier("SendConfirmAssetButton")
                }

                Spacer(minLength: 16)

                if let contact = contactPaymentContact {
                    SendSectionView(contactSectionTitle) {
                        contactRecipient(contact)
                    }
                }
            }

            HStack(alignment: .top, spacing: 16) {
                SendSectionView(t("wallet__send_fee_and_speed")) {
                    HStack(spacing: 0) {
                        Image("bolt-hollow")
                            .foregroundColor(.purpleAccent)
                            .frame(width: 16, height: 16)
                            .padding(.trailing, 4)
                        BodySSBText("\(t("fee__instant__title")) (")
                        MoneyText(sats: Int(quote.totalFeeSat), size: .bodySSB, symbol: true, symbolColor: .textPrimary)
                        BodySSBText(")")
                    }
                }

                SendSectionView(t("wallet__send_swap_route")) {
                    BodySSBText("Pubky Swaps · \(route.providerName ?? quote.providerPubky.ellipsis(maxLength: Self.providerKeyLength))")
                        .lineLimit(2)
                        .accessibilityIdentifier("ReviewSwapRoute")
                }
            }

            SendSectionView(t("wallet__tags")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tagManager.selectedTagsArray, id: \.self) { tag in
                            Tag(tag, icon: .close, onDelete: { tagManager.removeTagFromSelection(tag) })
                        }
                        AddTagButton(onPress: { navigationPath.append(.tag) })
                            .accessibilityIdentifier("TagsAddSend")
                    }
                }
            }
        }
    }

    func paykitRouteView(_ route: PaykitRouteUi, totalFeeSat: UInt64, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                SendSectionView(t("wallet__send_from")) {
                    let control = Self.sparkRouteFromControl(canSwitchFundingSource: canSwitchFundingSource)
                    NumberPadActionButton(
                        text: t(control.titleKey),
                        imageName: control.isSwitchable ? "arrow-up-down" : nil,
                        color: .purpleAccent,
                        variant: control.isSwitchable ? .primary : .secondary,
                        disabled: !control.isSwitchable
                    ) {
                        selectNextFundingSource()
                    }
                    .accessibilityIdentifier("SendConfirmAssetButton")
                }

                Spacer(minLength: 16)

                if let contact = contactPaymentContact {
                    SendSectionView(contactSectionTitle) {
                        contactRecipient(contact)
                    }
                }
            }

            SendSectionView(t("wallet__send_fee_and_speed")) {
                HStack(spacing: 0) {
                    Image("bolt-hollow")
                        .foregroundColor(.purpleAccent)
                        .frame(width: 16, height: 16)
                        .padding(.trailing, 4)
                    BodySSBText("\(t("fee__instant__title")) (")
                    MoneyText(sats: Int(totalFeeSat), size: .bodySSB, symbol: true, symbolColor: .textPrimary)
                    BodySSBText(")")
                }
            }

            SendSectionView(t("wallet__tags")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tagManager.selectedTagsArray, id: \.self) { tag in
                            Tag(tag, icon: .close, onDelete: { tagManager.removeTagFromSelection(tag) })
                        }
                        AddTagButton(onPress: { navigationPath.append(.tag) })
                            .accessibilityIdentifier("TagsAddSend")
                    }
                }
            }

            if let note {
                PaymentRequestInvoiceNote(note: note)
            }
        }
    }

    func lightningView(_ invoice: LightningInvoice) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                SendSectionView(t("wallet__send_from")) {
                    NumberPadActionButton(
                        text: t("wallet__spending__title"),
                        imageName: canSwitchFundingSource ? "arrow-up-down" : nil,
                        color: app.selectedWalletToPayFrom == .lightning ? .purpleAccent : .brandAccent,
                        variant: canSwitchFundingSource ? .primary : .secondary,
                        disabled: !canSwitchFundingSource
                    ) {
                        selectNextFundingSource()
                    }
                    .accessibilityIdentifier("SendConfirmAssetButton")
                }

                Spacer(minLength: 16)

                if let contact = contactPaymentContact {
                    SendSectionView(contactSectionTitle) {
                        contactRecipient(contact)
                    }
                } else {
                    Button {
                        navigateToManual(with: invoice.bolt11)
                    } label: {
                        SendSectionView(t("wallet__send_to")) {
                            BodySSBText(invoice.bolt11.ellipsis(maxLength: 18))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(height: 28)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ReviewUri")
                }
            }

            HStack(alignment: .top, spacing: 16) {
                Button(action: {
                    if canSwitchWallet {
                        navigationPath.append(.feeRate)
                    }
                }) {
                    SendSectionView(t("wallet__send_fee_and_speed")) {
                        HStack(spacing: 0) {
                            Image("bolt-hollow")
                                .foregroundColor(.purpleAccent)
                                .frame(width: 16, height: 16)
                                .padding(.trailing, 4)

                            if wallet.routingFeeEstimateSats > 0 {
                                let feeText = "\(t("fee__instant__title")) (±"
                                HStack(spacing: 0) {
                                    BodySSBText(feeText)
                                    MoneyText(
                                        sats: Int(wallet.routingFeeEstimateSats),
                                        size: .bodySSB,
                                        symbol: true,
                                        symbolColor: .textPrimary
                                    )
                                    BodySSBText(")")
                                }
                            } else {
                                BodySSBText(t("fee__instant__title"))
                            }

                            if canSwitchWallet {
                                Image("pencil")
                                    .foregroundColor(.textPrimary)
                                    .frame(width: 12, height: 12)
                                    .padding(.leading, 6)
                            }
                        }
                    }
                }

                SendSectionView(t("wallet__send_invoice_expiration")) {
                    HStack(spacing: 4) {
                        Image("timer-alt")
                            .foregroundColor(.purpleAccent)
                            .frame(width: 16, height: 16)

                        BodySSBText(DateFormatterHelpers.formatInvoiceExpiryRelative(
                            timestampSeconds: invoice.timestampSeconds,
                            expirySeconds: invoice.expirySeconds
                        ))
                    }
                }
            }

            if let description = app.scannedLightningInvoice?.description, !description.isEmpty,
               description.trimmingCharacters(in: .whitespacesAndNewlines) != oneOffPaymentRequestNote
            {
                SendSectionView(t("wallet__note")) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        BodySSBText(description)
                            .lineLimit(1)
                            .allowsTightening(false)
                    }
                }
            }

            SendSectionView(t("wallet__tags")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tagManager.selectedTagsArray, id: \.self) { tag in
                            Tag(tag, icon: .close, onDelete: { tagManager.removeTagFromSelection(tag) })
                        }
                        AddTagButton(onPress: { navigationPath.append(.tag) })
                            .accessibilityIdentifier("TagsAddSend")
                    }
                }
            }

            if let note = oneOffPaymentRequestNote {
                PaymentRequestInvoiceNote(note: note)
            }
        }
    }

    /// A hardware wallet signs the on-chain send itself and the router never runs for it, so picking one drops the Spark
    /// leg; Savings and Spending ask the router again, which settles the leg.
    static func route(_ route: PaykitRouteUi?, afterSelecting source: SendFundingSource) -> PaykitRouteUi? {
        guard case .hardware = source, var route else { return route }
        route.serviceLeg = nil
        return route
    }

    private func selectNextFundingSource() {
        guard canSwitchFundingSource else { return }
        let currentIndex = fundingSources.firstIndex(of: selectedFundingSource)
        let nextIndex = currentIndex.map { ($0 + 1) % fundingSources.count } ?? 0
        selectFundingSource(fundingSources[nextIndex])
    }

    private func selectFundingSource(_ source: SendFundingSource) {
        savingsFallbackWalletId = nil
        switch source {
        case .usdt:
            navigationPath = amountIsRoot ? [] : [.amount]
        case .spending:
            hwSend.selectWallet(nil)
            app.selectedWalletToPayFrom = .lightning
        case .savings:
            hwSend.selectWallet(nil)
            app.selectedWalletToPayFrom = .onchain
        case let .hardware(walletId):
            app.paykitRoute = Self.route(app.paykitRoute, afterSelecting: source)
            let balance = hwWalletManager.fundingBalance(walletId: walletId)
            let reserve = HwFundingSigner.feeReserve(
                balanceSats: balance,
                satsPerVByte: wallet.selectedFeeRateSatsPerVByte.map(UInt64.init)
            )
            hwSend.selectWallet(
                walletId,
                initialAvailableSats: balance > reserve ? balance - reserve : 0,
                showsLoading: true
            )
            app.selectedWalletToPayFrom = .onchain
        }
    }

    private func submitPayment(isAutomatic: Bool = false) async throws {
        guard !isSubmittingPayment else { return }
        guard let swipe = app.swipeOwner.begin() else {
            // An earlier swipe of this send pays already
            if isAutomatic {
                return
            }
            throw CancellationError()
        }
        defer { swipe.end() }
        do {
            try await submitPayment(of: swipe, isAutomatic: isAutomatic)
        } catch {
            // One that was taken over, or whose payment was changed since, has nothing to show
            if isAutomatic, !swipe.isLatest || (swipe.isConfirmReplaced && error is CancellationError) {
                return
            }
            throw error
        }
    }

    private func submitPayment(of swipe: SendSwipe, isAutomatic: Bool) async throws {
        let visit = screenVisit
        let review = swipedReview
        guard let reviewedGeneration = app.reviewedSendGeneration(ownsSend: ownsSend()) else { throw CancellationError() }
        if spendsSavings, let refusal = onchain.current.sendRefusal {
            app.toast(type: .warning, title: t("wallet__savings__title"), description: refusal, accessibilityIdentifier: "SavingsNotReadyToast")
            if isAutomatic {
                showManualConfirmation(reason: "savings not ready")
                return
            }
            // Resets the swipe: the same review can be sent once the wallet is ready
            throw CancellationError()
        }
        // Read now: returning from the PIN screen recalculates the fee, which would hide what this swipe approved.
        let reviewedRetainedTx = retainedOrdinarySignedTx
        guard !requiresAmountReview, preparingRequest == nil, !isRequestSetupPending, walletSwitchContext == nil,
              refusedRouteSource != app.selectedWalletToPayFrom,
              isAutomatic || !prepareRequestCoinsIfNeeded() else { throw CancellationError() }
        // An automatic payment settles the fee itself below.
        if !isAutomatic, isPreparingOnchainSend {
            throw CancellationError()
        }
        if isAutomatic, isFeeRateMissing {
            guard !Self.automaticPaymentAwaitsFeeRate(isFeeRateMissing: isFeeRateMissing, feeRateLoadFailed: wallet.feeRateLoadFailed) else {
                // The rate is still loading; the automatic start runs again when send setup finishes.
                hasStartedAutomaticPayment = false
                return
            }
            showManualConfirmation(reason: "fee rate missing")
            return
        }
        if isAutomatic, Self.needsManualCoinSelection(
            walletType: app.selectedWalletToPayFrom,
            isHardwarePayment: hwSend.isActive,
            coinSelectionMethod: settings.coinSelectionMethod,
            selectedUtxos: wallet.selectedUtxos
        ) {
            showManualConfirmation(reason: "manual coin selection")
            try? await openManualCoinSelection()
            return
        }
        try await Self.requireManualCoinSelection(
            walletType: app.selectedWalletToPayFrom,
            isHardwarePayment: hwSend.isActive,
            coinSelectionMethod: settings.coinSelectionMethod,
            selectedUtxos: wallet.selectedUtxos
        ) {
            try await openManualCoinSelection()
        }
        if isFeeRateMissing {
            try await wallet.setFeeRate(speed: settings.defaultTransactionSpeed)
        }

        let hasNewCoins = try await replaceOutdatedCoins(of: reviewedGeneration, swipe: swipe)
        if isAutomatic {
            await settleTransactionFee()
        } else if hasNewCoins {
            await calculateTransactionFee()
            // Other coins have another fee, so that gets its own swipe
            throw CancellationError()
        }
        // A link opened meanwhile isn't a failure of this payment. It has its own review, so no step of this swipe shows or
        // approves anything for it.
        try app.ensurePaysReviewed(of: reviewedGeneration)
        if isAutomatic, Self.automaticPaymentLacksFee(walletType: app.selectedWalletToPayFrom, transactionFee: transactionFee) {
            showManualConfirmation(reason: "onchain fee unknown")
            return
        }

        if try await showShrunkMaximum(of: reviewedGeneration, swipe: swipe) {
            if isAutomatic {
                showManualConfirmation(reason: "the maximum changed")
                return
            }
            throw CancellationError()
        }

        if try await showEarlierSendIfRepeat(of: reviewedGeneration) {
            return
        }

        // The fee this swipe approves; an estimate that finishes while a question or a warning is open must not stand in for it.
        let reviewedFeeSats = UInt64(max(0, transactionFee))
        let refusalAtSwipe = feeRefusal

        if isAutomatic, await earlierPayments.hasQuestion(before: newOnchainPayment) {
            showManualConfirmation(reason: "an earlier payment can still go through")
            return
        }
        // Before the fee, as sending the earlier payment again needs no higher one
        let wasAsked = try await checkEarlierPayment(of: reviewedGeneration, swipe: swipe, review: review)
        if let refusal = feeRefusal ?? refusalAtSwipe, newOnchainPayment.isFromSavings {
            if !raiseFee(refusal) || !wasAsked {
                // The rate cannot be chosen, or was not, so the next swipe offers the other ways again
                earlierPayments.forgetAnswer()
            }
            throw CancellationError()
        }

        // Validate payment and show warnings if needed
        let warnings = await validatePayment()
        try app.ensurePaysReviewed(of: reviewedGeneration)
        if !warnings.isEmpty {
            try swipe.ensureIsLatest()
            // Nobody can answer on a Confirm that was replaced
            guard !visit.isLeft else { throw CancellationError() }
            let shouldProceed = try await showWarnings(warnings)
            if !shouldProceed {
                throw CancellationError()
            }
        }

        try app.ensurePaysReviewed(of: reviewedGeneration)

        if hwSend.isActive {
            do {
                let context = app.contactPaymentContext
                try validateIncomingPaymentRequestContext(context)
                try validateIncomingPaymentRequestAmounts(context)
            } catch {
                Logger.error("Failed to validate hardware payment: \(error)")
                navigationPath.append(.failure(SendFailureContext(
                    error: error,
                    retryRoute: .confirm,
                    routingCacheResetAttempted: routingCacheResetAttempted,
                    paymentRequest: nil
                )))
                return
            }
        }

        try await authenticatePayment(of: reviewedGeneration, swipe: swipe, review: review)

        if requiresManualConfirmation(isAutomatic: isAutomatic) {
            showManualConfirmation(reason: "hardware wallet")
            return
        }

        let (payment, request) = (newOnchainPayment, app.contactPaymentContext?.incomingPaymentRequest)
        if !hwSend.isActive {
            try await earlierPayments.notePaidAnyway(payment, request: request) { try app.ensurePaysReviewed(of: reviewedGeneration) }
        }

        if hwSend.isActive {
            let consentedToNewSignature = warnings.contains(.retainedHardwarePayment)
            if consentedToNewSignature, let invoice = app.scannedOnchainInvoice {
                hwSend.consentToNewSignature(address: invoice.address, sats: wallet.sendAmountSats ?? invoice.amountSatoshis)
            }
            let rebroadcastTx: HwFundingSignedTx? = if let address = app.scannedOnchainInvoice?.address, let sats = wallet.sendAmountSats {
                await hwSend.retainedRebroadcastTx(
                    address: address, sats: sats, hasIncomingRequest: app.contactPaymentContext?.incomingPaymentRequest != nil
                )
            } else {
                nil
            }
            try app.ensurePaysReviewed(of: reviewedGeneration)
            if Self.mustReviewCurrentFeeBeforeSigning(
                reviewedRetainedTx: reviewedRetainedTx, rebroadcastTx: rebroadcastTx, consentedToNewSignature: consentedToNewSignature
            ) {
                retainedOrdinarySignedTx = nil
                transactionFee = 0
                hwSend.discardPreviewFee()
                await calculateTransactionFee()
                // Resets the swipe, so the next one signs the fee now on screen. The consent is still held, so it does not warn again.
                throw CancellationError()
            }
            hwSend.paidAnywayNote = (
                add: { [earlierPayments] in await earlierPayments.notePaidAnyway(payment, request: request) },
                takeBack: { [earlierPayments] in earlierPayments.takeBackNote() }
            )
            navigationPath.append(.hardwareSign)
        } else if let quote = app.paykitSwapRoute?.quote {
            await performSwapRoutedPayment(quote)
        } else if !app.paykitUsesUsdt, let leg = app.paykitRoute?.serviceLeg {
            await performServiceRoutedPayment(leg)
        } else {
            do {
                try await performPayment(isAutomatic: isAutomatic, reviewedFeeSats: reviewedFeeSats)
            } catch let refused as RefusedOnReview {
                // Asked only now, as nothing on the review can be changed while a payment is submitted
                if isAutomatic {
                    showManualConfirmation(reason: "the wallet refused the payment")
                    return
                }
                try await earlierPayments.show(
                    refused.refusal, of: payment, request: request,
                    review: earlierPaymentReview(of: reviewedGeneration, swipe: swipe, review: review)
                )
                throw CancellationError()
            } catch is CoinGoneOnReview {
                try app.ensurePaysReviewed(of: reviewedGeneration)
                try await askWithOtherCoins(of: reviewedGeneration, swipe: swipe, reviewedFeeSats: reviewedFeeSats)
                if isAutomatic {
                    showManualConfirmation(reason: "a coin of the payment is gone")
                    return
                }
                throw CancellationError()
            } catch is EarlierPaymentNotReplaced {
                try app.ensurePaysReviewed(of: reviewedGeneration)
                try await askAgainToReplace(of: reviewedGeneration, swipe: swipe, review: review)
                // Other coins have another fee, so that gets its own swipe
                throw CancellationError()
            }
        }
    }

    /// Savings can send less now than the maximum under review, so nothing is sent and the new amount gets its own swipe.
    /// Returns whether that is so. A request is for its amount and nothing less, so it goes back to its amount.
    private func showShrunkMaximum(of reviewedGeneration: UUID, swipe: SendSwipe) async throws -> Bool {
        // A prepared transaction under review pays what it says
        guard newOnchainPayment.isFromSavings, feeReapproval == nil, let address = app.scannedOnchainInvoice?.address,
              let maximum = try await wallet.shrunkMaximum(address: address) else { return false }
        try app.ensurePaysReviewed(of: reviewedGeneration)
        // The later swipe approved what is shown now, and reads the maximum itself
        try swipe.ensureIsLatest()
        Logger.info("Asking to approve the changed amount of a send of everything", context: "SendConfirmation")
        if app.contactPaymentContext?.incomingPaymentRequest != nil {
            returnToAmountReview()
            app.toast(
                type: .error, title: t("other__pay_insufficient_savings"), description: t("other__pay_insufficient_savings_description"),
                accessibilityIdentifier: "InsufficientSavingsToast"
            )
            return true
        }
        wallet.sendAmountSats = maximum
        app.toast(
            type: .warning, title: t("wallet__send_amount_changed_title"),
            description: t("wallet__send_amount_changed", variables: ["amount": currency.bitcoinAmountText(sats: maximum)]),
            accessibilityIdentifier: "SendAmountChangedToast"
        )
        if wallet.isEveryCoinSelected {
            try await pickCoinsAgain(of: reviewedGeneration)
        } else {
            await calculateTransactionFee()
        }
        return true
    }

    @discardableResult
    private func checkEarlierPayment(of reviewedGeneration: UUID, swipe: SendSwipe, review: SwipedReview) async throws -> Bool {
        try await earlierPayments.check(
            newOnchainPayment, spending: wallet.selectedUtxos?.map(\.outpoint) ?? [],
            request: app.contactPaymentContext?.incomingPaymentRequest, review: earlierPaymentReview(
                of: reviewedGeneration,
                swipe: swipe,
                review: review
            )
        )
    }

    /// Nothing was sent, as the prepared payment did not replace the earlier one. Asks again with what it can do: with
    /// coins that are picked again, and after a second time for the same earlier payment without replacing it.
    private func askAgainToReplace(of reviewedGeneration: UUID, swipe: SendSwipe, review: SwipedReview) async throws {
        Logger.info("Asking again, the payment does not replace the earlier one", context: "SendConfirmation")
        if !earlierPayments.triesToReplaceAgain(isMaxAmount: wallet.isMaxAmountSend) {
            app.cannotReplaceGeneration = reviewedGeneration
        }
        if wallet.automaticCoinsRate != nil {
            try await pickCoinsAgain(of: reviewedGeneration)
        }
        try await checkEarlierPayment(of: reviewedGeneration, swipe: swipe, review: review)
    }

    /// Picks the coins again when a payment was dropped, or settled, since they were picked. Returns whether they are others.
    private func replaceOutdatedCoins(of reviewedGeneration: UUID, swipe: SendSwipe) async throws -> Bool {
        guard newOnchainPayment.isFromSavings, wallet.hasOutdatedCoins else { return false }
        let before = wallet.selectedUtxos
        try await wallet.pickAutomaticCoinsForNewRate(
            algorithm: settings.coinSelectionAlgorithm, payment: app.newOnchainPayment,
            isCurrentSend: { app.sendStateGeneration == reviewedGeneration && swipe.isLatest }
        )
        return wallet.selectedUtxos != before
    }

    private func pickCoinsAgain(of reviewedGeneration: UUID) async throws {
        try await wallet.setUtxoSelection(
            coinSelectionAlgorythm: settings.coinSelectionAlgorithm, payment: app.newOnchainPayment,
            isCurrentSend: { app.sendStateGeneration == reviewedGeneration }
        )
        await calculateTransactionFee()
        try app.ensurePaysReviewed(of: reviewedGeneration)
    }

    /// Nothing was sent, as a coin of the payment was spent meanwhile. Coins that the app picked are picked again and shown
    /// with their fee for a new swipe. Coins the user picked stay.
    private func askWithOtherCoins(of reviewedGeneration: UUID, swipe: SendSwipe, reviewedFeeSats: UInt64) async throws {
        Logger.info("Asking again, a coin of the payment is gone", context: "SendConfirmation")
        let isCurrentSend = { app.sendStateGeneration == reviewedGeneration }
        // The answer was for the coins that are gone
        earlierPayments.forgetAnswer()
        feeReapproval = nil
        guard settings.coinSelectionMethod == .autopilot else {
            // The list to choose from leaves out the coin that is gone
            try? await wallet.loadAvailableUtxos(isCurrentSend: isCurrentSend)
            try app.ensurePaysReviewed(of: reviewedGeneration)
            app.toast(
                type: .error, title: t("wallet__send_error_tx_failed"), description: t("wallet__send_error_coin_gone"),
                accessibilityIdentifier: "SendCoinGoneToast"
            )
            return
        }
        if try await showShrunkMaximum(of: reviewedGeneration, swipe: swipe) {
            return
        }
        do {
            try await pickCoinsAgain(of: reviewedGeneration)
        } catch {
            guard isCurrentSend(), !(error is CancellationError) else { throw CancellationError() }
            Logger.warn("No other coins for the payment: \(OnchainWalletService.redacted(error))", context: "SendConfirmation")
            guard OnchainError.of(error)?.kind == .insufficientFunds else {
                app.toast(type: .error, title: t("other__try_again"))
                return
            }
            let text = OnchainReadinessSource.shared.insufficientSavings(t("other__pay_insufficient_savings_description"))
            app.toast(
                type: .error, title: text.title, description: text.description, accessibilityIdentifier: "InsufficientSavingsToast"
            )
            return
        }
        // Without a fee the review says why
        guard transactionFee > 0 else { return }
        let feeSats = UInt64(transactionFee)
        app.toast(
            type: .warning, title: t(feeSats == reviewedFeeSats ? "wallet__send_error_tx_failed" : "wallet__send_fee_increased_title"),
            description: t("wallet__send_coins_changed", variables: ["amount": currency.primaryAmountText(sats: feeSats)]),
            accessibilityIdentifier: "SendCoinsChangedToast"
        )
    }

    /// The wallet refused the payment because of a coin that cannot be spent any more, and nothing was sent.
    private struct CoinGoneOnReview: Error {}

    /// Whether the wallet can have refused the payment for a coin that is gone. A prepared payment that expired reads the same.
    static func mayLackACoin(_ error: Error) -> Bool {
        guard case OnchainSendAttemptError.preDispatch = error else { return false }
        switch OnchainError.of(error)?.kind {
        case .coinsSpent, .coinsChanged: return true
        default: return false
        }
    }

    /// bitkit-core refused the payment and nothing was sent. The request behind it is ready for another swipe.
    private struct RefusedOnReview: Error {
        let refusal: EarlierPaymentFlow.Refusal
    }

    /// Opens the custom fee over the review, filled in with the rate that works when it can be typed there. Returns whether it can.
    private func raiseFee(_ refusal: OnchainRefusal) -> Bool {
        wallet.namedFeeRate = refusal.minFeeRate
        app.toast(
            type: .error, title: t("wallet__error_sending_title"), description: refusal.text, accessibilityIdentifier: "SendFeeRefusedToast"
        )
        guard let minFeeRate = refusal.minFeeRate, minFeeRate <= SendFeeCustom.highestTypedRate else { return false }
        navigationPath.append(.feeCustom)
        return true
    }

    /// The last step before anything is reserved or sent. Throws when the PIN or biometrics were not given, or when another
    /// payment or a later swipe took the send over meanwhile.
    private func authenticatePayment(of reviewedGeneration: UUID, swipe: SendSwipe, review: SwipedReview) async throws {
        try swipe.ensureIsLatest()
        try ensureIsUnchanged(review, since: swipe)
        try await askForAuthentication(of: reviewedGeneration)
        try app.ensurePaysReviewed(of: reviewedGeneration)
        try ensureIsUnchanged(review, since: swipe)
        try swipe.claim()
    }

    /// The Confirm that replaced the swiped one takes changes, which nobody swiped. Nor is anything paid under a screen that
    /// was opened from it.
    private func ensureIsUnchanged(_ review: SwipedReview, since swipe: SendSwipe) throws {
        guard swipe.isConfirmReplaced else { return }
        let showsConfirm = navigationPath.last == nil || navigationPath.last == .confirm
        guard showsConfirm, swipedReview == review else { throw CancellationError() }
    }

    /// A swipe of the Confirm before this one pays now.
    private var isPaidByEarlierConfirm: Bool {
        app.swipeOwner.isPaying && swipeLock.runs == 0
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

    /// The payment under review, to compare it with the payments from Savings that can still go through.
    private var newOnchainPayment: OnchainNewPayment {
        var payment = app.newOnchainPayment
        payment.recipientName = contactPaymentContact?.displayName
        payment.isFromSavings = Self.spendsSavings(
            walletType: app.selectedWalletToPayFrom, isHardwarePayment: hwSend.isActive, usesUsdt: app.paykitUsesUsdt,
            isRouted: app.paykitSwapRoute != nil || app.paykitRoute?.serviceLeg != nil
        )
        return payment
    }

    private func earlierPaymentReview(of reviewedGeneration: UUID, swipe: SendSwipe, review: SwipedReview) -> EarlierPaymentFlow.Review {
        EarlierPaymentFlow.Review(
            authorize: { try await $0.authorize(isApproved: $1, requests: paykitPaymentRequestManager, proofs: .shared) },
            toast: {
                app.toast(type: $0, title: t("wallet__send_again_title"), description: $1, accessibilityIdentifier: "SendAgainToast")
            },
            contactName: { contactsManager.name(ofAny: $0) },
            amountText: { currency.bitcoinAmountText(sats: $0) },
            isPaid: { allowances?.hasSentPayment($0) == true && allowances?.isPayingAutomatically($0) != true },
            authenticate: { try await authenticatePayment(of: reviewedGeneration, swipe: swipe, review: review) },
            ensureIsCurrent: {
                try app.ensurePaysReviewed(of: reviewedGeneration)
                try swipe.ensureIsLatest()
            },
            showPending: { txid, requestId in
                await navigationPath.append(Self.onchainPendingRoute(txid: txid, requestId: requestId))
            },
            showActivity: { activity in
                navigation.navigate(.activityDetail(.onchain(activity)))
                sheets.hideSheet()
            },
            close: { sheets.hideSheet() },
            raiseFee: { raiseFee($0) }
        )
    }

    /// Whether the app's on-chain wallet pays. A swap or a Spark leg pays an on-chain invoice from spending.
    static func spendsSavings(walletType: WalletType, isHardwarePayment: Bool, usesUsdt: Bool, isRouted: Bool) -> Bool {
        walletType == .onchain && !isHardwarePayment && !usesUsdt && !isRouted
    }

    /// A review locked to a retained fee approved only those signed bytes. Signing anything else there would use a fee the user
    /// never saw, so the review must show the current fee first.
    static func mustReviewCurrentFeeBeforeSigning(
        reviewedRetainedTx: HwFundingSignedTx?,
        rebroadcastTx: HwFundingSignedTx?,
        consentedToNewSignature: Bool
    ) -> Bool {
        guard let reviewedRetainedTx else { return false }
        return consentedToNewSignature || rebroadcastTx?.serializedTx != reviewedRetainedTx.serializedTx
    }

    /// A swap route pays its quote's debit from spending, though the scanned invoice is on-chain, so the amount
    /// warnings read the debit, or the entered amount before a quote.
    static func swapRouteWarningAmountSats(_ route: PaykitSwapRoute, sendAmountSats: UInt64?) -> UInt64 {
        route.quote?.debitSat ?? sendAmountSats ?? 0
    }

    /// A source switch on Confirm needs the router only when it moves a Spark leg's send to Savings, or any send to
    /// Spending, where a Spark leg can carry it: a mixed contact paid from Savings keeps its decoded Lightning payment,
    /// which can't pay past Lightning's limit. The app's own switch to a leg's source asks nothing.
    static func sourceSwitchNeedsReroute(route: PaykitRouteUi?, walletType: WalletType) -> Bool {
        guard let route else { return false }
        if route.serviceLeg != nil {
            return walletType != .lightning
        }
        return walletType == .lightning && route.offersSparkLeg
    }

    /// The wallet switch chooses coins separately from send setup, so the automatic start waits for both. A source the
    /// router refused has nothing to pay, so it never starts.
    static func canStartAutomaticPayment(
        shouldAutomaticallyPay: Bool,
        hasStartedAutomaticPayment: Bool,
        isSetupPending: Bool,
        isPreparingWallet: Bool,
        isRouteRefused: Bool = false
    ) -> Bool {
        shouldAutomaticallyPay && !hasStartedAutomaticPayment && !isSetupPending && !isPreparingWallet && !isRouteRefused
    }

    static func requiresManualConfirmation(isAutomatic: Bool, isHardwarePayment: Bool) -> Bool {
        isAutomatic && isHardwarePayment
    }

    /// A missing rate that has not failed is still loading, so the automatic payment waits instead of asking for a swipe.
    static func automaticPaymentAwaitsFeeRate(isFeeRateMissing: Bool, feeRateLoadFailed: Bool) -> Bool {
        isFeeRateMissing && !feeRateLoadFailed
    }

    /// An automatic on-chain payment must not be sent before its fee is known, because the fee warnings read it.
    static func automaticPaymentLacksFee(walletType: WalletType, transactionFee: Int) -> Bool {
        walletType == .onchain && transactionFee <= 0
    }

    static func privatePaymentListOutcomeForLightningFailure(
        paymentSubmitted: Bool,
        proofFailureWasDefinite: Bool
    ) -> PrivatePaymentListSendOutcome {
        paymentSubmitted || !proofFailureWasDefinite ? .uncertain : .definitePreBroadcastFailure
    }

    static func privatePaymentListOutcomeAfterFailure(
        currentOutcome: PrivatePaymentListSendOutcome,
        walletType: WalletType,
        onchainPaymentStarted: Bool,
        error: Error
    ) -> PrivatePaymentListSendOutcome {
        guard walletType == .onchain else { return currentOutcome }
        guard onchainPaymentStarted else { return .definitePreBroadcastFailure }
        if let attemptError = error as? OnchainSendAttemptError, case .preDispatch = attemptError {
            return .definitePreBroadcastFailure
        }
        return .uncertain
    }

    private func showEarlierSendIfRepeat(of reviewedGeneration: UUID) async throws -> Bool {
        // A contact's payment keeps its request, proof and route steps, so only a plain invoice is decided here.
        guard app.selectedWalletToPayFrom == .lightning, app.contactPaymentContext == nil, app.paykitSwapRoute == nil,
              app.paykitRoute?.serviceLeg == nil, let invoice = app.scannedLightningInvoice else { return false }
        let paymentHash = invoice.paymentHash.hex
        let swipe = swipedPayment
        let visit = screenVisit
        let earlierSend: Activity?
        do {
            earlierSend = try await CoreService.shared.activity.getActivity(id: paymentHash)
        } catch {
            Logger.warn("Failed to read an earlier send of '\(paymentHash)': \(error)", context: "SendConfirmationView")
            earlierSend = nil
        }
        // Leaving Confirm or a changed payment while reading stops this swipe.
        guard !visit.isLeft, swipedPayment == swipe else { throw CancellationError() }
        try app.ensurePaysReviewed(of: reviewedGeneration)
        do {
            guard let earlierSentSats = try Self.earlierLightningSendSats(earlierSend, bolt11: invoice.bolt11) else { return false }
            Logger.info("Showed the earlier send of '\(paymentHash)' for paying it again", context: "SendConfirmationView")
            wallet.sendAmountSats = earlierSentSats
            navigationPath.append(.success(paymentId: paymentHash))
        } catch {
            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .confirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: invoice.bolt11
            )))
        }
        return true
    }

    static func earlierLightningSendSats(_ activity: Activity?, bolt11: String) throws -> UInt64? {
        guard case let .lightning(earlier) = activity, earlier.txType == .sent, earlier.status == .succeeded else { return nil }
        // A send recorded without its invoice ("No invoice", "migrated:<id>") cannot tell which invoice it paid.
        guard earlier.invoice.lowercased().hasPrefix("ln") else { return nil }
        guard earlier.invoice.caseInsensitiveCompare(bolt11) == .orderedSame else {
            Logger.warn("Refused paying '\(earlier.id)', another invoice with its hash was paid", context: "SendConfirmationView")
            throw InvoiceAlreadyPaidError()
        }
        return earlier.value
    }

    static func sendLightningPayment<Result>(
        invoiceAmountSats: UInt64,
        reviewedAmountSats: UInt64,
        request: PaykitPaymentRequest?,
        authorize: @escaping (PaykitPaymentRequest) async throws -> Void,
        onAuthorizationFailure: @escaping (Error) async -> Void,
        send: (_ recheckBeforeSubmission: @escaping () async throws -> Void) async throws -> Result
    ) async throws -> Result {
        do {
            guard invoiceAmountSats == 0 || invoiceAmountSats == reviewedAmountSats else {
                throw PaykitPaymentRequestError.amountMismatch
            }
            if let request {
                try await authorize(request)
            }
        } catch {
            await onAuthorizationFailure(error)
            throw error
        }
        // The send runs this again after its last await before submission, so a contact blocked meanwhile isn't paid.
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

    static func sendOnchainPayment<Result>(
        request: PaykitPaymentRequest?,
        prepareBroadcast: @escaping (PaykitPaymentRequest) async throws -> Void,
        authorize: @escaping (PaykitPaymentRequest) async throws -> Void,
        onAuthorizationFailure: @escaping (Error) async throws -> Void,
        onAuthorized: @escaping (PaykitPaymentRequest) async throws -> Void,
        send: (@escaping () async throws -> Void) async throws -> Result
    ) async throws -> Result {
        try await send {
            guard let request else { return }
            // A refusal fails the started proof before the send's guard is cleared, so a kill between the two can't
            // leave a started proof without its guard.
            func orRollBack(_ step: (PaykitPaymentRequest) async throws -> Void) async throws {
                do {
                    try await step(request)
                } catch {
                    try await onAuthorizationFailure(error)
                    throw error
                }
            }
            try await prepareBroadcast(request)
            try await orRollBack(authorize)
            try await orRollBack(onAuthorized)
            // `onAuthorized` awaits, so the request is authorized again after it, right before the broadcast.
            try await orRollBack(authorize)
        }
    }

    static func isUnsentBlockedRequest(
        _ requestId: PaykitPaymentRequest.ID?, onchainPaymentStarted: Bool, error: Error
    ) -> Bool {
        guard !onchainPaymentStarted, let requestId,
              let attemptError = error as? OnchainSendAttemptError,
              case let .blocked(previous) = attemptError, let previous
        else { return false }
        return previous.requestId != requestId
    }

    static func isFeeRateMissing(walletType: WalletType, isHardwarePayment: Bool, feeRate: UInt32?) -> Bool {
        walletType == .onchain && !isHardwarePayment && feeRate == nil
    }

    /// The spinner shows the swipe in full colour. It lasts from the fee rate to the end of the fee calculation, so that the
    /// swipe of savings that are ready is never dimmed in between. While savings cannot send, what is prepared for them shows
    /// none, so that the swipe is dimmed from the first frame.
    static func isSwipeLoading(
        hasStartedAutomaticPayment: Bool,
        isFeeRateMissing: Bool,
        feeRateLoadFailed: Bool,
        isPreparingRequest: Bool = false,
        isSetupPending: Bool = false,
        isSubmittingPayment: Bool = false,
        isPreparingWallet: Bool = false,
        isPreparingOnchainSend: Bool = false,
        isAwaitingSavings: Bool = false
    ) -> Bool {
        isSubmittingPayment || isPreparingRequest || isSetupPending || hasStartedAutomaticPayment
            || (!isAwaitingSavings && (isPreparingWallet || isPreparingOnchainSend || (isFeeRateMissing && !feeRateLoadFailed)))
    }

    private func openManualCoinSelection() async throws {
        guard let context = confirmationContext else { return }
        func isCurrentSend() -> Bool {
            !Task.isCancelled && confirmationContext == context
        }
        guard isCurrentSend() else { throw CancellationError() }
        do {
            try await wallet.loadAvailableUtxos(isCurrentSend: isCurrentSend)
            guard isCurrentSend() else { throw CancellationError() }
            navigationPath.append(.utxoSelection)
        } catch {
            guard isCurrentSend(), !(error is CancellationError) else { throw CancellationError() }
            Logger.error("Failed to reload UTXOs for manual selection: \(error)")
            showManualCoinSelectionError()
            throw error
        }
    }

    private func showManualCoinSelectionError() {
        app.toast(type: .error, title: t("other__try_again"))
    }

    private func showFeeRateUnavailableToast() {
        app.toast(
            type: .error,
            title: t("wallet__send_fee_rate_unavailable_title"),
            description: t("wallet__send_fee_rate_unavailable_text")
        )
    }

    private func retryFeeRate() async {
        do {
            try await wallet.loadFeeRateWithRetry(speed: settings.defaultTransactionSpeed)
        } catch is CancellationError {
            return
        } catch {
            Logger.error("Failed to retry fee rate: \(error)")
        }
    }

    static func requireManualCoinSelection(
        walletType: WalletType,
        isHardwarePayment: Bool,
        coinSelectionMethod: CoinSelectionMethod,
        selectedUtxos: [OnchainUtxo]?,
        prepareSelection: () async throws -> Void
    ) async throws {
        guard needsManualCoinSelection(
            walletType: walletType,
            isHardwarePayment: isHardwarePayment,
            coinSelectionMethod: coinSelectionMethod,
            selectedUtxos: selectedUtxos
        ) else { return }
        try await prepareSelection()
        throw CancellationError()
    }

    static func needsManualCoinSelection(
        walletType: WalletType,
        isHardwarePayment: Bool,
        coinSelectionMethod: CoinSelectionMethod,
        selectedUtxos: [OnchainUtxo]?
    ) -> Bool {
        walletType == .onchain && !isHardwarePayment && coinSelectionMethod == .manual && selectedUtxos?.isEmpty != false
    }

    static func isSwipeDisabled(
        walletType: WalletType,
        isHardwarePayment: Bool,
        isHardwareConfirmationUnavailable: Bool,
        feeRate: UInt32?,
        isPreparingRequest: Bool = false,
        isSetupPending: Bool = false,
        isPreparingWallet: Bool = false,
        isAmountReviewRequired: Bool = false,
        isPreparingOnchainSend: Bool = false,
        isRouteRefused: Bool = false,
        isAwaitingSavings: Bool = false
    ) -> Bool {
        isAwaitingSavings || isAmountReviewRequired || isPreparingRequest || isSetupPending || isPreparingWallet || isPreparingOnchainSend ||
            isRouteRefused
            || isHardwareConfirmationUnavailable
            || isFeeRateMissing(walletType: walletType, isHardwarePayment: isHardwarePayment, feeRate: feeRate)
    }

    private var isFeeRateMissing: Bool {
        Self.isFeeRateMissing(
            walletType: app.selectedWalletToPayFrom,
            isHardwarePayment: hwSend.isActive,
            feeRate: wallet.selectedFeeRateSatsPerVByte
        )
    }

    private var isSwipeDisabled: Bool {
        Self.isSwipeDisabled(
            walletType: app.selectedWalletToPayFrom,
            isHardwarePayment: hwSend.isActive,
            isHardwareConfirmationUnavailable: isHardwareConfirmationUnavailable,
            feeRate: wallet.selectedFeeRateSatsPerVByte,
            isPreparingRequest: preparingRequest != nil,
            isSetupPending: isRequestSetupPending,
            isPreparingWallet: walletSwitchContext != nil,
            isAmountReviewRequired: requiresAmountReview,
            isPreparingOnchainSend: isPreparingOnchainSend,
            isRouteRefused: refusedRouteSource == app.selectedWalletToPayFrom,
            isAwaitingSavings: isAwaitingSavings
        )
    }

    private var isAwaitingSavings: Bool {
        Self.awaitsSavings(spendsSavings: spendsSavings, state: onchain.current.state)
    }

    /// Whether the swipe is dimmed because savings cannot send yet and will without the user's help. It is known before
    /// Confirm opens, and lasts until savings can send. Savings that are unavailable say so at the swipe.
    static func awaitsSavings(spendsSavings: Bool, state: OnchainReadiness.State) -> Bool {
        spendsSavings && (state == .opening || state == .catchingUp)
    }

    /// The note for `awaitsSavings`. None in the moment in which the wallet opens, as on the other screens.
    static func showsSavingsWait(spendsSavings: Bool, state: OnchainReadiness.State) -> Bool {
        spendsSavings && state == .catchingUp
    }

    private var showsSavingsWait: Bool {
        Self.showsSavingsWait(spendsSavings: spendsSavings, state: onchain.current.state)
    }

    private var spendsSavings: Bool {
        Self.spendsSavings(
            walletType: app.selectedWalletToPayFrom, isHardwarePayment: hwSend.isActive, usesUsdt: app.paykitUsesUsdt,
            isRouted: app.paykitSwapRoute != nil || app.paykitRoute?.serviceLeg != nil
        )
    }

    private var isPreparingOnchainSend: Bool {
        isPreparingDirectOnchainSend
            || Self.isCalculatingOnchainFee(calculationId: onchainFeeCalculationId, latestCalculationId: feeCalculationId)
    }

    /// A hardware preview that fails leaves no fee to send with, so Confirm is left with the reason; a contact payment
    /// has its own amount review. After a funding switch Confirm stays, so another source can still be picked.
    static func leavesConfirmAfterFeeFailure(isHardwarePayment: Bool, isContactPayment: Bool, afterFundingSwitch: Bool) -> Bool {
        isHardwarePayment && !isContactPayment && !afterFundingSwitch
    }

    /// Coins picked from stored coins before this run's sync are picked again once it lands, unless the send was approved
    /// with them or is paying, or the service asked to approve a higher fee for them.
    static func reselectsStoredCoins(
        selectionPredatesSync: Bool,
        hasSyncedOnchain: Bool,
        isSendApproved: Bool,
        isSubmittingPayment: Bool,
        hasFeeReapproval: Bool
    ) -> Bool {
        selectionPredatesSync && hasSyncedOnchain && !isSendApproved && !isSubmittingPayment && !hasFeeReapproval
    }

    private var reselectsStoredCoins: Bool {
        Self.reselectsStoredCoins(
            selectionPredatesSync: wallet.selectionPredatesSync,
            hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart,
            isSendApproved: Self.isSendApproved(isSwipeRunning: swipeLock.isRunning, route: navigationPath.last),
            isSubmittingPayment: isSubmittingPayment,
            hasFeeReapproval: feeReapproval != nil
        )
    }

    /// A send whose swipe runs, or that went past Confirm, was approved with the fee shown then.
    static func isSendApproved(isSwipeRunning: Bool, route: SendRoute?) -> Bool {
        isSwipeRunning || route.map(SendSheet.isPastReview) == true
    }

    /// Whether Confirm works out the fee when it shows. An approved payment from Savings keeps the one it was approved with.
    static func needsFeeOnAppear(isSendApproved: Bool, spendsSavings: Bool) -> Bool {
        !(isSendApproved && spendsSavings)
    }

    /// The hardware wallet with the largest balance, when it covers the amount, used only when Savings is short of it, so
    /// any other coin-selection failure is reported instead. The wallet's fee preview decides whether it can pay; a smaller
    /// wallet cannot pay what the largest cannot.
    static func hardwareWalletCovering(
        amount: UInt64,
        savingsBalanceSats: UInt64,
        balances: [(walletId: String, balanceSats: UInt64)]
    ) -> String? {
        guard savingsBalanceSats < amount, let largest = balances.max(by: { $0.balanceSats < $1.balanceSats }),
              largest.balanceSats >= amount
        else { return nil }
        return largest.walletId
    }

    /// A failed preview of the Savings fallback wallet is insufficient funds when the compose reports it, or when the amount
    /// leaves less than the fee reserve; any other failure, such as Electrum being unreachable, keeps Try again.
    static func isSavingsFallbackShortOfFee(
        fallbackWalletId: String?,
        walletId: String?,
        previewErrorDetail: String?,
        amountSats: UInt64,
        balanceSats: UInt64,
        feeReserveSats: UInt64
    ) -> Bool {
        guard fallbackWalletId != nil, fallbackWalletId == walletId else { return false }
        // The compose's coin selection names the shortfall, which can exceed the reserve when many inputs are spent.
        if previewErrorDetail?.localizedCaseInsensitiveContains("insufficient funds") == true {
            return true
        }
        return balanceSats < feeReserveSats || amountSats > balanceSats - feeReserveSats
    }

    /// Only the newest fee calculation can hold the swipe, so a calculation superseded by a funding switch never leaves it disabled.
    static func isCalculatingOnchainFee(calculationId: Int?, latestCalculationId: Int) -> Bool {
        calculationId == latestCalculationId
    }

    private func requiresManualConfirmation(isAutomatic: Bool) -> Bool {
        Self.requiresManualConfirmation(
            isAutomatic: isAutomatic,
            isHardwarePayment: hwSend.isActive
        )
    }

    private func showManualConfirmation(reason: String) {
        Logger.info("Opening manual confirmation for first subscription payment: \(reason)")
        hasStartedAutomaticPayment = false
        requiresPaymentConfirmation = true
        showDetails = true
    }

    private func contactRecipient(_ contact: PubkyContact) -> some View {
        HStack(spacing: 8) {
            PubkyContactAvatar(contact: contact, size: 24)

            BodySSBText(contact.displayName)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("ReviewContactRecipient")
    }

    private var oneOffPaymentRequest: PaykitPaymentRequest? {
        if let preparingRequest {
            return preparingRequest
        }
        guard let request = app.contactPaymentContext?.incomingPaymentRequest, request.billingPeriod == nil else {
            return nil
        }

        return request
    }

    private var contactSectionTitle: String {
        guard let request = oneOffPaymentRequest else { return t("wallet__send_to") }
        return request.isMerchantRequest ? t("wallet__send_to") : t("wallet__payment_request_contact")
    }

    private var oneOffPaymentRequestNote: String? {
        guard let note = oneOffPaymentRequest?.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else {
            return nil
        }

        return note
    }

    /// A swap result belongs to the sheet and quote that started it; a nil start never matches, so a dismissed sheet
    /// cannot pass, and a payment edited from Amount in the same sheet holds a fresh quote or none.
    static func isSwapRouteResultCurrent(
        startedIn startedPresentationID: UUID?,
        active activePresentationID: UUID?,
        quoteId: String,
        activeQuoteId: String?
    ) -> Bool {
        startedPresentationID != nil && startedPresentationID == activePresentationID && quoteId == activeQuoteId
    }

    /// Only a swap bitkit-core failed ends a sent hold payment for sure; any other claim error leaves it open.
    static func isDefiniteSwapFailure(_ error: Error) -> Bool {
        guard case PubkySwapClaimError.failed = error else { return false }
        return true
    }

    private func performSwapRoutedPayment(_ quote: PubkySwapRouteQuote) async {
        isSubmittingPayment = true
        defer { isSubmittingPayment = false }
        let contactPaymentContext = app.contactPaymentContext
        // The claim can land after the sheet is dismissed, when another send may be open, or after the user went back
        // to Amount in the same sheet, which quotes the edited payment afresh.
        let startedPresentationID = sheets.activeSheetConfiguration?.presentationID
        func isSendCurrent() -> Bool {
            Self.isSwapRouteResultCurrent(
                startedIn: startedPresentationID,
                active: sheets.activeSheetConfiguration?.presentationID,
                quoteId: quote.quoteId,
                activeQuoteId: app.paykitSwapRoute?.quote?.quoteId
            )
        }
        var createdMetadataPaymentId: String?
        var isHandedOver = false
        do {
            // The quote must deliver the amount the user confirmed.
            guard quote.deliveredSat == wallet.sendAmountSats else { throw PaykitPaymentRequestError.amountMismatch }
            let payment = try await PubkySwapsRouteService.commit(quoteId: quote.quoteId)
            Logger.info("Committed Pubky Swaps route \(payment.swapId)", context: "SendConfirmation")
            guard case let .lightning(holdInvoice) = try await decode(invoice: payment.invoice) else {
                throw AppError(message: t("common__error_body"), debugMessage: "Swap hold invoice is not a Lightning invoice")
            }
            let paymentHash = holdInvoice.paymentHash.hex
            createdMetadataPaymentId = paymentHash
            await createPreActivityMetadata(paymentId: paymentHash, paymentHash: paymentHash)
            // The hold invoice settles only after the claim reveals the preimage, so its payment stays pending until then.
            isHandedOver = true
            _ = try await LightningService.shared.send(bolt11: payment.invoice)
            // The hold payment's tags stay with it from here.
            createdMetadataPaymentId = nil
            // The provider settles the hold payment once it sees the claim, so the send waits on it like a pending
            // Lightning payment. Pending has no way back to Amount, where a fresh quote could pay the contact twice.
            app.addPendingPaymentHash(paymentHash, contactPaymentContext: contactPaymentContext)
            if isSendCurrent() {
                navigationPath.append(.pending(paymentHash: paymentHash, retryRoute: .amount, paymentRequest: payment.invoice))
            }
            driveSwapClaim(payment, paymentHash: paymentHash, contactPaymentContext: contactPaymentContext, isSendCurrent: isSendCurrent)
        } catch {
            Logger.error("Pubky Swaps route payment failed: \(error)", context: "SendConfirmation")
            if EarlierPaymentFlow.wasNotMade(error, isHandedOver: isHandedOver) {
                earlierPayments.takeBackNote()
            }
            if let paymentId = createdMetadataPaymentId {
                try? await CoreService.shared.activity.deletePreActivityMetadata(paymentId: paymentId)
            }
            guard isSendCurrent() else {
                if !(error is CancellationError) {
                    app.toast(
                        type: .error,
                        title: t("wallet__toast_payment_failed_title"),
                        description: t("wallet__payment_failed_description"),
                        accessibilityIdentifier: "PaymentFailedToast"
                    )
                }
                return
            }
            // bitkit-core spends a quote on its first commit, and a refused one is no better, so a retry starts from
            // the amount, where Continue asks for a fresh quote.
            app.paykitSwapRoute?.quote = nil
            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .amount,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: nil
            )))
        }
    }

    /// Drives a paid swap to its claim; the hold payment's own events finish the send.
    private func driveSwapClaim(
        _ payment: PubkySwapRoutePayment,
        paymentHash: String,
        contactPaymentContext: ContactPaymentContext?,
        isSendCurrent: @escaping () -> Bool
    ) {
        let eventId = "swap-route-\(payment.swapId)"
        let claim = Task { try await PubkySwapsRouteService.awaitClaim(swapId: payment.swapId) }
        // A failed hold payment ends the wait at once instead of polling the swap until the claim timeout.
        wallet.addOnEvent(id: eventId) { event in
            guard case let .payment(.failed(_, failedHash, _)) = event, failedHash == paymentHash else { return }
            claim.cancel()
        }
        Task { @MainActor in
            defer { wallet.removeOnEvent(id: eventId) }
            do {
                _ = try await claim.value
                Logger.info("Claimed Pubky Swaps route \(payment.swapId)", context: "SendConfirmation")
                // The claim pays the contact's address: the wallet's own record of the payment is the hold invoice's debit.
                await syncContactForActivity(paymentId: paymentHash, contactPaymentContext: contactPaymentContext)
            } catch {
                // A failed hold payment cancels the wait, and its tags go with it.
                if error is CancellationError {
                    try? await CoreService.shared.activity.deletePreActivityMetadata(paymentId: paymentHash)
                }
                guard Self.isDefiniteSwapFailure(error) else {
                    // The hold payment failed, or the wait ran out while the provider may still settle it.
                    Logger.warn("Pubky Swaps route \(payment.swapId) not claimed: \(error)", context: "SendConfirmation")
                    return
                }
                // A failed swap never reveals the preimage, so its hold payment cannot settle and a retry is safe.
                Logger.error("Pubky Swaps route \(payment.swapId) failed: \(error)", context: "SendConfirmation")
                try? await CoreService.shared.activity.deletePreActivityMetadata(paymentId: paymentHash)
                if isSendCurrent() {
                    app.paykitSwapRoute?.quote = nil
                }
                app.failPendingPayment(paymentHash)
            }
        }
    }

    /// A request's Confirm opens with fixed terms and no amount screen, so the router is asked here: Direct switches the
    /// send to the endpoint it picks, and a Spark leg pays an on-chain request from Spending. A source switch on Confirm
    /// asks it again for any contact payment, so a leg never pays a send the payer moved to Savings.
    private func routeContactPaymentOnConfirm(sourceChanged: Bool = false) async {
        // A swap route pays its own quote, so the router never adds a Spark leg beside it.
        guard let context = app.contactPaymentContext, app.paykitSwapRoute == nil, !app.paykitUsesUsdt, !hwSend.isActive,
              !isSubmittingPayment else { return }
        let request = context.incomingPaymentRequest
        if !sourceChanged {
            guard let request, routedIncomingRequestId != request.id else { return }
        }
        guard let route = app.paykitRoute ?? PaykitRouteService.routeUi(for: context, canRouteThroughSpark: PaykitRouteService.canRouteThroughSpark)
        else { return }
        let amountSats: UInt64
        if let request {
            let amount = app.paykitPaymentTerms?.amount ?? request.amount
            guard amount.asset == .btc else { return }
            amountSats = amount.atomic
        } else {
            amountSats = route.deliveredSat ?? wallet.sendAmountSats ?? 0
        }
        guard amountSats > 0 else { return }
        if let request {
            routedIncomingRequestId = request.id
            // A request has no amount screen to pick its source, so pick it as that screen would: Savings when it covers
            // the amount and fee, otherwise Spending, where the Spark leg can carry it.
            if !sourceChanged, app.selectedWalletToPayFrom == .onchain, app.scannedLightningInvoice == nil, app.lnurlPayData == nil,
               await Self.requestStartsOnSpending(
                   savingsSendableSats: wallet.savingsSendableSats(address: app.scannedOnchainInvoice?.address),
                   amountSats: amountSats,
                   offersSparkLeg: route.offersSparkLeg
               )
            {
                skipNextSourceReroute = true
                app.selectedWalletToPayFrom = .lightning
            }
        }
        let walletType = app.selectedWalletToPayFrom
        let source: PaykitRouteService.Source = walletType == .lightning ? .spending : .savings
        let outcome = await app.routeContactPayment(
            route,
            amountSats: amountSats,
            source: source,
            lightningSpendableSats: PaykitRouteService.lightningSpendableSats(source: source, maxSendLightningSats: wallet.maxSendLightningSats),
            onchainSpendableSats: source == .savings ? UInt64(max(0, wallet.spendableOnchainBalanceSats)) : 0,
            request: request
        )
        // The first call when Confirm opens keeps a refusal too, so a request with no route offers no swipe.
        refusedRouteSource = Self.refusedRouteSource(after: outcome, on: walletType, previous: refusedRouteSource)
        if Self.reroutePaysLnurl(
            outcome: outcome,
            walletType: app.selectedWalletToPayFrom,
            hasInvoice: app.scannedLightningInvoice != nil,
            hasLnurl: app.lnurlPayData != nil
        ) {
            navigationPath.append(.lnurlPayConfirm)
        }
    }

    /// Confirm has no LNURL send, so a Direct LNURL pick from Spending pays on the LNURL's own confirm, as one picked on
    /// Continue does.
    static func reroutePaysLnurl(outcome: PaykitRouteOutcome, walletType: WalletType, hasInvoice: Bool, hasLnurl: Bool) -> Bool {
        outcome == .direct && walletType == .lightning && hasLnurl && !hasInvoice
    }

    /// A source the router refused on Confirm keeps the swipe off while it's selected, so nothing consumes the contact's
    /// private list for a send with nothing to pay; another source is still payable. A late outcome for a source never
    /// clears another one's refusal.
    static func refusedRouteSource(after outcome: PaykitRouteOutcome, on walletType: WalletType, previous: WalletType?) -> WalletType? {
        if outcome == .refused {
            return walletType
        }
        if outcome == .stale {
            return previous
        }
        return previous == walletType ? nil : previous
    }

    static func requestStartsOnSpending(savingsSendableSats: UInt64, amountSats: UInt64, offersSparkLeg: Bool) -> Bool {
        offersSparkLeg && savingsSendableSats < amountSats
    }

    /// Where a failed leg goes: a leg Spark refused before sending paid nothing, so its failure offers Try Again; any
    /// other failure may have sent it, so it stays pending until Spark's journal settles it.
    static func serviceLegFailureRoute(
        _ error: Error,
        attempt: SparkWithdrawalAttempt,
        routingCacheResetAttempted: Bool
    ) -> SendRoute {
        guard let refusal = error as? SparkWithdrawalNotSent else {
            return .sparkWithdrawalPending(attempt)
        }
        return .failure(SendFailureContext(
            error: refusal.underlying,
            retryRoute: .confirm,
            routingCacheResetAttempted: routingCacheResetAttempted,
            paymentRequest: nil
        ))
    }

    /// Withdraws from Spark to the contact's on-chain address. A request it pays gets an on-chain proof with the
    /// withdrawal's txid; the proof is started before the send, and Spark's journal settles it if the app stops mid-send.
    private func performServiceRoutedPayment(_ leg: ServiceRouteLeg) async {
        let paymentActivity = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(paymentActivity) }
        isSubmittingPayment = true
        defer { isSubmittingPayment = false }
        let generation = app.sendStateGeneration
        let paymentTerms = app.paykitPaymentTerms
        let context = app.contactPaymentContext
        let request = context?.incomingPaymentRequest
        var proofRequest: SparkContactWithdrawal.PaykitRequest?
        var markProofStarted: (() async throws -> Void)?
        do {
            // The selected conversion quote's expiry bounds the send too, as on a direct send.
            let paymentDeadline = try request?.submissionDeadline(quoteId: paymentTerms?.quoteId)
            if let request {
                guard let privateContext = context?.privatePaymentContext else { throw PaykitPaymentRequestError.requestUnavailable }
                let identity = try await PaykitRouteService.startLegRequestProof(
                    prepareProof: {
                        try await PaykitPaymentProofService.shared.prepare(
                            request: request,
                            paymentAppId: privateContext.paymentAppId(for: leg.endpoint.methodId),
                            paymentEndpointIdentifier: leg.endpoint.methodId,
                            kind: .onchain,
                            paymentTerms: paymentTerms
                        )
                    },
                    prepareRequest: {
                        try await prepareIncomingPaymentRequest()
                        // A link opened meanwhile leaves the request unprepared, so nothing is paid for it.
                        try app.ensurePaysReviewed(of: generation)
                    },
                    paymentIdentity: { try await PaykitPaymentProofService.shared.onchainPaymentIdentity(requestId: request.id) },
                    cancelProof: { await PaykitPaymentProofService.shared.cancelPreparation(request) },
                    releasePaymentList: { await context?.resolvePrivatePaymentListConsumption(.definitePreBroadcastFailure) }
                )
                // The proof and the journal keep the list version this send consumed, so dropping the withdrawal as
                // unsent gives the list back, also after a kill before the proof started.
                let previousVersion = await PrivatePaykitService.shared.consumedPaymentListVersion(
                    publicKey: request.counterparty,
                    attemptId: context?.id
                )
                proofRequest = SparkContactWithdrawal.PaykitRequest(
                    id: request.id,
                    identity: identity,
                    paymentList: privateContext.paymentListVersion.map {
                        SparkContactWithdrawal.PaymentList(version: $0, previousVersion: previousVersion)
                    }
                )
                // Spark's withdrawal runs this once its journal is written, so recovery owns the started proof.
                markProofStarted = {
                    try await PaykitPaymentProofService.shared.markOnchainPaymentStarted(
                        request,
                        address: leg.endpoint.value,
                        paymentIdentity: identity,
                        privatePaymentListVersion: privateContext.paymentListVersion,
                        previousPrivatePaymentListVersion: previousVersion,
                        sparkWithdrawal: true
                    )
                }
            }
            let txid: String
            do {
                txid = try await PaykitRouteService.payReportingAllowance(
                    beginAllowance: {
                        guard let request else { return nil }
                        return try await PaykitAllowanceExecutor.shared.beginManualPayment(
                            request,
                            paymentEndpointIdentifier: leg.endpoint.methodId
                        )
                    },
                    authorize: {
                        if let request {
                            try await paykitPaymentRequestManager.ensurePaymentAllowed(request)
                        }
                    },
                    markSending: { try await PaykitAllowanceExecutor.shared.manualOnchainPaymentSending(attemptId: $0) },
                    finishAllowance: {
                        await PaykitAllowanceExecutor.shared.finishManualPayment(attemptId: $0, outcome: $1, transactionId: $2)
                    }
                ) { beforeSend in
                    try await withoutActuallyEscaping(beforeSend) { beforeSend in
                        try await PaykitRouteService.pay(
                            leg,
                            contact: context?.publicKey,
                            request: proofRequest,
                            tags: tagManager.selectedTagsArray,
                            paymentDeadline: paymentDeadline,
                            beforeSend: {
                                try await markProofStarted?()
                                try await beforeSend()
                            }
                        )
                    }
                }
            } catch {
                // Refused before Spark's send: nothing left, so this call's started proof goes. After it, the journal settles it.
                let refusedBeforeSend = error is SparkWithdrawalNotSent
                if refusedBeforeSend {
                    earlierPayments.takeBackNote()
                }
                if let proofRequest, PaykitRouteService.legFailureReleasesProof(
                    error,
                    openJournalRequest: SparkManager.pendingContactWithdrawal?.request,
                    proofRequest: proofRequest
                ) {
                    await PaykitPaymentProofService.shared.failSparkOnchainPayment(requestId: proofRequest.id, identity: proofRequest.identity)
                }
                if refusedBeforeSend, let request {
                    // A refusal before the proof was marked started leaves it prepared; started proofs stay as they are.
                    await PaykitPaymentProofService.shared.cancelPreparation(request)
                }
                await context?.resolvePrivatePaymentListConsumption(refusedBeforeSend ? .definitePreBroadcastFailure : .uncertain)
                Logger.error("Service route payment failed: \(error)", context: "SendConfirmation")
                navigationPath.append(Self.serviceLegFailureRoute(
                    error,
                    attempt: SparkWithdrawalAttempt(address: leg.endpoint.value, amountSats: leg.deliveredSat, requestId: request?.id),
                    routingCacheResetAttempted: routingCacheResetAttempted
                ))
                return
            }
            await context?.resolvePrivatePaymentListConsumption(.succeeded)
            Logger.info("Paid Paykit contact through \(leg.service)", context: "SendConfirmation")
            navigationPath.append(.success(paymentId: txid))
        } catch is CancellationError where app.sendStateGeneration != generation {
            earlierPayments.takeBackNote()
            return
        } catch {
            // Nothing of the leg was sent yet
            earlierPayments.takeBackNote()
            Logger.error("Service route payment failed: \(error)", context: "SendConfirmation")
            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .confirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: nil
            )))
        }
    }

    /// Pending and Sent read the amount from the wallet. So does the review of a link opened while `generation` was being paid,
    /// which keeps its own.
    static func showSentAmount(_ sats: UInt64, of generation: UUID, app: AppViewModel, wallet: WalletViewModel) {
        guard app.sendStateGeneration == generation else { return }
        wallet.sendAmountSats = sats
    }

    private func performPayment(isAutomatic: Bool, reviewedFeeSats: UInt64) async throws {
        let paymentActivity = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(paymentActivity) }
        isSubmittingPayment = true
        defer { isSubmittingPayment = false }
        // What is paid is read before the first wait, as a link opened meanwhile replaces it.
        let generation = app.sendStateGeneration
        let walletType = app.selectedWalletToPayFrom
        let lightningInvoice = walletType == .lightning ? app.scannedLightningInvoice : nil
        let onchainInvoice = walletType == .onchain ? app.scannedOnchainInvoice : nil
        let reviewedAmount = wallet.sendAmountSats
        let paymentTerms = app.paykitPaymentTerms
        var createdMetadataPaymentId: String? = nil
        let contactPaymentContext = app.contactPaymentContext
        let contactPublicKey = contactPaymentContext?.publicKey
        let incomingPaymentRequest = contactPaymentContext?.incomingPaymentRequest
        var shouldCancelPaymentProof = false
        var preparedPaymentProof: (endpointIdentifier: String, kind: PaykitPaymentProofKind, appId: String)?
        var onchainPaymentStarted = false
        var lightningPaymentSubmitted = false
        var isHandedOver = false
        var originalPaymentIdentity: String?
        var privatePaymentListOutcome = PrivatePaymentListSendOutcome.definitePreBroadcastFailure
        var manualAllowanceAttemptId: String?
        var onchainSend: (address: String, requestedSats: UInt64, isMaxAmount: Bool)?

        do {
            try validateIncomingPaymentRequestContext(contactPaymentContext)
            try validateIncomingPaymentRequestAmounts(contactPaymentContext)
            if let incomingPaymentRequest {
                let proof = try paymentProofPreparation()
                guard let privateContext = contactPaymentContext?.privatePaymentContext else {
                    throw PaykitPaymentRequestError.requestUnavailable
                }
                let paymentAppId = try privateContext.paymentAppId(for: proof.endpointIdentifier)
                try await PaykitPaymentProofService.shared.prepare(
                    request: incomingPaymentRequest,
                    paymentAppId: paymentAppId,
                    paymentEndpointIdentifier: proof.endpointIdentifier,
                    kind: proof.kind,
                    paymentTerms: paymentTerms
                )
                preparedPaymentProof = (proof.endpointIdentifier, proof.kind, paymentAppId)
                if proof.kind == .onchain {
                    originalPaymentIdentity = try await PaykitPaymentProofService.shared.onchainPaymentIdentity(requestId: incomingPaymentRequest.id)
                }
                shouldCancelPaymentProof = true
            }
            try await prepareIncomingPaymentRequest()
            // As for a hardware payment, a link opened meanwhile isn't a failure of this one.
            try app.ensurePaysReviewed(of: generation)
            try validateIncomingPaymentRequestContext(contactPaymentContext)

            if requiresManualConfirmation(isAutomatic: isAutomatic) {
                if shouldCancelPaymentProof, let incomingPaymentRequest {
                    await PaykitPaymentProofService.shared.cancelPreparation(incomingPaymentRequest)
                }
                showManualConfirmation(reason: "hardware wallet")
                return
            }

            if let incomingPaymentRequest, let preparedPaymentProof {
                manualAllowanceAttemptId = try await PaykitAllowanceExecutor.shared.beginManualPayment(
                    incomingPaymentRequest,
                    paymentEndpointIdentifier: preparedPaymentProof.endpointIdentifier,
                    paymentHash: lightningInvoice?.paymentHash.hex
                )
            }
            // The preparation above waits, and a link opened meanwhile would be paid in the request's place.
            try app.ensurePaysReviewed(of: generation)

            if let invoice = lightningInvoice {
                let amount = reviewedAmount ?? invoice.amountSatoshis
                // Set the amount for other screens
                wallet.sendAmountSats = amount

                // Create pre-activity metadata for tags and activity address
                let paymentHash = invoice.paymentHash.hex
                if let incomingPaymentRequest {
                    try await PaykitPaymentProofService.shared.associateLightningPayment(
                        incomingPaymentRequest,
                        paymentHash: paymentHash
                    )
                }
                if let manualAllowanceAttemptId {
                    do {
                        try await PaykitAllowanceExecutor.shared.manualLightningPaymentSent(
                            attemptId: manualAllowanceAttemptId, paymentHash: paymentHash
                        )
                    } catch {
                        // Nothing is sent, and a started proof would hide the request
                        await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: paymentHash)
                        throw error
                    }
                }
                createdMetadataPaymentId = paymentHash
                await createPreActivityMetadata(paymentId: paymentHash, paymentHash: paymentHash)

                // Perform the Lightning payment (10s timeout → navigate to pending for hold invoices)
                // For invoices with a built-in amount, pass sats: nil so LDK uses the invoice's
                // native millisatoshi precision instead of our truncated satoshi value.
                let paymentSats: UInt64? = invoice.amountSatoshis == 0 ? amount : nil
                try await Self.sendLightningPayment(
                    invoiceAmountSats: invoice.amountSatoshis,
                    reviewedAmountSats: amount,
                    request: incomingPaymentRequest,
                    authorize: { try await paykitPaymentRequestManager.ensurePaymentAllowed($0) },
                    onAuthorizationFailure: { _ in
                        // A refusal at the recheck before submission sent nothing, so it ends as a refusal up front does.
                        privatePaymentListOutcome = .definitePreBroadcastFailure
                        if let manualAllowanceAttemptId {
                            await PaykitAllowanceExecutor.shared.manualLightningPaymentRefused(attemptId: manualAllowanceAttemptId)
                        }
                        await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: paymentHash)
                    }
                ) { recheckBeforeSubmission in
                    do {
                        privatePaymentListOutcome = .uncertain
                        try await wallet.sendWithTimeout(
                            bolt11: invoice.bolt11,
                            sats: paymentSats,
                            paymentDeadline: incomingPaymentRequest?.submissionDeadline(quoteId: paymentTerms?.quoteId),
                            recheckBeforeSubmission: {
                                try await recheckBeforeSubmission()
                                // Kept before the payment goes out, so a send recorded after the app was killed still names its contact.
                                if let contactPublicKey {
                                    ActivityService.sentPaymentContacts.remember(contactPublicKey, forPaymentHash: paymentHash)
                                }
                                isHandedOver = true
                            },
                            afterListening: { _ in lightningPaymentSubmitted = true },
                            onTimeout: { timedOutHash in
                                app.addPendingPaymentHash(timedOutHash, contactPaymentContext: contactPaymentContext)
                                navigationPath.append(.pending(paymentHash: timedOutHash, retryRoute: .confirm, paymentRequest: invoice.bolt11))
                            }
                        )
                        shouldCancelPaymentProof = false
                        privatePaymentListOutcome = .succeeded
                        await contactPaymentContext?.resolvePrivatePaymentListConsumption(privatePaymentListOutcome)
                        await syncContactForActivity(paymentId: paymentHash, contactPaymentContext: contactPaymentContext)
                        Logger.info("Lightning payment successful: \(paymentHash)")
                        navigationPath.append(.success(paymentId: paymentHash))
                    } catch is PaymentTimeoutError {
                        // onTimeout callback already navigated to .pending; suppress throw
                        shouldCancelPaymentProof = false
                        await contactPaymentContext?.resolvePrivatePaymentListConsumption(.uncertain)
                        return
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if error is SubmissionRecheckRefusal {
                            throw error
                        }
                        if incomingPaymentRequest != nil, !lightningPaymentSubmitted {
                            let proofFailureWasDefinite = await PaykitPaymentProofService.shared.failLightningPayment(
                                paymentHash: paymentHash,
                                submissionError: error
                            )
                            privatePaymentListOutcome = Self.privatePaymentListOutcomeForLightningFailure(
                                paymentSubmitted: false,
                                proofFailureWasDefinite: proofFailureWasDefinite
                            )
                            if privatePaymentListOutcome == .uncertain {
                                shouldCancelPaymentProof = false
                                await contactPaymentContext?.resolvePrivatePaymentListConsumption(.uncertain)
                                app.addPendingPaymentHash(paymentHash, contactPaymentContext: contactPaymentContext)
                                navigationPath.append(.pending(paymentHash: paymentHash, retryRoute: .confirm, paymentRequest: invoice.bolt11))
                                return
                            }
                        } else {
                            await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: paymentHash)
                            privatePaymentListOutcome = Self.privatePaymentListOutcomeForLightningFailure(
                                paymentSubmitted: lightningPaymentSubmitted,
                                proofFailureWasDefinite: false
                            )
                        }
                        throw error
                    }
                }
            } else if let invoice = onchainInvoice {
                let amount = reviewedAmount ?? invoice.amountSatoshis
                wallet.sendAmountSats = amount
                let reapproval = feeReapproval.flatMap {
                    $0.covers(address: invoice.address, amountSats: amount, feeRate: wallet.selectedFeeRateSatsPerVByte, utxos: wallet.selectedUtxos)
                        ? $0 : nil
                }
                feeReapproval = nil
                let useMaxAmount = if let reapproval {
                    reapproval.isMaxAmount
                } else {
                    await shouldUseMaxOnchainSend(address: invoice.address, amountSats: amount)
                }
                let requestedSats = reapproval?.requestedSats ?? amount
                let payment = newOnchainPayment
                onchainSend = (invoice.address, requestedSats, useMaxAmount)
                let result = try await Self.sendOnchainPayment(
                    request: incomingPaymentRequest,
                    prepareBroadcast: {
                        try await PaykitPaymentProofService.shared.markOnchainPaymentStarted(
                            $0,
                            address: invoice.address, paymentIdentity: originalPaymentIdentity
                        )
                    },
                    authorize: { try await paykitPaymentRequestManager.ensurePaymentAllowed($0) },
                    onAuthorizationFailure: { _ in
                        guard let incomingPaymentRequest else { return }
                        // A refusal after the manual allowance is marked sending ends it as failed before the proof
                        // rolls back, so a kill in between can't leave it sending with nothing sent.
                        // A failed outcome that isn't recorded keeps the proof, so the allowance settles from it later.
                        if onchainPaymentStarted, let manualAllowanceAttemptId {
                            guard await PaykitAllowanceExecutor.shared.finishManualPayment(attemptId: manualAllowanceAttemptId, outcome: .failed)
                            else { throw OnchainSendAttemptError.preDispatchCleanupFailed }
                        }
                        guard await PaykitPaymentProofService.shared.failOnchainPayment(
                            incomingPaymentRequest, paymentIdentity: originalPaymentIdentity
                        ) else { throw OnchainSendAttemptError.preDispatchCleanupFailed }
                        // Rolled back, so the send ends as one that never started rather than as uncertain.
                        onchainPaymentStarted = false
                        privatePaymentListOutcome = .definitePreBroadcastFailure
                    },
                    onAuthorized: { _ in
                        onchainPaymentStarted = true
                        privatePaymentListOutcome = .uncertain
                        if let manualAllowanceAttemptId {
                            try await PaykitAllowanceExecutor.shared.manualOnchainPaymentSending(attemptId: manualAllowanceAttemptId)
                        }
                    },
                    send: { beforeBroadcastAttempt in
                        try await wallet.send(
                            address: invoice.address,
                            sats: requestedSats,
                            isMaxAmount: useMaxAmount,
                            requestId: incomingPaymentRequest?.id, paymentIdentity: originalPaymentIdentity,
                            followupContext: OnchainSendFollowupContext(
                                feeSats: UInt64(transactionFee), feeRate: wallet.selectedFeeRateSatsPerVByte ?? 1,
                                tags: tagManager.selectedTagsArray, contact: contactPublicKey,
                                createdAt: UInt64(Date().timeIntervalSince1970)
                            ),
                            reviewedMiningFeeSats: reviewedFeeSats,
                            reapprovedCandidateTxid: reapproval?.candidateTxid,
                            paymentDeadline: incomingPaymentRequest?.submissionDeadline(quoteId: paymentTerms?.quoteId),
                            beforeBroadcastAttempt: beforeBroadcastAttempt,
                            onPreDispatchFailure: { _ in
                                guard let incomingPaymentRequest else { return }
                                guard await PaykitPaymentProofService.shared.failOnchainPayment(
                                    incomingPaymentRequest, paymentIdentity: originalPaymentIdentity
                                ) else { throw OnchainSendAttemptError.preDispatchCleanupFailed }
                            },
                            approvePrepared: { try await earlierPayments.onPrepared($0, for: payment) }
                        )
                    }
                )
                isHandedOver = true
                shouldCancelPaymentProof = false
                let txid: String
                switch result {
                case let .accepted(acceptedTxid):
                    txid = acceptedTxid
                case let .rejected(rejectedTxid, reason):
                    await contactPaymentContext?.resolvePrivatePaymentListConsumption(.uncertain)
                    Logger.warn("On-chain broadcast rejected: \(reason)", context: "SendConfirmation")
                    app.toast(
                        type: .warning,
                        title: t("wallet__onchain_broadcast_rejected"),
                        description: t("wallet__onchain_broadcast_rejected_note", variables: ["reason": reason])
                    )
                    if let manualAllowanceAttemptId {
                        await PaykitAllowanceExecutor.shared.finishManualPayment(attemptId: manualAllowanceAttemptId, outcome: .unknown)
                    }
                    await navigationPath.append(Self.onchainPendingRoute(txid: rejectedTxid, requestId: incomingPaymentRequest?.id))
                    return
                case let .unknown(unknownTxid):
                    await contactPaymentContext?.resolvePrivatePaymentListConsumption(.uncertain)
                    Logger.warn("On-chain broadcast outcome unknown", context: "SendConfirmation")
                    app.toast(
                        type: .warning,
                        title: t("wallet__onchain_broadcast_unconfirmed"),
                        description: t("wallet__onchain_broadcast_unconfirmed_note")
                    )
                    if let manualAllowanceAttemptId {
                        await PaykitAllowanceExecutor.shared.finishManualPayment(attemptId: manualAllowanceAttemptId, outcome: .unknown)
                    }
                    await navigationPath.append(Self.onchainPendingRoute(txid: unknownTxid, requestId: incomingPaymentRequest?.id))
                    return
                }
                privatePaymentListOutcome = .succeeded
                await contactPaymentContext?.resolvePrivatePaymentListConsumption(privatePaymentListOutcome)
                if let manualAllowanceAttemptId {
                    await PaykitAllowanceExecutor.shared.finishManualPayment(
                        attemptId: manualAllowanceAttemptId,
                        outcome: .succeeded,
                        transactionId: txid
                    )
                }
                var proofSaved = true
                if let incomingPaymentRequest, let preparedPaymentProof {
                    proofSaved = await PaykitPaymentProofService.shared.completeOnchainPayment(
                        incomingPaymentRequest,
                        txid: txid,
                        paymentAppId: preparedPaymentProof.appId,
                        paymentEndpointIdentifier: preparedPaymentProof.endpointIdentifier
                    )
                }

                var savedActivity: OnchainActivity?
                if proofSaved {
                    do {
                        if let incomingPaymentRequest {
                            if try await OnchainSendAttemptService.shared
                                .resumeAcceptedRequestSend(requestId: incomingPaymentRequest.id, txid: txid)
                            {
                                savedActivity = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid)
                            }
                        } else {
                            savedActivity = try await OnchainSendAttemptService.shared.resumeAcceptedOrdinarySend(
                                walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex)
                            )?.activity
                        }
                    } catch {
                        Logger.warn("Accepted payment local follow-up remains guarded: \(error)", context: "SendConfirmation")
                    }
                }

                // The accepted attempt owns the original amount and metadata during local resume.
                Self.showSentAmount(savedActivity?.value ?? amount, of: generation, app: app, wallet: wallet)

                Logger.info("On-chain send accepted")

                await navigationPath.append(Self.acceptedOnchainRoute(
                    txid: txid, requestId: incomingPaymentRequest?.id,
                    localFollowupComplete: proofSaved && savedActivity != nil
                ))
            } else {
                throw NSError(
                    domain: "Payment", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid payment method or missing invoice data"]
                )
            }
        } catch is CancellationError {
            if !isHandedOver {
                earlierPayments.takeBackNote()
            }
            if let manualAllowanceAttemptId, !lightningPaymentSubmitted, !onchainPaymentStarted {
                await PaykitAllowanceExecutor.shared.finishManualPayment(attemptId: manualAllowanceAttemptId, outcome: .failed)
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
            if let incomingPaymentRequest {
                privatePaymentListOutcome = Self.privatePaymentListOutcomeAfterFailure(
                    currentOutcome: privatePaymentListOutcome, walletType: walletType,
                    onchainPaymentStarted: onchainPaymentStarted, error: error
                )
                if onchainPaymentStarted, privatePaymentListOutcome == .definitePreBroadcastFailure {
                    let rolledBack = await PaykitPaymentProofService.shared.failOnchainPayment(
                        incomingPaymentRequest, paymentIdentity: originalPaymentIdentity
                    )
                    onchainPaymentStarted = !rolledBack
                    if !rolledBack {
                        privatePaymentListOutcome = .uncertain
                    }
                } else if onchainPaymentStarted {
                    shouldCancelPaymentProof = false
                    await contactPaymentContext?.resolvePrivatePaymentListConsumption(.uncertain)
                    Logger.warn("On-chain payment outcome is uncertain after broadcast started: \(error)", context: "SendConfirmation")
                    navigationPath.append(.pending(
                        paymentHash: nil,
                        retryRoute: .confirm,
                        paymentRequest: nil,
                        paykitPaymentRequestId: incomingPaymentRequest.id
                    ))
                    return
                }
            }
            if let attemptError = error as? OnchainSendAttemptError {
                switch attemptError {
                case .unresolved, .blocked, .duplicate, .outcomeNotSaved, .localFollowupNotSaved, .retryConstruction, .retryUnavailable,
                     .retryFeeTooLow, .retryNotBuilt, .retryRefused, .retryAmountFixed, .retryStillChecking, .preDispatchCleanupFailed:
                    let unsentRequest = Self.isUnsentBlockedRequest(
                        incomingPaymentRequest?.id, onchainPaymentStarted: onchainPaymentStarted, error: attemptError
                    )
                    await contactPaymentContext?.resolvePrivatePaymentListConsumption(unsentRequest ? .definitePreBroadcastFailure : .uncertain)
                    if let manualAllowanceAttemptId {
                        await PaykitAllowanceExecutor.shared.finishManualPayment(
                            attemptId: manualAllowanceAttemptId, outcome: unsentRequest ? .failed : .unknown
                        )
                    }
                    if unsentRequest, let incomingPaymentRequest {
                        await PaykitPaymentProofService.shared.cancelPreparation(incomingPaymentRequest)
                    }
                    shouldCancelPaymentProof = false
                    app.toast(attemptError)
                    await navigationPath.append(Self.onchainPendingRoute(requestId: incomingPaymentRequest?.id))
                    return
                case .preDispatch:
                    break
                }
            }
            await contactPaymentContext?.resolvePrivatePaymentListConsumption(privatePaymentListOutcome)
            if let manualAllowanceAttemptId {
                await PaykitAllowanceExecutor.shared.finishManualPayment(
                    attemptId: manualAllowanceAttemptId,
                    outcome: lightningPaymentSubmitted || onchainPaymentStarted ? .unknown : .failed
                )
            }
            if shouldCancelPaymentProof, let incomingPaymentRequest {
                await PaykitPaymentProofService.shared.cancelPreparation(incomingPaymentRequest)
            }
            if let paymentId = createdMetadataPaymentId {
                try? await CoreService.shared.activity.deletePreActivityMetadata(paymentId: paymentId)
            }
            Logger.error("Payment failed: \(OnchainWalletService.redacted(error))")
            Logger.debug("Payment failed: \(error)")
            if onchainSend != nil {
                // A payment that was to replace an earlier one is noted there before it is handed over
                await OnchainOpenPayments.shared.refresh()
            }

            if case let OnchainSendAttemptError.preDispatch(refused) = error, let increased = refused as? OnchainSendFeeIncreased,
               let onchainSend, let feeRate = wallet.selectedFeeRateSatsPerVByte
            {
                guard await Self.restoreRequestForAnotherSwipe(
                    contactPaymentContext, app: app, manager: paykitPaymentRequestManager,
                    isCurrentSend: { isCurrentRefusedSend(address: onchainSend.address) }
                ) else {
                    await OnchainSendAttemptService.shared.discardHeldCandidate(txid: increased.candidateTxid)
                    return
                }
                reviewIncreasedFee(FeeReapproval(
                    increased, address: onchainSend.address, requestedSats: onchainSend.requestedSats,
                    isMaxAmount: onchainSend.isMaxAmount, feeRate: feeRate, utxos: wallet.selectedUtxos
                ))
                if isAutomatic {
                    showManualConfirmation(reason: "mining fee increased")
                    return
                }
                // Resets the swipe, so the actual fee gets its own swipe, warnings and authentication.
                throw CancellationError()
            }

            if case let OnchainSendAttemptError.preDispatch(refused) = error, let unavailable = refused as? OnchainSendCandidateUnavailable {
                // The kept transaction is gone, so the review goes back to an estimate.
                guard await Self.restoreRequestForAnotherSwipe(
                    contactPaymentContext, app: app, manager: paykitPaymentRequestManager,
                    isCurrentSend: { isCurrentRefusedSend(address: onchainSend?.address) }
                ) else { return }
                app.toast(type: .error, title: t("common__error"), description: onchain.current.refusal(unavailable.localizedDescription))
                Task { await calculateTransactionFee() }
                if isAutomatic {
                    showManualConfirmation(reason: "reviewed transaction unavailable")
                    return
                }
                throw CancellationError()
            }

            if case let OnchainSendAttemptError.preDispatch(refused) = error, let notReplaced = refused as? EarlierPaymentNotReplaced {
                guard await Self.restoreRequestForAnotherSwipe(
                    contactPaymentContext, app: app, manager: paykitPaymentRequestManager,
                    isCurrentSend: { isCurrentRefusedSend(address: onchainSend?.address) }
                ) else { return }
                throw notReplaced
            }

            if let onchainSend, newOnchainPayment.isFromSavings, Self.mayLackACoin(error), await wallet.hasLostCoin() {
                guard await Self.restoreRequestForAnotherSwipe(
                    contactPaymentContext, app: app, manager: paykitPaymentRequestManager,
                    isCurrentSend: { isCurrentRefusedSend(address: onchainSend.address) }
                ) else { return }
                throw CoinGoneOnReview()
            }

            if let onchainSend, let refusal = await earlierPayments.refusal(
                of: error, for: newOnchainPayment, contactName: { contactsManager.name(ofAny: $0) }
            ) {
                guard await Self.restoreRequestForAnotherSwipe(
                    contactPaymentContext, app: app, manager: paykitPaymentRequestManager,
                    isCurrentSend: { isCurrentRefusedSend(address: onchainSend.address) }
                ) else { return }
                throw RefusedOnReview(refusal: refusal)
            }

            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .confirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: lightningInvoice?.bolt11,
                contactPaymentContext: contactPaymentContext,
                note: onchainInvoice != nil && !hwSend.isActive && onchain.current.scanRunning ? t("wallet__onchain_keep_open") : nil
            )))
        }
    }

    /// A refusal that stays on Confirm has released the request's private payment list. The request loses its approval
    /// here, so the next swipe prepares it again and consumes that list before anything is sent.
    /// Returns whether the refused send still owns the flow once that is done: the sheet can close or start another
    /// payment while the request is restored, and a refusal must write nothing into that payment.
    @MainActor
    static func restoreRequestForAnotherSwipe(
        _ context: ContactPaymentContext?, app: AppViewModel, manager: PaykitPaymentRequestManager, isCurrentSend: () -> Bool
    ) async -> Bool {
        if let context {
            await SendSheet.restoreHardwareContactPaymentForRetry(context, app: app, manager: manager)
        }
        return isCurrentSend()
    }

    private func isCurrentRefusedSend(address: String?) -> Bool {
        guard let address else { return false }
        return Self.isFeeRefusalCurrent(
            presentationID: presentationID, activePresentationID: sheets.activeSheetConfiguration?.presentationID,
            address: address, currentAddress: app.scannedOnchainInvoice?.address
        )
    }

    /// A refusal that returns after its send was closed or replaced has no review to go back to.
    static func isFeeRefusalCurrent(presentationID: UUID?, activePresentationID: UUID?, address: String, currentAddress: String?) -> Bool {
        presentationID != nil && presentationID == activePresentationID && address == currentAddress
    }

    /// Shows the fee and amount of the prepared transaction in place of the estimate the refused swipe approved.
    private func reviewIncreasedFee(_ reapproval: FeeReapproval) {
        Logger.warn(
            "Prepared on-chain send pays a \(reapproval.miningFeeSats) sats fee for the reviewed \(transactionFee) sats, "
                + "another amount: \(reapproval.hasOtherAmount); asking again",
            context: "SendConfirmation"
        )
        // A fee estimate still running must not replace the actual fee.
        feeCalculationId += 1
        feeReapproval = reapproval
        transactionFee = Int(clamping: reapproval.miningFeeSats)
        if wallet.sendAmountSats != reapproval.recipientAmountSats {
            wallet.sendAmountSats = reapproval.recipientAmountSats
        }
        showDetails = true
        // The fee can be the one shown, or lower: what changed is then what arrives
        let changedSats = reapproval.hasOtherAmount ? reapproval.recipientAmountSats : reapproval.miningFeeSats
        app.toast(
            type: .info,
            title: t(reapproval.hasOtherAmount ? "wallet__send_amount_changed_title" : "wallet__send_fee_increased_title"),
            description: t(
                reapproval.hasOtherAmount ? "wallet__send_amount_changed" : "wallet__send_fee_increased",
                variables: ["amount": currency.primaryAmountText(sats: changedSats)]
            ),
            accessibilityIdentifier: "SendFeeIncreasedToast"
        )
    }

    private func paymentProofPreparation() throws -> (endpointIdentifier: String, kind: PaykitPaymentProofKind) {
        switch app.selectedWalletToPayFrom {
        case .lightning:
            let endpointIdentifier = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
            return (endpointIdentifier, .lightning)
        case .onchain:
            guard let address = app.scannedOnchainInvoice?.address else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            let endpointIdentifier = PublicPaykitService.onchainMethodId(for: address).rawValue
            return (endpointIdentifier, .onchain)
        }
    }

    private func validateIncomingPaymentRequestContext(_ context: ContactPaymentContext?) throws {
        guard let context, let request = context.incomingPaymentRequest else { return }
        guard !request.isExpired(at: Date()) || paykitPaymentRequestManager.isApprovedForPayment(request) else {
            throw PaykitPaymentRequestError.requestExpired
        }
        guard app.ownsContactPaymentContext(context) else { throw PaykitPaymentRequestError.requestUnavailable }
    }

    private func validateIncomingPaymentRequestAmounts(_ context: ContactPaymentContext?) throws {
        guard let request = context?.incomingPaymentRequest else { return }

        let paymentAmount = switch app.selectedWalletToPayFrom {
        case .lightning:
            wallet.sendAmountSats ?? app.scannedLightningInvoice?.amountSatoshis
        case .onchain:
            wallet.sendAmountSats ?? app.scannedOnchainInvoice?.amountSatoshis
        }

        guard let paymentAmount,
              request.acceptsPaymentAmount(paymentAmount, method: app.paykitPaymentMethod, paymentTerms: app.paykitPaymentTerms)
        else {
            throw PaykitPaymentRequestError.amountMismatch
        }
        guard app.selectedWalletToPayFrom == .lightning else { return }
        guard let invoice = app.scannedLightningInvoice else {
            throw PaykitPaymentRequestError.amountMismatch
        }
        let parsedInvoice = try Bolt11.parse(invoice.bolt11)
        guard request.acceptsLightningInvoiceAmount(milliSatoshis: parsedInvoice.amountMsat, paymentTerms: app.paykitPaymentTerms)
        else {
            throw PaykitPaymentRequestError.amountMismatch
        }
    }

    private func syncContactForActivity(paymentId: String, contactPaymentContext: ContactPaymentContext?) async {
        guard let contactPaymentContext else {
            return
        }

        do {
            app.addPendingContactPaymentContext(paymentId, context: contactPaymentContext)
            try await activityList.setContact(contactPaymentContext.publicKey, forPaymentId: paymentId)
            app.consumeContactPaymentContext(forPendingPaymentHash: paymentId)
        } catch {
            Logger.warn("Failed to set contact for activity \(paymentId): \(error)", context: "SendConfirmationView")
        }
    }

    private func validatePayment() async -> [WarningType] {
        var warnings: [WarningType] = []

        // A Spark leg delivers its amount on-chain from Spending, so its amount and fee get the on-chain checks.
        let leg = app.paykitRoute?.serviceLeg
        let amount: UInt64 = if let route = app.paykitSwapRoute {
            Self.swapRouteWarningAmountSats(route, sendAmountSats: wallet.sendAmountSats)
        } else if let leg {
            leg.deliveredSat
        } else if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
            wallet.sendAmountSats ?? invoice.amountSatoshis
        } else if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
            wallet.sendAmountSats ?? invoice.amountSatoshis
        } else {
            0
        }

        if let address = app.scannedOnchainInvoice?.address {
            let status = await hwSend.retainedSendStatus(
                address: address, sats: amount, hasIncomingRequest: app.contactPaymentContext?.incomingPaymentRequest != nil
            )
            if status == .blocking {
                warnings.append(.retainedHardwarePayment)
            }
        }

        // Check if amount > 50% of balance
        if app.selectedWalletToPayFrom == .lightning {
            let lightningBalance = wallet.totalLightningSats
            if amount > lightningBalance / 2 {
                warnings.append(.balance)
            }
        } else {
            // Savings can show a landed sweep as in transfer; warn against what the wallet holds.
            let onchainBalance = hwSend.isActive
                ? hwSend.availableSats
                : max(UInt64(clamping: wallet.totalOnchainSats), UInt64(clamping: wallet.spendableOnchainBalanceSats))
            if amount > onchainBalance / 2 {
                warnings.append(.balance)
            }
        }

        // Check if amount > $100 and warning is enabled
        if settings.warnWhenSendingOver100, let usdAmount = currency.convert(sats: amount, to: "USD"), usdAmount.value > 100.0 {
            warnings.append(.amount)
        }

        // Check if fee > $10 (only for onchain)
        if leg != nil || app.selectedWalletToPayFrom == .onchain {
            let fee = leg.map { $0.debitSat.saturatingSub($0.deliveredSat) } ?? UInt64(max(0, transactionFee))
            let feeUsd = currency.convert(sats: fee, to: "USD")
            warnings += Self.feeWarnings(feeSats: fee, amountSats: amount, isOverUsdLimit: feeUsd.map { $0.value > 10.0 } == true)

            // TODO: add minimum fee warning
            // Check minimum fee warning
            // if let feeRate = wallet.selectedFeeRateSatsPerVByte,
            //    let minimumFee = wallet.minimumFeeRateSatsPerVByte,
            //    feeRate <= minimumFee {
            //     warnings.append(.minimumFee)
            // }
        }

        return warnings
    }

    /// The warnings for a fee over $10 or over half of the amount sent.
    static func feeWarnings(feeSats: UInt64, amountSats: UInt64, isOverUsdLimit: Bool) -> [WarningType] {
        var warnings: [WarningType] = []
        if isOverUsdLimit {
            warnings.append(.fee)
        }
        if feeSats > 0, feeSats > amountSats / 2 {
            warnings.append(.feePercentage)
        }
        return warnings
    }

    private func showWarnings(_ warnings: [WarningType]) async throws -> Bool {
        pendingWarnings = warnings

        while !pendingWarnings.isEmpty {
            let warning = pendingWarnings.removeFirst()

            let shouldProceed = try await withCheckedThrowingContinuation { continuation in
                warningContinuation = continuation
                currentWarning = warning
            }

            if !shouldProceed {
                return false
            }
        }

        return true
    }

    private func shouldUseMaxOnchainSend(
        address: String,
        amountSats: UInt64,
        feeRate: UInt32? = nil,
        isCurrentSend: () -> Bool = { true }
    ) async -> Bool {
        guard wallet.isMaxAmountSend, let rate = feeRate ?? wallet.selectedFeeRateSatsPerVByte else { return false }

        do {
            let currentMaxSendable = try await wallet.calculateMaxSendableAmount(
                address: address, satsPerVByte: rate, coins: wallet.coinsForSendingAll, isCurrentSend: isCurrentSend
            )
            let matchesCurrentMax = amountSats == currentMaxSendable

            if !matchesCurrentMax {
                Logger.warn(
                    "Ignoring stale max on-chain send flag: amount=\(amountSats), currentMaxSendable=\(currentMaxSendable)",
                    context: "SendConfirmationView"
                )
            }

            return matchesCurrentMax
        } catch is CancellationError {
            return false
        } catch {
            Logger.error("Failed to verify max on-chain send amount: \(error)", context: "SendConfirmationView")
            return false
        }
    }

    @discardableResult
    private func createPreActivityMetadata(
        paymentId: String,
        paymentHash: String? = nil,
        address: String? = nil,
        txId: String? = nil,
        feeRate: UInt32? = nil
    ) async -> Bool {
        let currentTime = UInt64(Date().timeIntervalSince1970)
        let preActivityMetadata = BitkitCore.PreActivityMetadata(
            walletId: WalletScope.default,
            paymentId: paymentId,
            tags: tagManager.selectedTagsArray,
            paymentHash: paymentHash,
            txId: txId,
            address: address,
            isReceive: false,
            feeRate: feeRate.map { UInt64($0) } ?? 0,
            isTransfer: false,
            channelId: nil,
            createdAt: currentTime
        )
        do {
            try await CoreService.shared.activity.addPreActivityMetadata(preActivityMetadata)
            return true
        } catch {
            Logger.warn("Payment metadata could not be saved", context: "SendConfirmation")
            return false
        }
    }

    private func navigateToManual(with value: String) {
        guard !value.isEmpty else { return }
        app.manualEntryInput = value
        app.validateManualEntryInput(
            value,
            savingsBalanceSats: wallet.spendableOnchainBalanceSats,
            spendingBalanceSats: wallet.maxSendLightningSats,
            scope: hwSend.isActive ? .onchainPayments : .unrestricted
        )

        if let manualIndex = navigationPath.firstIndex(of: .manual) {
            navigationPath = Array(navigationPath.prefix(manualIndex + 1))
        } else {
            navigationPath = [.manual]
        }
    }

    private func returnToAmountReviewIfNeeded(rebindMethod: Bool = false) -> Bool {
        guard let request = app.contactPaymentContext?.incomingPaymentRequest else { return false }
        if requiresAmountReview, !amountIsRoot, navigationPath.isEmpty, let presentationID {
            sheets.hideSheetIfActive(presentationID: presentationID, reason: "Back from the request amount review")
            return true
        }
        guard request.pricing.conversion != nil else { return false }
        let terms = try? request.payment(using: app.paykitPaymentMethod, quoteId: app.paykitPaymentTerms?.quoteId)
        let paysLightning = app.selectedWalletToPayFrom == .lightning && app.paykitRoute?.serviceLeg == nil
        let minimumAmount = paysLightning ? (app.lnurlPayData?.minSendableSat ?? 1) : UInt64(Env.dustLimit)
        let meetsMinimum = terms.map { $0.amount.atomic >= minimumAmount } == true
        if rebindMethod, !app.paykitUsesUsdt, !isSubmittingPayment,
           let previous = app.paykitPaymentTerms, previous.amount.asset == .btc, app.paykitReviewedAmount == previous.amount,
           let terms, terms.amount.asset == .btc, terms.isValid(at: Date()), meetsMinimum
        {
            app.paykitPaymentTerms = terms
            app.paykitReviewedAmount = terms.amount
            wallet.sendAmountSats = terms.amount.atomic
        }
        guard let terms, terms == app.paykitPaymentTerms, terms.isValid(at: Date()), meetsMinimum else {
            returnToAmountReview()
            return true
        }
        return false
    }

    private func returnToAmountReview() {
        hasShownAmountReview = true
        isAmountReviewRequired = true
        app.paykitPaymentTerms = nil
        app.paykitReviewedAmount = nil
        navigationPath = amountIsRoot ? [] : [.amount]
    }

    private func navigateToAmount() {
        guard canEditAmount else { return }
        showAmount()
    }

    /// After a failure, an editable amount goes back to Amount; a fixed one leaves Confirm, as Amount cannot change it.
    private func leaveAfterPreparationFailure() {
        if canEditAmount {
            showAmount()
        } else if let confirmIndex = navigationPath.lastIndex(of: .confirm) {
            navigationPath = Array(navigationPath.prefix(confirmIndex))
        } else if let presentationID {
            sheets.hideSheetIfActive(presentationID: presentationID, reason: "Fixed-amount payment could not be prepared")
        }
    }

    private func showAmount() {
        if amountIsRoot {
            navigationPath = []
        } else if let amountIndex = navigationPath.lastIndex(of: .amount) {
            navigationPath = Array(navigationPath.prefix(amountIndex + 1))
        } else {
            if let confirmIndex = navigationPath.lastIndex(of: .confirm) {
                navigationPath = Array(navigationPath.prefix(confirmIndex))
            }
            navigationPath.append(.amount)
        }
    }

    private func prepareRequestCoinsIfNeeded() -> Bool {
        guard app.contactPaymentContext?.incomingPaymentRequest != nil,
              app.selectedWalletToPayFrom == .onchain, !hwSend.isActive,
              wallet.selectedFeeRateSatsPerVByte != nil, wallet.selectedUtxos == nil || reselectsStoredCoins,
              let context = confirmationContext,
              settings.coinSelectionMethod != .manual || manualCoinsRequestedContext != context
        else { return false }
        walletSwitchContext = context
        return true
    }

    /// SwiftUI can deliver the same switch twice when the confirmation reappears, so a live run for the context is kept.
    @MainActor
    private func startWalletSwitch(context: ConfirmationContext?) {
        if let run = walletSwitchRun, run.context == context, !run.task.isCancelled {
            return
        }
        walletSwitchRun?.task.cancel()
        walletSwitchRun = nil
        guard let context else { return }
        let runID = UUID()
        let task = Task { @MainActor in
            defer {
                if walletSwitchRun?.id == runID {
                    walletSwitchRun = nil
                }
            }
            guard !Task.isCancelled, walletSwitchContext == context, confirmationContext == context else { return }
            if context.walletType == .lightning {
                await calculateTransactionFee()
                guard !Task.isCancelled, confirmationContext == context else { return }
                await calculateRoutingFee()
            } else {
                await onSwitchToOnchainWallet(context: context)
            }
            if !Task.isCancelled, walletSwitchContext == context {
                walletSwitchContext = nil
            }
        }
        walletSwitchRun = WalletSwitchRun(id: runID, context: context, task: task)
    }

    @MainActor
    private func onSwitchToOnchainWallet(context: ConfirmationContext) async {
        func isCurrentSend() -> Bool {
            !Task.isCancelled && confirmationContext == context
        }
        guard isCurrentSend(), context.walletType == .onchain, context.address != nil, context.hardwareWalletID == nil else { return }

        func returnToFundingSelection() {
            if app.contactPaymentContext?.incomingPaymentRequest == nil || app.scannedLightningInvoice != nil {
                app.selectedWalletToPayFrom = .lightning
            } else {
                returnToAmountReview()
            }
        }

        if wallet.selectedSpeed == .instant {
            wallet.selectedSpeed = settings.defaultTransactionSpeed
        }

        if wallet.selectedFeeRateSatsPerVByte == nil {
            do {
                try await wallet.setFeeRate(speed: settings.defaultTransactionSpeed, isCurrentSend: isCurrentSend)
            } catch {
                guard isCurrentSend(), !(error is CancellationError) else { return }
                Logger.error("Failed to set fee rate when switching to on-chain: \(error)")
                returnToFundingSelection()
                app.toast(type: .error, title: t("other__try_again"))
                return
            }
        }
        guard isCurrentSend() else { return }

        if settings.coinSelectionMethod == .manual {
            if wallet.selectedUtxos == nil || wallet.selectedUtxos?.isEmpty == true {
                do {
                    try await wallet.loadAvailableUtxos(isCurrentSend: isCurrentSend)
                    guard isCurrentSend() else { return }
                    manualCoinsRequestedContext = context
                    navigationPath.append(.utxoSelection)
                } catch {
                    guard isCurrentSend(), !(error is CancellationError) else { return }
                    Logger.error("Failed to load UTXOs when switching to on-chain: \(error)")
                    returnToFundingSelection()
                    showManualCoinSelectionError()
                }
                return
            }
        } else {
            do {
                try await wallet.setUtxoSelection(
                    coinSelectionAlgorythm: settings.coinSelectionAlgorithm, payment: app.newOnchainPayment, isCurrentSend: isCurrentSend
                )
            } catch {
                guard isCurrentSend(), !(error is CancellationError) else { return }
                Logger.error("Failed to set UTXO selection when switching to on-chain: \(error)")
                returnToFundingSelection()
                app.toast(
                    type: .error,
                    title: t("other__try_again"),
                    description: error.localizedDescription
                )
                return
            }
        }

        guard isCurrentSend() else { return }
        await calculateTransactionFee()
    }

    /// A BIP21 request with an amount opens here without Amount, which normally runs automatic coin selection.
    /// Manual selection is left to the swipe, which opens UTXO selection when no coins are chosen.
    /// The swipe stays disabled until the coins are chosen; the fee calculation that follows keeps it disabled.
    /// Recalculates the fee once the wallet's coins are known and once this run's sync lands, picking coins chosen from
    /// stored coins again. A swiped send keeps the fee it was approved with, since the service syncs before it sends, and
    /// so does a fee the service asked to approve again. Coins still from stored coins are picked again when Confirm shows
    /// again, or when a swipe ends without paying.
    @MainActor
    private func refreshAfterSavingsSync() {
        guard preparingRequest == nil, feeReapproval == nil,
              !Self.isSendApproved(isSwipeRunning: swipeLock.isRunning, route: navigationPath.last),
              !prepareRequestCoinsIfNeeded()
        else { return }
        Task {
            await selectCoinsForDirectOnchainSendIfNeeded()
            await calculateTransactionFee()
        }
    }

    private func selectCoinsForDirectOnchainSendIfNeeded() async {
        guard preparingRequest == nil, walletSwitchContext == nil, walletSwitchRun == nil,
              app.contactPaymentContext == nil, app.scannedLightningInvoice == nil,
              app.selectedWalletToPayFrom == .onchain, !hwSend.isActive,
              settings.coinSelectionMethod == .autopilot, wallet.selectedUtxos == nil || reselectsStoredCoins,
              wallet.selectedFeeRateSatsPerVByte != nil,
              // The review is refreshed once savings can send
              onchain.current.sendRefusal == nil,
              let context = confirmationContext
        else { return }

        // A sync that ends while a selection waits for it starts another one, which then answers for both
        directSelectionId += 1
        let selectionId = directSelectionId

        func isCurrentSend() -> Bool {
            !Task.isCancelled && directSelectionId == selectionId && confirmationContext == context
        }

        isPreparingDirectOnchainSend = true
        defer {
            if directSelectionId == selectionId {
                isPreparingDirectOnchainSend = false
            }
        }
        do {
            // Stored coins can miss a deposit until this run's sync
            try await wallet.retryingAfterSavingsSync {
                try await wallet.setUtxoSelection(
                    coinSelectionAlgorythm: settings.coinSelectionAlgorithm, payment: app.newOnchainPayment, isCurrentSend: isCurrentSend
                )
            }
        } catch {
            guard isCurrentSend(), !(error is CancellationError) else { return }
            Logger.error("Failed to select UTXOs for on-chain request: \(error)", context: "SendConfirmationView")
            // Savings cannot pay the fixed amount, but a hardware wallet can, so Confirm switches to it instead of leaving.
            if let amount = wallet.sendAmountSats,
               let walletId = Self.hardwareWalletCovering(
                   amount: amount,
                   savingsBalanceSats: UInt64(max(wallet.spendableOnchainBalanceSats, 0)),
                   balances: hwWalletManager.wallets.map { ($0.walletId, hwWalletManager.fundingBalance(walletId: $0.walletId)) }
               )
            {
                selectFundingSource(.hardware(walletId: walletId))
                savingsFallbackWalletId = walletId
                return
            }
            app.toast(type: .error, title: t("other__try_again"), description: error.localizedDescription)
            leaveAfterPreparationFailure()
        }
    }

    /// Recalculates until the newest calculation is the one that finished, so a concurrent one cannot leave the fee unset.
    @MainActor
    private func settleTransactionFee() async {
        for _ in 0 ..< 3 {
            let startedFrom = feeCalculationId
            await calculateTransactionFee()
            if feeCalculationId == startedFrom + 1 {
                return
            }
        }
    }

    @MainActor
    private func calculateTransactionFee(afterFundingSwitch: Bool = false) async {
        guard !Task.isCancelled, let context = confirmationContext else { return }
        feeCalculationId += 1
        let requestId = feeCalculationId

        func isCurrentSend() -> Bool {
            !Task.isCancelled && feeCalculationId == requestId && confirmationContext == context
        }

        func apply(_ fee: UInt64) {
            guard isCurrentSend() else { return }
            feeRefusal = nil
            transactionFee = Int(fee)
        }

        guard app.selectedWalletToPayFrom == .onchain else {
            apply(0)
            return
        }

        guard let address = app.scannedOnchainInvoice?.address,
              let amountSats = wallet.sendAmountSats
        else {
            if hwSend.isActive {
                await hwSend.refreshAvailable(
                    manager: hwWalletManager,
                    destinationAddress: "",
                    satsPerVByte: nil
                )
            }
            return
        }

        // A retained send needs no current fee rate, so it must stay reachable while rates cannot load.
        if let walletId = hwSend.walletId {
            let status = await hwSend.retainedSendStatus(
                address: address, sats: amountSats, hasIncomingRequest: app.contactPaymentContext?.incomingPaymentRequest != nil
            )
            guard isCurrentSend() else { return }
            retainedOrdinarySignedTx = status.retrySignedTx
            if let retainedOrdinarySignedTx {
                hwSend.seedAvailable(
                    walletId: walletId,
                    availableSats: hwWalletManager.fundingBalance(walletId: walletId),
                    retainedFeeSats: retainedOrdinarySignedTx.miningFeeSats
                )
                apply(retainedOrdinarySignedTx.miningFeeSats)
                return
            }
        }

        guard let feeRate = confirmationFeeRate else {
            if hwSend.isActive {
                await hwSend.refreshAvailable(
                    manager: hwWalletManager,
                    destinationAddress: address,
                    satsPerVByte: nil
                )
            }
            return
        }

        do {
            if hwSend.isActive {
                if transactionFee == 0, hwSend.previewFeeSats > 0 {
                    apply(hwSend.previewFeeSats)
                }
                if let request = app.contactPaymentContext?.incomingPaymentRequest,
                   let proof = try await PaykitPaymentProofService.shared.retainedHardwarePaymentForRetry(request: request),
                   let receipt = proof.retainedHardwareRetry
                {
                    guard proof.onchainWalletId == hwSend.walletId, proof.onchainAddress == address,
                          proof.onchainAmountSats == amountSats
                    else { throw PaykitPaymentRequestError.requestUnavailable }
                    hwSend.seedAvailable(
                        walletId: proof.onchainWalletId ?? "",
                        availableSats: hwWalletManager.fundingBalance(walletId: proof.onchainWalletId ?? ""),
                        retainedFeeSats: receipt.signedTx.miningFeeSats
                    )
                    apply(receipt.signedTx.miningFeeSats)
                    return
                }
                guard let fee = try await hwSend.preparePreview(
                    manager: hwWalletManager,
                    address: address,
                    sats: amountSats,
                    satsPerVByte: UInt64(feeRate),
                    hasIncomingRequest: app.contactPaymentContext?.incomingPaymentRequest != nil
                ) else { return }
                apply(fee)
                savingsFallbackWalletId = nil
                return
            }

            if let feeReapproval, feeReapproval.covers(address: address, amountSats: amountSats, feeRate: feeRate, utxos: wallet.selectedUtxos) {
                apply(feeReapproval.miningFeeSats)
                return
            }

            // A swipe before the fee is known would skip the fee warnings and record a zero fee.
            onchainFeeCalculationId = requestId
            defer {
                if onchainFeeCalculationId == requestId {
                    onchainFeeCalculationId = nil
                }
            }
            // Coins that are not known yet have no fee. The review is refreshed once savings can send.
            if spendsSavings, onchain.current.sendRefusal != nil {
                _ = await wallet.savings(atLeast: .max)
                guard isCurrentSend() else { return }
                guard onchain.current.sendRefusal == nil else {
                    transactionFee = 0
                    Logger.info("No fee yet: savings cannot send", context: "SendConfirmationView")
                    return
                }
            }
            if !Self.isSendApproved(isSwipeRunning: swipeLock.isRunning, route: navigationPath.last) {
                try await wallet.pickAutomaticCoinsForNewRate(
                    algorithm: settings.coinSelectionAlgorithm, payment: app.newOnchainPayment, isCurrentSend: isCurrentSend
                )
            }
            let useMaxAmount = await shouldUseMaxOnchainSend(
                address: address, amountSats: amountSats, feeRate: feeRate, isCurrentSend: isCurrentSend
            )
            guard isCurrentSend() else { return }
            if useMaxAmount {
                let maximum = try await wallet.retryingAfterSavingsSync {
                    try await wallet.quoteSendAll(address: address, satsPerVByte: feeRate, coins: wallet.coinsForSendingAll)
                }
                apply(maximum.feeSats)
                return
            }

            // Fee for normal send (recipient + change outputs).
            let normalFee = try await wallet.retryingAfterSavingsSync {
                try await wallet.calculateTotalFee(
                    address: address,
                    amountSats: amountSats,
                    satsPerVByte: feeRate,
                    utxosToSpend: wallet.selectedUtxos
                )
            }
            apply(normalFee)
        } catch {
            guard isCurrentSend(), !(error is CancellationError) else { return }
            transactionFee = 0
            feeRefusal = nil
            if !hwSend.isActive, let refusal = OnchainError.of(error)?.refusalOnSend, let minFeeRate = refusal.minFeeRate {
                wallet.namedFeeRate = minFeeRate
                feeRefusal = refusal
                Logger.debug("The wallet named a higher rate for the fee: \(OnchainWalletService.redacted(error))")
                return
            }
            Logger.error("Failed to calculate actual fee: \(OnchainWalletService.redacted(error))")
            Logger.debug("Failed to calculate actual fee: \(error)")
            if hwSend.isActive, app.contactPaymentContext == nil {
                let balanceSats = hwSend.walletId.map { hwWalletManager.fundingBalance(walletId: $0) } ?? 0
                if Self.isSavingsFallbackShortOfFee(
                    fallbackWalletId: savingsFallbackWalletId,
                    walletId: hwSend.walletId,
                    previewErrorDetail: (error as? AppError)?.debugMessage,
                    amountSats: amountSats,
                    balanceSats: balanceSats,
                    feeReserveSats: HwFundingSigner.feeReserve(balanceSats: balanceSats, satsPerVByte: UInt64(feeRate))
                ) {
                    savingsFallbackWalletId = nil
                    app.toast(
                        type: .error,
                        title: t("other__pay_insufficient_savings"),
                        description: t("other__pay_insufficient_savings_description"),
                        accessibilityIdentifier: "InsufficientSavingsToast"
                    )
                    leaveAfterPreparationFailure()
                    return
                }
                app.toast(type: .error, title: t("other__try_again"), description: error.localizedDescription)
                if Self.leavesConfirmAfterFeeFailure(
                    isHardwarePayment: true,
                    isContactPayment: false,
                    afterFundingSwitch: afterFundingSwitch
                ) {
                    leaveAfterPreparationFailure()
                }
                return
            }
            // Savings that cannot send yet say so themselves, and the fee is calculated again once they can.
            guard hwSend.isActive || onchain.current.sendRefusal == nil else { return }
            if app.contactPaymentContext?.incomingPaymentRequest != nil {
                returnToAmountReview()
            }
            app.toast(type: .error, title: t("other__try_again"))
        }
    }

    @MainActor
    private func calculateRoutingFee() async {
        guard !requiresAmountReview else { return }
        guard let bolt11 = app.scannedLightningInvoice?.bolt11 else {
            wallet.routingFeeEstimateSats = 0
            return
        }

        if canSwitchWallet || app.selectedWalletToPayFrom == .lightning {
            // For invoices with a built-in amount, pass nil so LDK uses native msat precision
            let amountSats: UInt64? = app.scannedLightningInvoice?.amountSatoshis == 0 ? wallet.sendAmountSats : nil
            await wallet.refreshRoutingFeeEstimate(bolt11: bolt11, amountSats: amountSats)
        } else {
            wallet.routingFeeEstimateSats = 0
        }
    }

    private var swipedReview: SwipedReview {
        SwipedReview(
            payment: swipedPayment, sendAmountSats: wallet.sendAmountSats, isMaxAmount: wallet.isMaxAmountSend,
            feeRate: wallet.selectedFeeRateSatsPerVByte, coins: wallet.selectedUtxos.map { Set($0.map(\.outpoint)) },
            leg: app.paykitRoute?.serviceLeg, swapQuoteId: app.paykitSwapRoute?.quote?.quoteId, hardwareWalletId: hwSend.walletId,
            usesUsdt: app.paykitUsesUsdt, terms: app.paykitPaymentTerms, contact: app.contactPaymentContext,
            coinsForSendingAll: wallet.coinsForSendingAll.map(Set.init)
        )
    }

    /// What a swipe pays, compared after an async step so a swipe never goes on with a changed payment.
    private var swipedPayment: SwipedPayment {
        SwipedPayment(
            walletType: app.selectedWalletToPayFrom,
            bolt11: app.scannedLightningInvoice?.bolt11,
            onchainAddress: app.scannedOnchainInvoice?.address,
            // An invoice's own amount, which stays the same while the send amount is filled in from it after PIN.
            amountSats: app.scannedLightningInvoice.map(\.amountSatoshis).flatMap { $0 > 0 ? $0 : nil } ?? wallet.sendAmountSats,
            hasServiceLeg: app.paykitRoute?.serviceLeg != nil,
            hasSwapRoute: app.paykitSwapRoute != nil
        )
    }
}

/// The payment a swipe on Confirm started on: its source, route, invoices and amount.
struct SwipedPayment: Equatable {
    let walletType: WalletType
    let bolt11: String?
    let onchainAddress: String?
    let amountSats: UInt64?
    let hasServiceLeg: Bool
    let hasSwapRoute: Bool
}

/// What the payment reads from the send once its swipe has claimed it. The fee is not here, as the reviewed one stays the limit,
/// nor are the tags, which pay nothing.
struct SwipedReview: Equatable {
    let payment: SwipedPayment
    let sendAmountSats: UInt64?
    let isMaxAmount: Bool
    let feeRate: UInt32?
    let coins: Set<OnchainOutpoint>?
    let leg: ServiceRouteLeg?
    let swapQuoteId: String?
    let hardwareWalletId: String?
    let usesUsdt: Bool
    /// The amount, rate and deadline of a request.
    let terms: PaykitRequestPricing.Payment?
    let contact: ContactPaymentContext?
    let coinsForSendingAll: Set<OnchainOutpoint>?
}

/// One stay of a confirm screen on top of the send flow. Going Back, closing the sheet or opening the next screen leaves
/// it, so a step that finishes after that does not continue, even for an equal payment.
final class ConfirmScreenVisit {
    private(set) var isLeft = false

    func leave() {
        isLeft = true
    }
}

/// Holds a confirm screen while a swipe of it, or the payment it started, runs, until it moves on to the next screen or
/// returns to Confirm: Back, swipe back, the sheet's drag and the payment's inputs wait meanwhile. Each change reports at
/// once, not on the next redraw, since a screen covered by the PIN may not redraw.
@MainActor
@Observable
final class ConfirmSwipeLock {
    private(set) var runs = 0
    private(set) var isVisible = false
    private(set) var isSubmittingPayment = false
    /// Counts the returns to Confirm with nothing running, such as Back or Try again after a failed payment, which leave
    /// the swipe as it ended.
    private(set) var idleReturns = 0
    @ObservationIgnored var onLockChange: (Bool) -> Void = { _ in }
    /// Reports a running swipe whether or not Confirm shows, such as while the sync overlay replaces it during the
    /// payment's authentication. The sheet keeps the payment's source while it runs.
    @ObservationIgnored var onRunChange: (Bool) -> Void = { _ in }
    @ObservationIgnored private var isHolding = false
    @ObservationIgnored private var isReportingRun = false

    var isLocked: Bool {
        isRunning && isVisible
    }

    var isRunning: Bool {
        runs > 0 || isSubmittingPayment
    }

    func begin() {
        runs += 1
        report()
    }

    func end() {
        runs = max(0, runs - 1)
        report()
    }

    func setVisible(_ isVisible: Bool) {
        self.isVisible = isVisible
        if isVisible, runs == 0, !isSubmittingPayment {
            idleReturns += 1
        }
        report()
    }

    func setSubmittingPayment(_ isSubmittingPayment: Bool) {
        self.isSubmittingPayment = isSubmittingPayment
        report()
    }

    private func report() {
        if isRunning != isReportingRun {
            isReportingRun = isRunning
            onRunChange(isRunning)
        }
        guard isLocked != isHolding else { return }
        isHolding = isLocked
        SwipeBackState.confirmSwipeHolds += isLocked ? 1 : -1
        onLockChange(isLocked)
    }
}

extension View {
    /// Tracks the screen's stay and payment for `lock`, which tells the sheet of each change.
    func confirmSwipeLock(
        _ lock: ConfirmSwipeLock,
        isSubmittingPayment: Bool,
        onLockChange: @escaping (Bool) -> Void,
        onRunChange: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        onAppear {
            lock.onLockChange = onLockChange
            lock.onRunChange = onRunChange
            lock.setSubmittingPayment(isSubmittingPayment)
            lock.setVisible(true)
        }
        .onDisappear { lock.setVisible(false) }
        .onChange(of: isSubmittingPayment) { _, isSubmitting in lock.setSubmittingPayment(isSubmitting) }
    }
}

#Preview("Spark leg with a request note") {
    let onchain = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x")
    let leg = ServiceRouteLeg(
        service: SparkManager.routeService,
        endpoint: onchain,
        delivered: .sats(20000),
        debit: .sats(22190),
        atomicity: "trusted",
        validUntilUnix: 0
    )
    ScrollView {
        SendConfirmationView(
            navigationPath: .constant([]),
            isSubmittingPayment: .constant(false),
            hwSend: HwSendCoordinator(walletId: nil),
            requestPinCheck: { true },
            prepareIncomingPaymentRequest: {},
            routingCacheResetAttempted: false,
            isAmountReviewRequired: .constant(false)
        )
        .paykitRouteView(
            PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true, serviceLeg: leg),
            totalFeeSat: 2190,
            note: "Dinner on Friday"
        )
        .padding(16)
    }
    .background(Color.black)
    .environmentObject(AppViewModel())
    .environmentObject(ActivityListViewModel())
    .environmentObject(ContactsManager())
    .environmentObject(CurrencyViewModel())
    .environmentObject(FeeEstimatesManager())
    .environmentObject(SettingsViewModel.shared)
    .environmentObject(SheetViewModel())
    .environmentObject(WalletViewModel())
    .environmentObject(TagManager())
    .environment(HwWalletManager())
    .preferredColorScheme(.dark)
}

/// A payment request refused by the recheck right before submission. It reaches the send's caller only when nothing of the
/// payment is in doubt.
struct SubmissionRecheckRefusal: Error {
    let error: Error
}
