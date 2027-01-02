import BitkitCore
import LDKNode
import Paykit
import SwiftUI

struct SendConfirmationView: View {
    private static let providerKeyLength = 12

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

    @Binding var navigationPath: [SendRoute]
    @Binding var isSubmittingPayment: Bool
    let hwSend: HwSendCoordinator
    let requestPinCheck: () async -> Bool
    let routingCacheResetAttempted: Bool
    var preparingRequest: PaykitIncomingRequest?
    /// A fee or balance check can finish during a route lookup or authentication. Read the current review even in an older task.
    var requestPreparation: PaymentRequestPreparation?
    private var unfundedSource: WalletType? {
        requestPreparation?.unfundedSource
    }

    @Binding var isAmountReviewRequired: Bool
    var amountIsRoot = false
    /// True while the send sheet is still loading the fee rate and choosing the funding source.
    var isSetupPending = false
    var firstPayment: SubscriptionFirstPayment?
    var paykit: PaykitRequestsHost = PaykitWalletRequests.shared
    var biometrics = PaymentBiometrics()
    /// Tells the sheet when a running swipe holds this screen, so its drag waits too.
    var onLockChange: (Bool) -> Void = { _ in }
    var onRunChange: (Bool) -> Void = { _ in }
    var sheetHasSwipe: () -> Bool = { false }
    /// The contact payment's route and funding source are settled, so the sheet may hold a Savings route for its sync.
    var onContactRouteSettled: (WalletType) -> Void = { _ in }
    /// Shows the review of where the payment goes now, once the payee's details changed since this one.
    var onDestinationChanged: (ContactPaymentContext) async -> Void = { _ in }
    var router: PaykitRouteService.Router = PaykitRouteService.router
    /// False once a link took Send over from this review.
    var ownsSend: () -> Bool = { true }

    @State private var showDetails = false
    @State private var routedIncomingRequestId: PaykitIncomingRequest.ID?
    /// Set when Confirm picks a request's source itself, so that switch isn't routed twice.
    @State private var skipNextSourceReroute = false
    @State private var refusedRouteSource: WalletType?
    /// The source no way to pay was found from yet, while the wallet still starts. The swipe loads meanwhile.
    @State private var awaitingRouteSource: WalletType?
    @State private var routeQuestion = ConfirmRouteQuestion()
    /// What the wallet could pay from when the router was asked last.
    @State private var routedWallet: PaykitRouteWallet?
    @State private var isRouteWaitOver = false
    @State private var hasSwitchedSource = false
    @State private var hasShownAmountReview = false
    @State private var showingBiometricError = false
    @State private var biometricErrorMessage = ""
    @State private var transactionFee: Int = 0
    @State private var feeCalculationId = 0
    @State private var currentWarning: PendingWarning?
    @State private var swipeProgress: CGFloat = 0
    @State private var walletSwitchContext: ConfirmationContext?
    @State private var walletSwitchRun: WalletSwitchRun?
    @State private var manualCoinsRequestedContext: ConfirmationContext?
    @State private var isPreparingDirectOnchainSend = false
    @State private var isPreviewingContact = false
    /// Whether the way found to pay has its coins and fees, or the user has to see that there is none.
    @State private var isReviewPrepared = false
    /// The hardware wallet Confirm switched to because Savings could not pay the fixed amount.
    @State private var savingsFallbackWalletId: String?
    /// Whether the source was switched here and no hardware wallet's fee has come since. The rate can load after the switch.
    @State private var awaitsFeeAfterSwitch = false
    /// Whether Savings could not be prepared and the review went back, so the next tap on From tries a hardware wallet first.
    @State private var hasSavingsFailed = false
    @State private var onchainFeeCalculationId: Int?
    @State private var presentationID: UUID?
    @State private var retainedOrdinarySignedTx: HwFundingSignedTx?
    /// The hardware wallet that was asked for a payment it already signed. Until then one may have its fee fixed.
    @State private var signedPaymentCheckedWalletId: String?
    /// Whether a rate that could not be loaded is still to be told, which waits for that check.
    @State private var owesFeeRateFailure = false
    @State private var feeReapproval: FeeReapproval?

    /// The prepared transaction a swipe was refused for because it pays a higher mining fee than was shown, with the
    /// payment it was prepared for. The next swipe approves its actual fee and sends that same transaction.
    struct FeeReapproval: Equatable {
        /// Nil for a contact's payment, which is prepared again within the fee now approved.
        let candidateTxid: String?
        let address: String
        let requestedSats: UInt64
        let isMaxAmount: Bool
        let feeRate: UInt32
        let utxos: [SpendableUtxo]?
        let recipientAmountSats: UInt64
        let miningFeeSats: UInt64

        init(_ increased: OnchainSendFeeIncreased, address: String, requestedSats: UInt64, isMaxAmount: Bool, feeRate: UInt32,
             utxos: [SpendableUtxo]?)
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

        /// A contact's payment refused for `miningFeeSats`.
        init(miningFeeSats: UInt64, address: String, amountSats: UInt64, isMaxAmount: Bool, feeRate: UInt32, utxos: [SpendableUtxo]?) {
            candidateTxid = nil
            self.address = address
            requestedSats = amountSats
            self.isMaxAmount = isMaxAmount
            self.feeRate = feeRate
            self.utxos = utxos
            recipientAmountSats = amountSats
            self.miningFeeSats = miningFeeSats
        }

        /// Whether the payment on screen is still the one this transaction was prepared for.
        func covers(address: String, amountSats: UInt64, feeRate: UInt32?, utxos: [SpendableUtxo]?) -> Bool {
            OnchainAddress.isSame(self.address, address) && recipientAmountSats == amountSats && self.feeRate == feeRate && self.utxos == utxos
        }
    }

    @State private var screenVisit = ConfirmScreenVisit()
    @State private var swipeLock = ConfirmSwipeLock()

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

    /// Whether this screen has to load the rate itself: Savings pays its own send, none is there and nothing else is
    /// loading one.
    private var asksForFeeRate: Bool {
        preparingRequest == nil && !isSetupPending && walletSwitchContext == nil && isFeeRateMissing && ownsSend()
    }

    /// The speed this screen may load a rate for, none while a request is prepared. It asks again when the speed it names
    /// changes, as when a pick without a rate is dropped.
    private var feeRateLoadSpeed: TransactionSpeed? {
        preparingRequest == nil && !isSetupPending ? wallet.selectedSpeed : nil
    }

    /// The load can end after the sheet has closed or another payment has taken Send over, and is dropped then.
    private func loadMissingFeeRate() async {
        let presentationID = sheets.activeSheetConfiguration?.presentationID
        await wallet.loadMissingFeeRate(isCurrentSend: {
            sheets.activeSheetConfiguration?.presentationID == presentationID && ownsSend()
        })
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
              sheet.id == .send,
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

    /// How a request can be paid is known once it is prepared; before that only its currency is.
    private static func preparingAccentColor(_ request: PaykitIncomingRequest) -> Color {
        request.isUsdt ? .usdtAccent : .textSecondary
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

    /// The source a tap on From goes on to. For a code, one that holds less than it would pay is passed over while another one
    /// can pay, and so is Savings after it failed.
    static func nextFundingSource(
        after current: SendFundingSource,
        in sources: [SendFundingSource],
        app: AppViewModel,
        wallet: WalletViewModel,
        hasSavingsFailed: Bool,
        hardwareBalanceSats: (String) -> UInt64
    ) -> SendFundingSource? {
        let start = (sources.firstIndex(of: current) ?? -1) + 1
        let others = sources.indices.map { sources[(start + $0) % sources.count] }.filter { $0 != current }
        guard app.contactPaymentContext == nil, app.scannedLightningInvoice != nil,
              let amountSats = app.onchainAmountSats(wallet.sendAmountSats)
        else { return others.first }
        let payable = others.first { source in
            switch source {
            case .savings:
                // Savings can miss a deposit until this run's first sync
                !hasSavingsFailed
                    && (!wallet.hasSyncedOnchainSinceStart || amountSats <= UInt64(clamping: wallet.spendableOnchainBalanceSats))
            case let .hardware(walletId):
                amountSats <= hardwareBalanceSats(walletId)
            case .spending:
                app.spendingAmountSats(wallet.sendAmountSats).map { $0 <= UInt64(clamping: wallet.maxSendLightningSats) } ?? true
            case .usdt:
                true
            }
        }
        return payable ?? others.first
    }

    private var selectedFundingSource: SendFundingSource {
        if let walletId = hwSend.walletId {
            return .hardware(walletId: walletId)
        }
        return app.selectedWalletToPayFrom == .lightning ? .spending : .savings
    }

    /// A fixed-amount invoice is paid only for the amount it names.
    static func checkLightningAmount(invoiceAmountSats: UInt64, reviewedAmountSats: UInt64) throws {
        guard invoiceAmountSats == 0 || invoiceAmountSats == reviewedAmountSats else {
            throw AppError(message: t("common__error"), debugMessage: "The send amount differs from the invoice amount")
        }
    }

    static func confirmationFeeRate(retained: HwFundingSignedTx?, selected: UInt32?) -> UInt32? {
        guard let retained else { return selected }
        return UInt32(exactly: retained.feeRate.rounded(.up))
    }

    static func canEditConfirmationFee(retained: HwFundingSignedTx?, isLoading: Bool) -> Bool {
        retained == nil && !isLoading
    }

    private var confirmationFeeRate: UInt32? {
        Self.confirmationFeeRate(retained: retainedOrdinarySignedTx, selected: wallet.selectedFeeRateSatsPerVByte)
    }

    private var confirmationSpeed: TransactionSpeed {
        if retainedOrdinarySignedTx != nil, let confirmationFeeRate {
            return .custom(satsPerVByte: confirmationFeeRate)
        }
        return wallet.selectedSpeed
    }

    private var canEditFee: Bool {
        Self.canEditConfirmationFee(retained: retainedOrdinarySignedTx, isLoading: isHardwarePreparationLoading)
    }

    private var canSwitchFundingSource: Bool {
        fundingSources.count > 1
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
        !hwSend.isActive && app.canSwitchWallet(wallet)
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

    private struct PendingWarning {
        let id = UUID()
        let warning: WarningType
        let answer: CheckedContinuation<Bool, Never>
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
        guard let publicKey = preparingRequest?.payee ?? app.contactPaymentContext?.publicKey else {
            return nil
        }

        return contactsManager.shownContact(publicKey)
    }

    static func acceptedOnchainRoute(
        txid: String, localFollowupComplete: Bool,
        using attempts: OnchainSendAttemptService = .shared
    ) async -> SendRoute {
        guard localFollowupComplete else {
            return await onchainPendingRoute(txid: txid, using: attempts)
        }
        return .success(paymentId: txid)
    }

    static func onchainPendingRoute(
        txid: String? = nil,
        using attempts: OnchainSendAttemptService = .shared
    ) async -> SendRoute {
        if let context = try? await attempts.pendingContext(txid: txid) {
            return .onchainPending(context)
        }
        if let retained = try? await attempts.blockingAttempt() {
            let context = OnchainSendPendingContext(attemptId: retained.id, walletId: retained.walletId, txid: retained.txid)
            return .onchainOperationPending(context)
        }
        return .pending(paymentHash: nil, retryRoute: .confirm, paymentRequest: nil)
    }

    var body: some View {
        if unfundedSource != nil {
            // No routing, fee work or payment tasks on a read-only request.
            confirmationPresentation
        } else {
            confirmationContent
        }
    }

    private var confirmationLayout: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: reviewTitle,
                showBackButton: unfundedSource == nil && !navigationPath.isEmpty && !swipeLock.isLocked,
                action: AnyView(SendContactHeaderAvatar(publicKey: preparingRequest?.payee))
            )

            VStack(alignment: .leading, spacing: 0) {
                if let preparingRequest {
                    CaptionMText(t("wallet__payment_request_requested_amount"), textColor: .white64)
                        .padding(.bottom, 8)
                    if let sats = preparingRequest.sats {
                        MoneyStack(sats: Int(clamping: sats), showSymbol: true, testIdPrefix: "ReviewAmount")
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
                } else if app.selectedWalletToPayFrom == .lightning, app.paykitRoute != nil,
                          let sats = wallet.sendAmountSats ?? app.scannedOnchainInvoice?.amountSatoshis
                {
                    // Spending has no way to pay the contact yet, or none.
                    MoneyStack(sats: Int(sats), showSymbol: true, testIdPrefix: "ReviewAmount", onTap: navigateToAmount)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, oneOffPaymentRequest == nil ? 44 : 24)

            PaymentRequestHeldNote(request: oneOffPaymentRequest)

            if showDetails, unfundedSource == nil {
                if let route = app.paykitSwapRoute, let quote = route.quote {
                    swapRouteView(route, quote: quote)
                } else if let route = app.paykitRoute, let totalFeeSat = route.totalFeeSat {
                    paykitRouteView(route, totalFeeSat: totalFeeSat, note: oneOffPaymentRequestNote)
                } else if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
                    onchainView(invoice)
                } else if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
                    lightningView(invoice)
                } else if app.selectedWalletToPayFrom == .lightning, let route = app.paykitRoute {
                    // Another source can be picked while Spending has no way to pay, which has no fee either.
                    paykitRouteView(route, totalFeeSat: nil, note: oneOffPaymentRequestNote)
                }
            } else {
                if let request = oneOffPaymentRequest {
                    PaymentRequestSummary(
                        contactName: contactPaymentContact?.displayName ?? PubkyPublicKeyFormat.displayTruncated(request.payee),
                        note: oneOffPaymentRequestNote,
                        accentColor: accentColor,
                        showsFullNote: unfundedSource != nil
                    )
                    .padding(.bottom, 16)
                }

                PaymentReviewIllustration(swipeProgress: swipeProgress)
            }

            Spacer(minLength: 16)

            if let unfundedSource {
                BodySSBText(t(unfundedSource == .lightning ? "other__pay_insufficient_spending" : "other__pay_insufficient_savings"))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, 24)
                    .accessibilityIdentifier("PaymentRequestInsufficientFunds")
            } else if !UIScreen.main.isSmall || !showDetails {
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

            if preparingRequest == nil, offersFeeRateRetry {
                CustomButton(title: t("common__try_again"), size: .small) {
                    await loadMissingFeeRate()
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, 16)
                .accessibilityIdentifier("SendConfirmRetryFeeRate")
            }

            SwipeButton(
                title: t("wallet__send_swipe"),
                accentColor: accentColor,
                isDisabled: unfundedSource != nil || isSwipeDisabled,
                isLoading: unfundedSource == nil && isSwipeLoading,
                swipeProgress: $swipeProgress,
                resetCount: swipeLock.idleReturns,
                confirms: swipeConfirms,
                onSwipe: beginSwipe,
                onComplete: { [route = app.paykitRoute] in try await paySwiped(reviewing: route) }
            )
            .disabled(unfundedSource != nil)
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
                await prepareReview()
                // The task that took this one's place says whether the review is prepared.
                guard !Task.isCancelled else { return }
                // A payment to an LNURL continues on that one's own screen.
                isReviewPrepared = !isAwaitingRoute && isTopScreen
            }
            .onChange(of: isReviewSettled, initial: true) { _, isSettled in
                // A payment to an LNURL goes out on that one's own screen.
                guard isSettled, navigationPath.last != .lnurlPayConfirm, let firstPayment else { return }
                // The PIN screen cancels this view's own tasks.
                Task {
                    await firstPayment.pay(if: isTopScreen && firstPayment.pays(app.contactPaymentContext) && paysWithoutReview) {
                        guard beginSwipe() else { throw CancellationError() }
                        try await paySwiped(reviewing: app.paykitRoute)
                    }
                }
            }
            // A payment from Savings can open here with no rate, which would leave the swipe loading. It is asked for as the
            // screen opens, as a switch to Savings made on it loads its own.
            .task(id: feeRateLoadSpeed) {
                guard asksForFeeRate, !wallet.feeRateLoadFailed else { return }
                await loadMissingFeeRate()
            }
            .onChange(of: wallet.hasSavingsHistory) { _, hasHistory in
                // A first sync ever also sets hasSyncedOnchainSinceStart, which refreshes below
                if hasHistory, !wallet.hasSyncedOnchainSinceStart {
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
            .onChange(of: app.paykitRoute?.totalFeeSat) { previous, current in
                // A fee change during the drag resets the button before the swipe runs.
                if previous != nil, current != nil {
                    showDetails = true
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
                owesFeeRateFailure = failed
                tellFeeRateFailure()
            }
            .onChange(of: isSignedPaymentChecked) { tellFeeRateFailure() }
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
            .onChange(of: walletToRouteAgain) { _, wallet in
                guard let wallet, wallet != routedWallet else { return }
                Task { await routeAgain() }
            }
            .task(id: isAwaitingRoute) {
                guard isAwaitingRoute else { return }
                try? await Task.sleep(for: .seconds(SendSheet.syncTimeoutSeconds))
                guard !Task.isCancelled else { return }
                isRouteWaitOver = true
                // Not in this task, which ends with the wait.
                Task { await routeAgain() }
            }
            .onChange(of: navigationPath) { previous, path in
                guard preparingRequest == nil, previous.last == .amount, path.isEmpty, requiresAmountReview, !amountIsRoot else { return }
                _ = returnToAmountReviewIfNeeded()
            }
    }

    private func prepareReview() async {
        ensureSendAmountFromScannedInvoicesIfNeeded()
        await previewContactAmount()
        await routeContactPaymentOnConfirm()
        await prepareRoutedPayment()
    }

    /// Asks the router again once the wallet can pay from something else than when it found no way.
    private func routeAgain() async {
        guard unfundedSource == nil, isAwaitingRoute || isRouteRefused else { return }
        guard isTopScreen else {
            // Asked once this screen shows again.
            routedWallet = nil
            return
        }
        await routeContactPaymentOnConfirm(isAgain: true)
        guard unfundedSource == nil else { return }
        if !isRouteRefused {
            await prepareRoutedPayment()
        }
        // One that turned out to pay an LNURL goes on on that one's own screen.
        isReviewPrepared = !isAwaitingRoute && isTopScreen
    }

    private func prepareRoutedPayment() async {
        guard !isAwaitingRoute else { return }
        if prepareRequestCoinsIfNeeded() {
            return
        }
        await selectCoinsForDirectOnchainSendIfNeeded()
        await calculateTransactionFee()
        await calculateRoutingFee()
    }

    /// An invoice for one amount opens here without an amount screen, and a fee approved anew can lower the most a contact is
    /// sent, so where the payment goes is asked for the amount shown.
    private func previewContactAmount() async {
        guard let sats = wallet.sendAmountSats, !app.paykitUsesUsdt else { return }
        isPreviewingContact = true
        defer { isPreviewingContact = false }
        do {
            try await app.previewContactPayment(PaykitAmount(asset: .btc, atomic: sats), hwSend: hwSend)
        } catch is CancellationError {
        } catch {
            PaymentNavigationHelper.tellContactNotOpened(.error, AppViewModel.toastDescription(for: error), in: app)
        }
    }

    private var confirmationContent: some View {
        confirmationPreparation
            .covered(by: firstPayment)
            .onChange(of: sendContext) {
                if sendContext != walletSwitchContext {
                    walletSwitchContext = nil
                }
            }
            .onChange(of: confirmationContext == walletSwitchContext ? walletSwitchContext : nil, initial: true) { _, context in
                startWalletSwitch(context: context)
            }
            .onAppear {
                if screenVisit.isLeft {
                    screenVisit = ConfirmScreenVisit()
                }
            }
            .confirmSwipeLock(swipeLock, isSubmittingPayment: isSubmittingPayment, onLockChange: onLockChange, onRunChange: onRunChange)
            .onDisappear {
                screenVisit.leave()
                if let currentWarning {
                    resolveWarning(currentWarning, proceed: false)
                }
                startWalletSwitch(context: nil)
                if !isEditingSendDetails || sendContext != walletSwitchContext {
                    walletSwitchContext = nil
                }
                feeCalculationId += 1
            }
            .onChange(of: hwSend.walletId) {
                retainedOrdinarySignedTx = nil
                signedPaymentCheckedWalletId = nil
                guard preparingRequest == nil else { return }
                awaitsFeeAfterSwitch = true
                Task { await calculateTransactionFee() }
                // Savings and a hardware wallet both pay at the sheet's rate and both are on-chain, so a change between them
                // can find none with nothing else to load it, also when it ended the load of a switch made just before.
                if !isSetupPending, app.selectedWalletToPayFrom == .onchain, wallet.selectedFeeRateSatsPerVByte == nil,
                   ownsSend(), !wallet.feeRateLoadFailed
                {
                    Task { await loadMissingFeeRate() }
                }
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
                currentWarning?.warning.title ?? "",
                isPresented: .constant(currentWarning != nil),
                presenting: currentWarning
            ) { pending in
                Button(t("common__dialog_cancel"), role: .cancel) { resolveWarning(pending, proceed: false) }
                Button(t("wallet__send_yes")) { resolveWarning(pending, proceed: true) }
            } message: { pending in
                Text(pending.warning.message)
            }
    }

    private var reviewTitle: String {
        t(oneOffPaymentRequest.map(\.titleKey) ?? "wallet__send_review")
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
                        MoneyText(sats: Int(clamping: route.reviewedFeeSats ?? 0), size: .bodySSB, symbol: true, symbolColor: .textPrimary)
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

    func paykitRouteView(_ route: PaykitRouteUi, totalFeeSat: UInt64?, note: String?) -> some View {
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

            if let totalFeeSat {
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
                    guard canSwitchWallet else { return }
                    // A speed picked there pays from Savings.
                    leaveLightning { navigationPath.append(.feeRate) }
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
               PaymentRequestEndpoints.saysSomethingElse(description, than: oneOffPaymentRequestNote)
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
        leaveLightning {
            guard canSwitchFundingSource, let next = Self.nextFundingSource(
                after: selectedFundingSource,
                in: fundingSources,
                app: app,
                wallet: wallet,
                hasSavingsFailed: hasSavingsFailed,
                hardwareBalanceSats: { hwWalletManager.fundingBalance(walletId: $0) }
            ) else { return }
            selectFundingSource(next)
        }
    }

    /// `AppViewModel.leaveLightning`, unless Confirm was left or swiped meanwhile.
    private func leaveLightning(_ leave: @escaping () -> Void) {
        let visit = screenVisit
        app.leaveLightning {
            if !visit.isLeft, isTopScreen, !swipeLock.isRunning {
                leave()
            }
        }
    }

    private func selectFundingSource(_ source: SendFundingSource) {
        savingsFallbackWalletId = nil
        hasSavingsFailed = false
        switch source {
        case .usdt:
            navigationPath = amountIsRoot ? [] : [.amount]
        case .spending:
            hwSend.selectWallet(nil)
            app.payFromSpending(wallet)
        case .savings:
            hwSend.selectWallet(nil)
            app.payOnchain(from: wallet)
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
            app.payOnchain(from: wallet)
        }
    }

    /// What a swipe on this review approves, as shown.
    private var swipeConfirms: AnyHashable {
        let terms: [AnyHashable?] = [
            wallet.sendAmountSats,
            app.paykitUsesUsdt ? app.paykitReviewedAmount : nil,
            app.contactPaymentContext?.id,
            app.scannedOnchainInvoice?.address,
            app.scannedLightningInvoice?.bolt11,
            app.selectedWalletToPayFrom,
            hwSend.walletId,
            // The fee on screen, as a hardware wallet's is only copied over.
            app.selectedWalletToPayFrom == .onchain ? displayedTransactionFee : nil,
            app.paykitRoute?.deliveredSat,
            app.paykitRoute?.totalFeeSat,
            app.paykitSwapRoute?.reviewedFeeSats,
            tagManager.selectedTagsArray,
        ]
        return AnyHashable(terms)
    }

    /// As the finger lifts, so that nothing changes what the swipe pays before `paySwiped` starts.
    private func beginSwipe() -> Bool {
        guard !app.isLocked, !screenVisit.isLeft, !isSubmittingPayment,
              swipeLock.beginReview(anotherRunning: sheetHasSwipe(), stillUnlocked: app.lockCheck()) else { return false }
        app.stopLeavingLightning()
        return true
    }

    private func paySwiped(reviewing route: PaykitRouteUi?) async throws {
        defer {
            swipeLock.setSubmittingPayment(isSubmittingPayment)
            swipeLock.end()
        }
        try await submitPayment(reviewing: route)
    }

    /// A new service quote can pay the same endpoint on different terms.
    static func checkServiceTerms(reviewed: PaykitRouteUi?, current: PaykitRouteUi?) throws {
        guard reviewed?.deliveredSat == current?.deliveredSat, reviewed?.totalFeeSat == current?.totalFeeSat else {
            throw CancellationError()
        }
    }

    private func checkQuote(_ route: PaykitRouteUi?) throws {
        do {
            try Self.checkServiceTerms(reviewed: route, current: app.paykitRoute)
        } catch {
            showDetails = true
            throw error
        }
    }

    private func submitPayment(reviewing route: PaykitRouteUi?) async throws {
        let visit = screenVisit
        try swipeLock.checkReview(visit)
        try checkQuote(route)
        // Read now: returning from the PIN screen recalculates the fee, which would hide what this swipe approved.
        let reviewedRetainedTx = retainedOrdinarySignedTx
        let reviewedDestination = app.paykitDestination
        guard let reviewedGeneration = app.reviewedSendGeneration(ownsSend: ownsSend()), !requiresAmountReview, preparingRequest == nil,
              !isRequestSetupPending, walletSwitchContext == nil, !isRouteRefused, !isAwaitingRoute, !isAskingRoute,
              !prepareRequestCoinsIfNeeded(), !isPreparingOnchainSend else { throw CancellationError() }
        try await Self.requireManualCoinSelection(
            walletType: app.selectedWalletToPayFrom,
            isHardwarePayment: hwSend.isActive,
            coinSelectionMethod: settings.coinSelectionMethod,
            selectedUtxos: wallet.selectedUtxos
        ) {
            try await openManualCoinSelection()
        }
        try swipeLock.checkReview(visit)
        if isFeeRateMissing {
            try await wallet.setFeeRate(speed: wallet.selectedSpeed)
            try swipeLock.checkReview(visit)
        }

        // A link opened meanwhile has its own review, so no step of this swipe shows or approves anything for it.
        try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
        if try await showEarlierSendIfRepeat(paying: reviewedDestination, of: reviewedGeneration) {
            return
        }

        try swipeLock.checkReview(visit)
        // The fee the warnings and this approval are for; an estimate finishing later must not stand in for it.
        let reviewedFeeSats = UInt64(max(0, transactionFee))

        // Validate payment and show warnings if needed
        let warnings = await validatePayment()
        try swipeLock.checkReview(visit)
        try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
        for warning in warnings {
            guard !visit.isLeft, currentWarning == nil else { throw CancellationError() }
            let proceed: Bool = await withCheckedContinuation { answer in
                currentWarning = PendingWarning(warning: warning, answer: answer)
            }
            guard proceed else { throw CancellationError() }
            try swipeLock.checkReview(visit)
            // A link opened during a warning must get its own review.
            try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
        }

        try checkQuote(route)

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
        try swipeLock.checkReview(visit, approvedByPin: approvedByPin)
        guard !isSubmittingPayment else { throw CancellationError() }
        try checkQuote(route)
        try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
        guard unfundedSource == nil else { throw CancellationError() }

        if hwSend.isActive {
            let consentedToNewSignature = warnings.contains(.retainedHardwarePayment)
            if consentedToNewSignature, let invoice = app.scannedOnchainInvoice {
                hwSend.consentToNewSignature(address: invoice.address, sats: wallet.sendAmountSats ?? invoice.amountSatoshis)
            }
            let rebroadcastTx: HwFundingSignedTx? = if let address = app.scannedOnchainInvoice?.address, let sats = wallet.sendAmountSats {
                await hwSend.retainedRebroadcastTx(address: address, sats: sats)
            } else {
                nil
            }
            try swipeLock.checkReview(visit, approvedByPin: approvedByPin)
            guard !isSubmittingPayment else { throw CancellationError() }
            // The next screen signs what the app holds now, not what a link makes of it before that screen is there.
            try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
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
            guard let send = HwSendSignView.ReviewedSend(app: app, wallet: wallet, tags: tagManager.selectedTagsArray) else {
                throw CancellationError()
            }
            navigationPath.append(.hardwareSign(send))
            return
        }

        if let context = app.contactPaymentContext {
            do {
                isSubmittingPayment = true
                defer { isSubmittingPayment = false }
                try await payContact(context, reviewedFeeSats: reviewedFeeSats)
            } catch is PaykitDestinationChanged {
                if app.ownsContactPaymentContext(context), !screenVisit.isLeft {
                    await prepareReview()
                }
                // Resets the swipe, so the details now shown get their own swipe.
                throw CancellationError()
            }
        } else {
            isSubmittingPayment = true
            defer { isSubmittingPayment = false }
            try await performPayment(reviewedFeeSats: reviewedFeeSats)
        }
    }

    /// Pays the contact or its request the way this screen shows it, from the source and at the endpoint it names.
    private func payContact(_ context: ContactPaymentContext, reviewedFeeSats: UInt64) async throws {
        let send = PaykitSend(context: context, host: paykit)
        let generation = app.sendStateGeneration
        do {
            let plan = try await paykitPlan(send, reviewedFeeSats: reviewedFeeSats)
            Self.showSentAmount(plan.amountSats, of: generation, app: app, wallet: wallet)
            guard let payment = try await send.pay(plan, isShown: { app.ownsContactPaymentContext(context) }) else {
                // No other screen follows. Resets the swipe, and uncovers a first payment's review.
                throw CancellationError()
            }
            if let feeSats = send.feeAboveReviewed(payment), let address = plan.destination?.value, let feeRate = plan.satsPerVbyte {
                var sats = plan.amountSats
                if plan.sendMax {
                    sats = await (try? wallet.calculateMaxSendableAmount(address: address, satsPerVByte: feeRate)) ?? sats
                }
                // A link opened meanwhile keeps its own amount.
                guard app.sendStateGeneration == generation else {
                    await send.tellUnsent()
                    throw CancellationError()
                }
                reviewIncreasedFee(FeeReapproval(
                    miningFeeSats: feeSats, address: address, amountSats: sats, isMaxAmount: plan.sendMax, feeRate: feeRate,
                    utxos: wallet.selectedUtxos
                ))
                await previewContactAmount()
                // Resets the swipe, so the actual fee gets its own swipe, warnings and authentication.
                throw CancellationError()
            }
            if send.isSpendingOutdated(payment), await reviewSpendingAgain(send, plan: plan) {
                throw CancellationError()
            }
            let isSwap = app.paykitSwapRoute != nil
            // A provider takes a quote once, so another try asks for a new one from Amount.
            app.paykitSwapRoute?.quote = nil
            guard let route = await send.nextScreen(
                after: payment, retryRoute: isSwap ? .amount : .confirm, routingCacheResetAttempted: routingCacheResetAttempted, in: app
            ) else {
                throw CancellationError()
            }
            navigationPath.append(route)
        } catch let error as CancellationError {
            throw error
        } catch let error as PaykitDestinationChanged {
            // While it counts as submitted, as Send closes at once for a request that is over, before the user was told why.
            await onDestinationChanged(context)
            throw error
        } catch let earlier as PaykitEarlierPaymentOpen {
            await app.askToPayAgain(earlier, for: context)
            // Resets the swipe, so a payment beside the earlier one gets its own.
            throw CancellationError()
        } catch {
            Logger.error("Paykit payment not sent: \(error)", context: "SendConfirmation")
            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .confirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                contactPaymentContext: context
            )))
        }
    }

    /// The payment as reviewed. A Spark leg or a swap pays the on-chain endpoint from Spending for at most the fee shown.
    private func paykitPlan(_ send: PaykitSend, reviewedFeeSats: UInt64) async throws -> PaykitPaymentPlan {
        let destination = app.paykitDestination
        var plan: PaykitPaymentPlan
        if let swap = app.paykitSwapRoute, let quote = swap.quote {
            plan = try send.plan(swap: swap, sats: wallet.sendAmountSats ?? quote.deliveredSat)
        } else if let leg = app.paykitRoute?.serviceLeg {
            plan = try send.plan(rail: .onchain, sats: wallet.sendAmountSats ?? leg.deliveredSat, destination: destination)
            plan.viaSpending = true
            plan.spendingFeeCapSats = app.paykitRoute?.totalFeeSat
        } else if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
            let sats = wallet.sendAmountSats ?? invoice.amountSatoshis
            try Self.checkLightningAmount(invoiceAmountSats: invoice.amountSatoshis, reviewedAmountSats: sats)
            plan = try send.plan(rail: .lightning, sats: sats, destination: destination)
        } else {
            // Spending picked on this screen may still wait for its route, and Savings never stands in for it.
            guard app.selectedWalletToPayFrom == .onchain else { throw CancellationError() }
            let sats = wallet.sendAmountSats ?? app.scannedOnchainInvoice?.amountSatoshis ?? 0
            plan = try send.plan(rail: .onchain, sats: sats, destination: destination)
            plan.satsPerVbyte = wallet.selectedFeeRateSatsPerVByte
            plan.savingsFeeCapSats = reviewedFeeSats
            if send.context.incomingPaymentRequest == nil, let address = destination?.value {
                plan.sendMax = await isMaxAmountSend(address: address, sats: sats)
            }
            if !plan.sendMax {
                plan.coins = wallet.selectedUtxos?.map(\.outpoint)
            }
            feeReapproval = nil
        }
        plan.tags = tagManager.selectedTagsArray
        return plan
    }

    private func isMaxAmountSend(address: String, sats: UInt64) async -> Bool {
        if let feeReapproval,
           feeReapproval.covers(address: address, amountSats: sats, feeRate: wallet.selectedFeeRateSatsPerVByte, utxos: wallet.selectedUtxos)
        {
            return feeReapproval.isMaxAmount
        }
        return await shouldUseMaxOnchainSend(address: address, amountSats: sats)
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

    private func showEarlierSendIfRepeat(paying reviewedDestination: PaykitDestination?, of reviewedGeneration: UUID) async throws -> Bool {
        // Paykit decides whether a contact's payment repeats an earlier one, so only a plain invoice is decided here.
        guard app.selectedWalletToPayFrom == .lightning, app.contactPaymentContext == nil,
              let invoice = app.scannedLightningInvoice else { return false }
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
        try app.ensurePaysReviewed(reviewedDestination, of: reviewedGeneration)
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

    static func isFeeRateMissing(walletType: WalletType, isHardwarePayment: Bool, feeRate: UInt32?) -> Bool {
        walletType == .onchain && !isHardwarePayment && feeRate == nil
    }

    /// A hardware wallet pays at this rate too, unless it holds a payment already signed, so a rate that could not be
    /// loaded is asked for again there as well, once it is known to hold none.
    static func offersFeeRateRetry(
        walletType: WalletType, isSignedPaymentChecked: Bool, hasSignedPayment: Bool, feeRate: UInt32?, loadFailed: Bool
    ) -> Bool {
        walletType == .onchain && isSignedPaymentChecked && !hasSignedPayment && feeRate == nil && loadFailed
    }

    static func isSwipeLoading(
        isFeeRateMissing: Bool,
        feeRateLoadFailed: Bool,
        isPreparingRequest: Bool = false,
        isSetupPending: Bool = false,
        isSubmittingPayment: Bool = false,
        isAwaitingRoute: Bool = false
    ) -> Bool {
        isSubmittingPayment || isPreparingRequest || isSetupPending || isAwaitingRoute || (isFeeRateMissing && !feeRateLoadFailed)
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

    private var isSignedPaymentChecked: Bool {
        !hwSend.isActive || signedPaymentCheckedWalletId == hwSend.walletId
    }

    private func tellFeeRateFailure() {
        guard owesFeeRateFailure, isSignedPaymentChecked else { return }
        owesFeeRateFailure = false
        guard preparingRequest == nil, offersFeeRateRetry else { return }
        app.toast(
            type: .error,
            title: t("wallet__send_fee_rate_unavailable_title"),
            description: t("wallet__send_fee_rate_unavailable_text")
        )
    }

    static func requireManualCoinSelection(
        walletType: WalletType,
        isHardwarePayment: Bool,
        coinSelectionMethod: CoinSelectionMethod,
        selectedUtxos: [SpendableUtxo]?,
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
        selectedUtxos: [SpendableUtxo]?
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
        isAwaitingSavingsSync: Bool = false,
        isPreviewingContact: Bool = false,
        isAwaitingRoute: Bool = false
    ) -> Bool {
        isAwaitingSavingsSync || isAmountReviewRequired || isPreparingRequest || isSetupPending || isPreparingWallet || isPreparingOnchainSend ||
            isRouteRefused || isPreviewingContact || isAwaitingRoute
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

    private var offersFeeRateRetry: Bool {
        Self.offersFeeRateRetry(
            walletType: app.selectedWalletToPayFrom,
            isSignedPaymentChecked: isSignedPaymentChecked,
            hasSignedPayment: retainedOrdinarySignedTx != nil,
            feeRate: wallet.selectedFeeRateSatsPerVByte,
            loadFailed: wallet.feeRateLoadFailed
        )
    }

    private var isSwipeLoading: Bool {
        walletSwitchContext != nil || Self.isSwipeLoading(
            isFeeRateMissing: isFeeRateMissing,
            feeRateLoadFailed: wallet.feeRateLoadFailed,
            isPreparingRequest: preparingRequest != nil,
            isSetupPending: isRequestSetupPending,
            isSubmittingPayment: isSubmittingPayment,
            isAwaitingRoute: isAwaitingRoute || isAskingRoute
        )
    }

    /// Whether the source and the fee are worked out, so the swipe answers, or stays disabled until the user does something.
    private var isReviewSettled: Bool {
        isReviewPrepared && !isSwipeLoading && !isPreparingOnchainSend && !isAwaitingSavingsSync
    }

    /// Whether a payment approved elsewhere can go out as this review has it: not from a hardware wallet, with coins the
    /// user picks, for a fee that isn't known, or through Spark to an address or a swap, whose cost this review shows.
    private var paysWithoutReview: Bool {
        guard !isSwipeDisabled, !hwSend.isActive, app.paykitRoute?.serviceLeg == nil, app.paykitSwapRoute == nil else { return false }
        return app.selectedWalletToPayFrom != .onchain || transactionFee > 0 && settings.coinSelectionMethod != .manual
    }

    private var isAwaitingSavingsSync: Bool {
        app.selectedWalletToPayFrom == .onchain && Self.awaitsSavingsSync(
            isHardwarePayment: hwSend.isActive,
            hasSavingsHistory: wallet.hasSavingsHistory,
            hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart,
            transactionFee: transactionFee
        )
    }

    private var isSwipeDisabled: Bool {
        sheetHasSwipe() || Self.isSwipeDisabled(
            walletType: app.selectedWalletToPayFrom,
            isHardwarePayment: hwSend.isActive,
            isHardwareConfirmationUnavailable: isHardwareConfirmationUnavailable,
            feeRate: wallet.selectedFeeRateSatsPerVByte,
            isPreparingRequest: preparingRequest != nil,
            isSetupPending: isRequestSetupPending,
            isPreparingWallet: walletSwitchContext != nil,
            isAmountReviewRequired: requiresAmountReview,
            isPreparingOnchainSend: isPreparingOnchainSend,
            isRouteRefused: isRouteRefused,
            isAwaitingSavingsSync: isAwaitingSavingsSync,
            isPreviewingContact: isPreviewingContact,
            isAwaitingRoute: isAwaitingRoute || isAskingRoute
        )
    }

    private var isAwaitingRoute: Bool {
        awaitingRouteSource == app.selectedWalletToPayFrom && !hwSend.isActive
    }

    /// Whether the router's answer, which has the way to pay and its fee, is still to come. A refused route already keeps the
    /// swipe off, so asking for it again shows nothing.
    private var isAskingRoute: Bool {
        routeQuestion.isOpen(for: app.selectedWalletToPayFrom) && !hwSend.isActive && !isRouteRefused
    }

    private var isRouteRefused: Bool {
        refusedRouteSource == app.selectedWalletToPayFrom && !hwSend.isActive
    }

    private var isTopScreen: Bool {
        navigationPath.last == nil || navigationPath.last == .confirm
    }

    /// The wallet as the router would see it now, while the payment on screen has no way to be paid yet.
    private var walletToRouteAgain: PaykitRouteWallet? {
        isTopScreen && (isAwaitingRoute || isRouteRefused) ? routeWallet : nil
    }

    private var routeWallet: PaykitRouteWallet {
        let spark = SparkManager.shared
        return PaykitRouteWallet(
            isNodeRunning: wallet.nodeLifecycleState == .running,
            hasChannels: wallet.channels?.isEmpty == false || wallet.channelCount > 0,
            hasUsableChannels: wallet.hasUsableChannels,
            hasSyncedSavings: wallet.hasSyncedOnchainSinceStart,
            isSparkStarting: spark.isSupported && !spark.isReady && !spark.hasStartFailed,
            maxSendLightningSats: wallet.maxSendLightningSats,
            spendableOnchainSats: wallet.spendableOnchainBalanceSats
        )
    }

    private var isPreparingOnchainSend: Bool {
        isPreparingDirectOnchainSend
            || Self.isCalculatingOnchainFee(calculationId: onchainFeeCalculationId, latestCalculationId: feeCalculationId)
    }

    /// A hardware preview that fails leaves no fee to send with, so Confirm is left with the reason; a contact payment
    /// has its own amount review. After a funding switch Confirm stays, so another source can still be picked.
    /// A software Savings fee fails before the first on-chain sync because the wallet has no coins yet; the sync
    /// recalculates it, so the failure is not shown.
    static func defersFeeFailureUntilSync(isHardwarePayment: Bool, hasSyncedSavings: Bool) -> Bool {
        !isHardwarePayment && !hasSyncedSavings
    }

    /// A Savings send has nothing to approve until its fee is known: before the wallet's first sync ever, or while a fee
    /// from stored coins failed and waits for this run's sync.
    static func awaitsSavingsSync(isHardwarePayment: Bool, hasSavingsHistory: Bool, hasSyncedOnchain: Bool, transactionFee: Int) -> Bool {
        defersFeeFailureUntilSync(isHardwarePayment: isHardwarePayment, hasSyncedSavings: hasSavingsHistory)
            || (defersFeeFailureUntilSync(isHardwarePayment: isHardwarePayment, hasSyncedSavings: hasSyncedOnchain) && transactionFee <= 0)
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

    static func leavesConfirmAfterFeeFailure(isHardwarePayment: Bool, isContactPayment: Bool, afterFundingSwitch: Bool) -> Bool {
        isHardwarePayment && !isContactPayment && !afterFundingSwitch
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

    private func contactRecipient(_ contact: PubkyContact) -> some View {
        HStack(spacing: 8) {
            PubkyContactAvatar(contact: contact, size: 24)

            BodySSBText(contact.displayName)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("ReviewContactRecipient")
    }

    private var oneOffPaymentRequest: PaykitIncomingRequest? {
        preparingRequest ?? app.contactPaymentContext?.incomingPaymentRequest
    }

    private var contactSectionTitle: String {
        guard let request = oneOffPaymentRequest else { return t("wallet__send_to") }
        return request.isMerchantRequest ? t("wallet__send_to") : t("wallet__payment_request_contact")
    }

    private var oneOffPaymentRequestNote: String? {
        guard let note = oneOffPaymentRequest?.note.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else {
            return nil
        }

        return note
    }

    /// A request's Confirm opens with fixed terms and no amount screen, so the router is asked here: Direct switches the
    /// send to the endpoint it picks, and a Spark leg pays an on-chain request from Spending. A source switch on Confirm
    /// asks it again for any contact payment, so a leg never pays a send the payer moved to Savings.
    /// `isAgain` asks for a payment without a way so far.
    private func routeContactPaymentOnConfirm(sourceChanged: Bool = false, isAgain: Bool = false) async {
        // A swap route pays its own quote, so the router never adds a Spark leg beside it.
        guard let context = app.contactPaymentContext, app.paykitSwapRoute == nil, !app.paykitUsesUsdt, !hwSend.isActive,
              !isSubmittingPayment else { return }
        let request = context.incomingPaymentRequest
        guard unfundedSource == nil else { return }
        if sourceChanged {
            hasSwitchedSource = true
            isRouteWaitOver = false
        } else if !isAgain {
            guard let request, routedIncomingRequestId != request.id else { return }
        }
        let offered = PaykitRouteService.routeUi(for: context, canRouteThroughSpark: PaykitRouteService.canRouteThroughSpark)
        guard var route = app.paykitRoute ?? offered else { return }
        // Spark can be ready only since the router was asked last.
        if isAgain, offered?.offersSparkLeg == true {
            route.offersSparkLeg = true
        }
        let amountSats: UInt64
        if let request {
            guard let sats = (app.paykitPaymentTerms ?? app.paykitDestination)?.units ?? request.sats else { return }
            amountSats = sats
        } else {
            amountSats = route.deliveredSat ?? wallet.sendAmountSats ?? 0
        }
        guard amountSats > 0 else { return }
        // What can pay it shows while the router is asked.
        app.paykitRoute = route
        let questionId = UUID()
        routeQuestion.ask(questionId, from: app.selectedWalletToPayFrom)
        defer { routeQuestion.end(questionId) }
        if let request {
            routedIncomingRequestId = request.id
            // A request has no amount screen to pick its source, so pick it as that screen would: Savings when it covers
            // the amount and fee, otherwise Spending, where the Spark leg can carry it.
            if !hasSwitchedSource, app.selectedWalletToPayFrom == .onchain, app.scannedLightningInvoice == nil, app.lnurlPayData == nil {
                let startsOnSpending = await Self.requestStartsOnSpending(
                    savingsSendableSats: savingsSendableSats(),
                    amountSats: amountSats,
                    offersSparkLeg: route.offersSparkLeg
                )
                // The user can have picked another source meanwhile. Spending asks for its own route then. A hardware wallet
                // keeps paying, and Savings is asked for its route already, for when it is picked again.
                guard unfundedSource == nil, app.selectedWalletToPayFrom == .onchain else { return }
                if startsOnSpending, !hasSwitchedSource, !hwSend.isActive {
                    skipNextSourceReroute = true
                    app.selectedWalletToPayFrom = .lightning
                }
            }
        }
        let walletType = app.selectedWalletToPayFrom
        routeQuestion.ask(questionId, from: walletType)
        let source: PaykitRouteService.Source = walletType == .lightning ? .spending : .savings
        let outcome = await app.routeContactPaymentOnScreen(
            route,
            amountSats: amountSats,
            source: source,
            request: request,
            wallet: {
                let now = routeWallet
                routedWallet = now
                return now
            },
            refreshBalances: {
                // Nothing can be swiped meanwhile, whether or not it turns out payable.
                if refusedRouteSource != walletType {
                    awaitingRouteSource = walletType
                }
                await wallet.refreshAndSyncState()
            },
            isWaitOver: isRouteWaitOver,
            wasRefused: isAgain && refusedRouteSource == walletType,
            router: router
        )
        // The first call when Confirm opens keeps a refusal too, so a request with no route offers no swipe.
        refusedRouteSource = Self.refusedRouteSource(after: outcome, on: walletType, previous: refusedRouteSource)
        awaitingRouteSource = Self.awaitingRouteSource(after: outcome, on: walletType, previous: awaitingRouteSource)
        if outcome == .refused {
            // The user was told, so a way found later is for them to swipe.
            firstPayment?.leaveToUser()
        }
        if outcome == .stale {
            // A dropped answer settles nothing, so the wallet it was asked with is asked again when its source is back.
            routedWallet = nil
        }
        if Self.settlesContactRoute(hasRequest: request != nil, outcome: outcome) {
            onContactRouteSettled(walletType)
        }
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

    /// An incoming request routed to a source that may pay it is settled, and the sheet may then hold its Savings route
    /// for the first sync. A refusal stays on Confirm, whose state keeps the swipe off, and a contact payment without a
    /// request had its source chosen on Amount.
    static func settlesContactRoute(hasRequest: Bool, outcome: PaykitRouteOutcome) -> Bool {
        hasRequest && outcome != .refused && outcome != .waiting && outcome != .stale
    }

    static func awaitingRouteSource(after outcome: PaykitRouteOutcome, on walletType: WalletType, previous: WalletType?) -> WalletType? {
        switch outcome {
        case .waiting: walletType
        case .stale: previous
        case .direct, .leg, .refused, .swapFallback: nil
        }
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

    /// What Savings can send to the request's address after the on-chain fee; its balance while no fee rate is known.
    private func savingsSendableSats() async -> UInt64 {
        let balance = UInt64(max(0, wallet.spendableOnchainBalanceSats))
        guard let address = app.scannedOnchainInvoice?.address, let rate = wallet.selectedFeeRateSatsPerVByte else { return balance }
        return await (try? wallet.calculateMaxSendableAmount(address: address, satsPerVByte: rate)) ?? balance
    }

    static func requestStartsOnSpending(savingsSendableSats: UInt64, amountSats: UInt64, offersSparkLeg: Bool) -> Bool {
        offersSparkLeg && savingsSendableSats < amountSats
    }

    /// Pending and Sent read the amount from the wallet. So does the review of a link opened while `generation` was being paid,
    /// which keeps its own.
    static func showSentAmount(_ sats: UInt64, of generation: UUID, app: AppViewModel, wallet: WalletViewModel) {
        guard app.sendStateGeneration == generation else { return }
        wallet.sendAmountSats = sats
    }

    private func performPayment(reviewedFeeSats: UInt64) async throws {
        // Read before the first wait, as a link opened meanwhile replaces it.
        let generation = app.sendStateGeneration
        let lightningInvoice = app.selectedWalletToPayFrom == .lightning ? app.scannedLightningInvoice : nil
        var createdMetadataPaymentId: String? = nil
        var onchainSend: (address: String, requestedSats: UInt64, isMaxAmount: Bool)?

        do {
            if let invoice = lightningInvoice {
                let amount = wallet.sendAmountSats ?? invoice.amountSatoshis
                try Self.checkLightningAmount(invoiceAmountSats: invoice.amountSatoshis, reviewedAmountSats: amount)
                // Set the amount for other screens
                wallet.sendAmountSats = amount

                // Create pre-activity metadata for tags and activity address
                let paymentHash = invoice.paymentHash.hex
                createdMetadataPaymentId = paymentHash
                await createPreActivityMetadata(paymentId: paymentHash, paymentHash: paymentHash)

                // Perform the Lightning payment (10s timeout → navigate to pending for hold invoices)
                // For invoices with a built-in amount, pass sats: nil so LDK uses the invoice's
                // native millisatoshi precision instead of our truncated satoshi value.
                let paymentSats: UInt64? = invoice.amountSatoshis == 0 ? amount : nil
                do {
                    try await wallet.sendWithTimeout(
                        bolt11: invoice.bolt11,
                        sats: paymentSats,
                        onTimeout: { timedOutHash in
                            app.addPendingPaymentHash(timedOutHash)
                            navigationPath.append(.pending(paymentHash: timedOutHash, retryRoute: .confirm, paymentRequest: invoice.bolt11))
                        }
                    )
                    Logger.info("Lightning payment successful: \(paymentHash)")
                    navigationPath.append(.success(paymentId: paymentHash))
                } catch is PaymentTimeoutError {
                    // onTimeout callback already navigated to .pending; suppress throw
                    return
                }
            } else if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
                let amount = wallet.sendAmountSats ?? invoice.amountSatoshis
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
                onchainSend = (invoice.address, requestedSats, useMaxAmount)
                let result = try await wallet.send(
                    address: invoice.address,
                    sats: requestedSats,
                    isMaxAmount: useMaxAmount,
                    followupContext: OnchainSendFollowupContext(
                        feeSats: UInt64(transactionFee), feeRate: wallet.selectedFeeRateSatsPerVByte ?? 1,
                        tags: tagManager.selectedTagsArray, contact: nil,
                        createdAt: UInt64(Date().timeIntervalSince1970)
                    ),
                    reviewedMiningFeeSats: reviewedFeeSats,
                    reapprovedCandidateTxid: reapproval?.candidateTxid,
                    onPreDispatchFailure: { _ in }
                )
                let txid: String
                switch result {
                case let .accepted(acceptedTxid):
                    txid = acceptedTxid
                case let .rejected(rejectedTxid, reason):
                    Logger.warn("On-chain broadcast rejected for \(rejectedTxid): \(reason)", context: "SendConfirmation")
                    app.toast(
                        type: .warning,
                        title: t("wallet__onchain_broadcast_rejected"),
                        description: t("wallet__onchain_broadcast_rejected_note", variables: ["reason": reason])
                    )
                    await navigationPath.append(Self.onchainPendingRoute(txid: rejectedTxid))
                    return
                case let .unknown(unknownTxid):
                    Logger.warn("On-chain broadcast outcome unknown for \(unknownTxid)", context: "SendConfirmation")
                    app.toast(
                        type: .warning,
                        title: t("wallet__onchain_broadcast_unconfirmed"),
                        description: t("wallet__onchain_broadcast_unconfirmed_note")
                    )
                    await navigationPath.append(Self.onchainPendingRoute(txid: unknownTxid))
                    return
                }

                var savedActivity: OnchainActivity?
                do {
                    savedActivity = try await OnchainSendAttemptService.shared.resumeAcceptedOrdinarySend(
                        walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex)
                    )?.activity
                } catch {
                    Logger.warn("Accepted payment local follow-up remains guarded: \(error)", context: "SendConfirmation")
                }

                // The accepted attempt owns the original amount and metadata during local resume.
                Self.showSentAmount(savedActivity?.value ?? amount, of: generation, app: app, wallet: wallet)

                Logger.info("Onchain send result txid: \(txid)")

                await navigationPath.append(Self.acceptedOnchainRoute(txid: txid, localFollowupComplete: savedActivity != nil))
            } else {
                throw NSError(
                    domain: "Payment", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid payment method or missing invoice data"]
                )
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            if let attemptError = error as? OnchainSendAttemptError {
                switch attemptError {
                case .unresolved, .blocked, .duplicate, .outcomeNotSaved, .localFollowupNotSaved, .retryConstruction, .retryUnavailable,
                     .preDispatchCleanupFailed:
                    app.toast(attemptError)
                    await navigationPath.append(Self.onchainPendingRoute())
                    return
                case .preDispatch:
                    break
                }
            }
            if let paymentId = createdMetadataPaymentId {
                try? await CoreService.shared.activity.deletePreActivityMetadata(paymentId: paymentId)
            }
            Logger.error("Payment failed: \(error)")

            if case let OnchainSendAttemptError.preDispatch(refused) = error, let increased = refused as? OnchainSendFeeIncreased,
               let onchainSend, let feeRate = wallet.selectedFeeRateSatsPerVByte
            {
                guard isCurrentRefusedSend(address: onchainSend.address) else {
                    await OnchainSendAttemptService.shared.discardHeldCandidate(txid: increased.candidateTxid)
                    return
                }
                reviewIncreasedFee(FeeReapproval(
                    increased, address: onchainSend.address, requestedSats: onchainSend.requestedSats,
                    isMaxAmount: onchainSend.isMaxAmount, feeRate: feeRate, utxos: wallet.selectedUtxos
                ))
                // Resets the swipe, so the actual fee gets its own swipe, warnings and authentication.
                throw CancellationError()
            }

            if case let OnchainSendAttemptError.preDispatch(refused) = error, let unavailable = refused as? OnchainSendCandidateUnavailable {
                // The kept transaction is gone, so the review goes back to an estimate.
                guard isCurrentRefusedSend(address: onchainSend?.address) else { return }
                app.toast(type: .error, title: t("common__error"), description: unavailable.localizedDescription)
                Task { await calculateTransactionFee() }
                throw CancellationError()
            }

            navigationPath.append(.failure(SendFailureContext(
                error: error,
                retryRoute: .confirm,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: lightningInvoice?.bolt11
            )))
        }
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
        presentationID != nil && presentationID == activePresentationID
            && currentAddress.map { OnchainAddress.isSame($0, address) } == true
    }

    /// Shows the fee and amount of the prepared transaction in place of the estimate the refused swipe approved.
    private func reviewIncreasedFee(_ reapproval: FeeReapproval) {
        Logger.warn(
            "Prepared on-chain fee \(reapproval.miningFeeSats) sats exceeds the reviewed \(transactionFee) sats; asking again",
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
        showFeeIncreasedToast(feeSats: reapproval.miningFeeSats)
    }

    private func showFeeIncreasedToast(feeSats: UInt64) {
        app.toast(
            type: .info,
            title: t("wallet__send_fee_increased_title"),
            description: t("wallet__send_fee_increased", variables: ["amount": currency.primaryAmountText(sats: feeSats)]),
            accessibilityIdentifier: "SendFeeIncreasedToast"
        )
    }

    /// Shows how Spending pays the contact now in place of the way the refused swipe approved, for a swipe, warnings and
    /// authentication of its own. False when it can't pay any more.
    private func reviewSpendingAgain(_ send: PaykitSend, plan: PaykitPaymentPlan) async -> Bool {
        let context = send.context
        let isRouted = await app.rerouteSpending(
            context,
            amountSats: plan.amountSats,
            lightningSpendableSats: PaykitRouteService.lightningSpendableSats(source: .spending, maxSendLightningSats: wallet.maxSendLightningSats),
            savingsSats: UInt64(max(0, wallet.spendableOnchainBalanceSats)),
            contacts: contactsManager.contacts,
            router: router
        )
        // A payment closed meanwhile has no review to go back to.
        guard app.ownsContactPaymentContext(context) else {
            await send.tellUnsent()
            return true
        }
        guard isRouted else { return false }
        showDetails = true
        let feeSats = app.paykitSwapRoute?.reviewedFeeSats ?? app.paykitRoute?.totalFeeSat
        if let feeSats, let reviewedFeeSats = plan.spendingFeeCapSats, feeSats > reviewedFeeSats {
            showFeeIncreasedToast(feeSats: feeSats)
        } else {
            let isRequest = context.incomingPaymentRequest != nil
            app.toast(
                type: .error,
                title: t(isRequest ? "wallet__payment_request" : "slashtags__error_pay_title"),
                description: t(isRequest ? "wallet__payment_request_refused" : "wallet__contact_pay_refused"),
                accessibilityIdentifier: "PaymentRequestRefusedToast"
            )
        }
        if app.scannedLightningInvoice == nil, app.lnurlPayData != nil, app.paykitSwapRoute == nil, app.paykitRoute?.serviceLeg == nil {
            navigationPath.append(.lnurlPayConfirm)
        }
        return true
    }

    private func validatePayment() async -> [WarningType] {
        var warnings: [WarningType] = []

        if let address = app.scannedOnchainInvoice?.address {
            let status = await hwSend.retainedSendStatus(address: address, sats: Self.warningAmountSats(app: app, wallet: wallet))
            if status == .blocking {
                warnings.append(.retainedHardwarePayment)
            }
        }

        return warnings + Self.amountWarnings(
            app: app,
            wallet: wallet,
            currency: currency,
            hardwareBalanceSats: hwSend.isActive ? hwSend.availableSats : nil,
            transactionFee: transactionFee,
            warnsOver100: settings.warnWhenSendingOver100
        )
    }

    /// The amount the warnings read. A Spark leg delivers its amount on-chain from Spending, so it gets the on-chain checks.
    private static func warningAmountSats(app: AppViewModel, wallet: WalletViewModel) -> UInt64 {
        if let route = app.paykitSwapRoute {
            swapRouteWarningAmountSats(route, sendAmountSats: wallet.sendAmountSats)
        } else if let leg = app.paykitRoute?.serviceLeg {
            leg.deliveredSat
        } else if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
            wallet.sendAmountSats ?? invoice.amountSatoshis
        } else if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
            wallet.sendAmountSats ?? invoice.amountSatoshis
        } else {
            0
        }
    }

    /// The warnings for a large amount or a high fee: the same for a scanned payment, a contact and a payment request.
    static func amountWarnings(
        app: AppViewModel,
        wallet: WalletViewModel,
        currency: CurrencyViewModel,
        hardwareBalanceSats: UInt64?,
        transactionFee: Int,
        warnsOver100: Bool
    ) -> [WarningType] {
        var warnings: [WarningType] = []
        let amount = warningAmountSats(app: app, wallet: wallet)

        // Check if amount > 50% of balance
        let balance = if app.selectedWalletToPayFrom == .lightning {
            wallet.spendingSats(paying: amount)
        } else {
            hardwareBalanceSats ?? wallet.savingsSats
        }
        if amount > balance / 2 {
            warnings.append(.balance)
        }

        // Check if amount > $100 and warning is enabled
        if warnsOver100, let usdAmount = currency.convert(sats: amount, to: "USD"), usdAmount.value > 100.0 {
            warnings.append(.amount)
        }

        // Check if fee > $10 (only for onchain)
        let leg = app.paykitRoute?.serviceLeg
        if let swap = app.paykitSwapRoute {
            let fee = swap.reviewedFeeSats ?? 0
            let feeUsd = currency.convert(sats: fee, to: "USD")
            warnings += feeWarnings(
                feeSats: fee, amountSats: swap.quote?.deliveredSat ?? amount, isOverUsdLimit: feeUsd.map { $0.value > 10.0 } == true
            )
        } else if leg != nil || app.selectedWalletToPayFrom == .onchain {
            let fee = leg.map { $0.debitSat.saturatingSub($0.deliveredSat) } ?? UInt64(max(0, transactionFee))
            let feeUsd = currency.convert(sats: fee, to: "USD")
            warnings += feeWarnings(feeSats: fee, amountSats: amount, isOverUsdLimit: feeUsd.map { $0.value > 10.0 } == true)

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

    private func resolveWarning(_ pending: PendingWarning, proceed: Bool) {
        guard currentWarning?.id == pending.id else { return }
        currentWarning = nil
        pending.answer.resume(returning: proceed)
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
                address: address, satsPerVByte: rate, isCurrentSend: isCurrentSend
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
            savingsBalanceSats: AppViewModel.manualEntrySavingsSats(
                storedSats: wallet.spendableOnchainBalanceSats,
                hardwareSats: 0,
                hasSyncedSavings: wallet.hasSyncedOnchainSinceStart,
                isHardwareSend: hwSend.isActive
            ),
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
        guard let context = app.contactPaymentContext, context.incomingPaymentRequest != nil else { return false }
        if requiresAmountReview, !amountIsRoot, navigationPath.isEmpty, let presentationID {
            sheets.hideSheetIfActive(presentationID: presentationID, reason: "Back from the request amount review")
            return true
        }
        guard context.isPricedByRate else { return false }
        let destination = app.paykitDestination
        let paysLightning = app.selectedWalletToPayFrom == .lightning && app.paykitRoute?.serviceLeg == nil
        let minimumAmount = paysLightning ? (app.lnurlPayData?.minSendableSat ?? 1) : UInt64(Env.dustLimit)
        let meetsMinimum = destination?.units.map { $0 >= minimumAmount } == true
        if rebindMethod, !app.paykitUsesUsdt, !isSubmittingPayment,
           let previous = app.paykitPaymentTerms?.price, previous.asset == .btc, app.paykitReviewedAmount == previous,
           let price = destination?.price, price.asset == .btc, meetsMinimum
        {
            app.paykitPaymentTerms = destination
            app.paykitReviewedAmount = price
            wallet.sendAmountSats = price.atomic
        }
        guard destination != nil, destination == app.paykitPaymentTerms, meetsMinimum else {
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

        // Not for a code whose expired invoice went with the switch, which is like any other address from then on
        let canReturn = app.contactPaymentContext != nil || app.scannedLightningInvoice != nil

        func returnToFundingSelection() {
            guard canReturn else { return }
            if app.contactPaymentContext?.incomingPaymentRequest == nil || app.scannedLightningInvoice != nil {
                hasSavingsFailed = true
                app.payFromSpending(wallet)
            } else {
                returnToAmountReview()
            }
        }

        wallet.leaveInstantSpeed(for: settings.defaultTransactionSpeed)

        if wallet.selectedFeeRateSatsPerVByte == nil {
            do {
                try await wallet.setFeeRate(speed: wallet.selectedSpeed, isCurrentSend: isCurrentSend)
            } catch {
                guard isCurrentSend(), !(error is CancellationError) else { return }
                Logger.error("Failed to set fee rate when switching to on-chain: \(error)")
                if canReturn {
                    returnToFundingSelection()
                    app.toast(type: .error, title: t("other__try_again"))
                    return
                }
                // Tries once more, and offers that to the user where it fails again
                await loadMissingFeeRate()
            }
        }
        guard isCurrentSend(), wallet.selectedFeeRateSatsPerVByte != nil else { return }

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
                try await wallet.setUtxoSelection(coinSelectionAlgorythm: settings.coinSelectionAlgorithm, isCurrentSend: isCurrentSend)
            } catch {
                guard isCurrentSend(), !(error is CancellationError) else { return }
                Logger.error("Failed to set UTXO selection when switching to on-chain: \(error)")
                returnToFundingSelection()
                app.toast(
                    type: .error,
                    title: t("other__try_again"),
                    description: error.localizedDescription
                )
                if !canReturn, wallet.hasSyncedOnchainSinceStart {
                    leaveAfterPreparationFailure()
                }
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
              // Coins exist once the node runs and its on-chain wallet has synced, on this run or an earlier one
              wallet.hasSavingsHistory,
              let context = confirmationContext
        else { return }

        func isCurrentSend() -> Bool {
            !Task.isCancelled && confirmationContext == context
        }

        isPreparingDirectOnchainSend = true
        defer { isPreparingDirectOnchainSend = false }
        do {
            try await wallet.setUtxoSelection(coinSelectionAlgorythm: settings.coinSelectionAlgorithm, isCurrentSend: isCurrentSend)
        } catch {
            guard isCurrentSend(), !(error is CancellationError) else { return }
            Logger.error("Failed to select UTXOs for on-chain request: \(error)", context: "SendConfirmationView")
            // Stored coins can miss a deposit until this run's on-chain sync, which selects again when it lands.
            guard wallet.hasSyncedOnchainSinceStart else { return }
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

    @MainActor
    private func calculateTransactionFee() async {
        guard !Task.isCancelled, let context = confirmationContext else { return }
        feeCalculationId += 1
        let requestId = feeCalculationId

        func isCurrentSend() -> Bool {
            !Task.isCancelled && feeCalculationId == requestId && confirmationContext == context
        }

        func apply(_ fee: UInt64) {
            guard isCurrentSend() else { return }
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
                signedPaymentCheckedWalletId = hwSend.walletId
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
            let status = await hwSend.retainedSendStatus(address: address, sats: amountSats)
            guard isCurrentSend() else { return }
            retainedOrdinarySignedTx = status.retrySignedTx
            signedPaymentCheckedWalletId = walletId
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
                guard let fee = try await hwSend.preparePreview(
                    manager: hwWalletManager,
                    address: address,
                    sats: amountSats,
                    satsPerVByte: UInt64(feeRate)
                ) else { return }
                apply(fee)
                savingsFallbackWalletId = nil
                awaitsFeeAfterSwitch = false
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
            let useMaxAmount = await shouldUseMaxOnchainSend(
                address: address, amountSats: amountSats, feeRate: feeRate, isCurrentSend: isCurrentSend
            )
            guard isCurrentSend() else { return }
            if useMaxAmount {
                let sendAllFee = try await wallet.estimateSendAllFee(
                    address: address,
                    satsPerVByte: feeRate
                )
                apply(sendAllFee)
                return
            }

            // Fee for normal send (recipient + change outputs).
            let normalFee = try await wallet.calculateTotalFee(
                address: address,
                amountSats: amountSats,
                satsPerVByte: feeRate,
                utxosToSpend: wallet.selectedUtxos
            )
            apply(normalFee)
        } catch {
            guard isCurrentSend(), !(error is CancellationError) else { return }
            Logger.error("Failed to calculate actual fee: \(error)")
            transactionFee = 0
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
                    afterFundingSwitch: awaitsFeeAfterSwitch
                ) {
                    leaveAfterPreparationFailure()
                }
                return
            }
            // Stored coins can miss a deposit until this run's on-chain sync, which calculates the fee again when it lands.
            guard !Self.defersFeeFailureUntilSync(isHardwarePayment: hwSend.isActive, hasSyncedSavings: wallet.hasSyncedOnchainSinceStart)
            else { return }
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
            let amountSats: UInt64? = app.scannedLightningInvoice?.amountSatoshis == 0 ? app.spendingAmountSats(wallet.sendAmountSats) : nil
            await wallet.refreshRoutingFeeEstimate(bolt11: bolt11, amountSats: amountSats)
        } else {
            wallet.routingFeeEstimateSats = 0
        }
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

/// One stay of a confirm screen on top of the send flow. Going Back, closing the sheet or opening the next screen leaves
/// it, so a step that finishes after that does not continue, even for an equal payment.
final class ConfirmScreenVisit {
    private(set) var isLeft = false

    func leave() {
        isLeft = true
    }
}

/// The question to the router Confirm waits for. A newer one takes its place, as the router then drops the older answer.
struct ConfirmRouteQuestion {
    private var open: (id: UUID, source: WalletType)?

    mutating func ask(_ id: UUID, from source: WalletType) {
        open = (id, source)
    }

    mutating func end(_ id: UUID) {
        if open?.id == id {
            open = nil
        }
    }

    /// Another source doesn't wait for the answer.
    func isOpen(for source: WalletType) -> Bool {
        open?.source == source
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

    @ObservationIgnored private var stillUnlocked: () -> Bool = { false }

    /// Another confirmation can appear on the same sheet while this one waits.
    func beginReview(anotherRunning: Bool, stillUnlocked: @escaping () -> Bool) -> Bool {
        guard !anotherRunning, !isRunning else { return false }
        self.stillUnlocked = stillUnlocked
        begin()
        return true
    }

    /// The payment PIN replaces Confirm on purpose. An app lock always cancels approval.
    func checkReview(_ visit: ConfirmScreenVisit, approvedByPin: Bool = false) throws {
        guard runs > 0, stillUnlocked(), approvedByPin || !visit.isLeft else { throw CancellationError() }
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
        // A rebuilt Confirm observes the payment but didn't start a swipe it can finish.
        let ownsSwipe = runs > 0
        if ownsSwipe != isReportingRun {
            isReportingRun = ownsSwipe
            onRunChange(ownsSwipe)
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
