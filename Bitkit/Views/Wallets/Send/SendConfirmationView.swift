import BitkitCore
import LDKNode
import SwiftUI

struct SendConfirmationView: View {
    private static let providerKeyLength = 12

    @EnvironmentObject var app: AppViewModel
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
    @Binding var isAmountReviewRequired: Bool
    var amountIsRoot = false
    /// True while the send sheet is still loading the fee rate and choosing the funding source.
    var isSetupPending = false
    /// Tells the sheet when a running swipe holds this screen, so its drag waits too.
    var onLockChange: (Bool) -> Void = { _ in }
    var onRunChange: (Bool) -> Void = { _ in }

    @State private var showDetails = false
    @State private var showingBiometricError = false
    @State private var biometricErrorMessage = ""
    @State private var transactionFee: Int = 0
    @State private var feeCalculationId = 0
    @State private var currentWarning: WarningType?
    @State private var pendingWarnings: [WarningType] = []
    @State private var warningContinuation: CheckedContinuation<Bool, Error>?
    @State private var swipeProgress: CGFloat = 0
    @State private var walletSwitchContext: ConfirmationContext?
    @State private var walletSwitchRun: WalletSwitchRun?
    @State private var isPreparingDirectOnchainSend = false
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

        /// Whether the payment on screen is still the one this transaction was prepared for.
        func covers(address: String, amountSats: UInt64, feeRate: UInt32?, utxos: [SpendableUtxo]?) -> Bool {
            self.address == address && recipientAmountSats == amountSats && self.feeRate == feeRate && self.utxos == utxos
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
        let hardwareWalletID: String?
    }

    private var requiresAmountReview: Bool {
        isAmountReviewRequired
    }

    private var confirmationContext: ConfirmationContext? {
        guard navigationPath.last == nil || navigationPath.last == .confirm else { return nil }
        return sendContext
    }

    private var sendContext: ConfirmationContext? {
        guard !isSubmittingPayment, !requiresAmountReview,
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
            hardwareWalletID: hwSend.walletId
        )
    }

    private var isEditingSendDetails: Bool {
        navigationPath.last == .feeRate || navigationPath.last == .feeCustom || navigationPath.last == .tag
    }

    var accentColor: Color {
        if hwSend.isActive {
            return .brandAccent
        }
        return app.selectedWalletToPayFrom == .lightning ? .purpleAccent : .brandAccent
    }

    private var fundingSources: [SendFundingSource] {
        Self.fundingSources(
            hasLightningInvoice: app.scannedLightningInvoice != nil,
            hasOnchainInvoice: app.scannedOnchainInvoice != nil,
            hardwareWalletIds: hwWalletManager.wallets.compactMap { hardwareWallet in
                guard hardwareWallet.fundingBalanceSats > 0 || hardwareWallet.walletId == hwSend.walletId else {
                    return nil
                }
                return hardwareWallet.walletId
            }
        )
    }

    static func fundingSources(
        hasLightningInvoice: Bool,
        hasOnchainInvoice: Bool,
        hardwareWalletIds: [String]
    ) -> [SendFundingSource] {
        var sources: [SendFundingSource] = []
        if hasLightningInvoice {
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

    private var retainedSignedTx: HwFundingSignedTx? {
        retainedOrdinarySignedTx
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
        fundingSources.count > 1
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
        if let amount = app.fixedLightningAmountSats {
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
        Self.canEditScannedAmount(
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
        confirmationContent
    }

    private var confirmationLayout: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: reviewTitle,
                showBackButton: !navigationPath.isEmpty && !swipeLock.isLocked
            )

            VStack(alignment: .leading, spacing: 0) {
                if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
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
            .padding(.bottom, 44)

            if showDetails {
                if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
                    onchainView(invoice)
                } else if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
                    lightningView(invoice)
                }
            } else {
                PaymentReviewIllustration(swipeProgress: swipeProgress)
            }

            Spacer(minLength: 16)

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
                .accessibilityIdentifier("SendConfirmToggleDetails")
            }

            if isFeeRateMissing, wallet.feeRateLoadFailed {
                CustomButton(title: t("common__try_again"), size: .small) {
                    await retryFeeRate()
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, 16)
                .accessibilityIdentifier("SendConfirmRetryFeeRate")
            }

            SwipeButton(
                title: t("wallet__send_swipe"),
                accentColor: accentColor,
                isDisabled: isSwipeDisabled,
                isLoading: walletSwitchContext != nil || Self.isSwipeLoading(
                    isFeeRateMissing: isFeeRateMissing,
                    feeRateLoadFailed: wallet.feeRateLoadFailed,
                    isSubmittingPayment: isSubmittingPayment
                ),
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
            .accessibilityIdentifier("SendConfirm")
    }

    private var confirmationPreparation: some View {
        confirmationPresentation
            .task {
                // A retiring confirmation must not adopt a replacement sheet's payment state.
                if presentationID == nil {
                    presentationID = sheets.activeSheetConfiguration?.presentationID
                }
                ensureSendAmountFromScannedInvoicesIfNeeded()
                await selectCoinsForDirectOnchainSendIfNeeded()
                await calculateTransactionFee()
                await calculateRoutingFee()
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
            .onChange(of: wallet.selectedFeeRateSatsPerVByte) {
                Task {
                    await selectCoinsForDirectOnchainSendIfNeeded()
                    await calculateTransactionFee()
                }
            }
            .onChange(of: wallet.feeRateLoadFailed, initial: true) { _, failed in
                if failed, isFeeRateMissing {
                    showFeeRateUnavailableToast()
                }
            }
            .onChange(of: app.selectedWalletToPayFrom) {
                guard !requiresAmountReview else { return }
                ensureSendAmountFromScannedInvoicesIfNeeded()
                walletSwitchContext = sendContext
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
            .onAppear {
                if screenVisit.isLeft {
                    screenVisit = ConfirmScreenVisit()
                }
            }
            .confirmSwipeLock(swipeLock, isSubmittingPayment: isSubmittingPayment, onLockChange: onLockChange, onRunChange: onRunChange)
            .onDisappear {
                screenVisit.leave()
                startWalletSwitch(context: nil)
                if !isEditingSendDetails || sendContext != walletSwitchContext {
                    walletSwitchContext = nil
                }
                feeCalculationId += 1
            }
            .onChange(of: hwSend.walletId) {
                retainedOrdinarySignedTx = nil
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
    }

    private var reviewTitle: String {
        t("wallet__send_review")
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

            if let description = app.scannedLightningInvoice?.description, !description.isEmpty {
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
        }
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

    private func submitPayment() async throws {
        guard !isSubmittingPayment else { return }
        // Read now: returning from the PIN screen recalculates the fee, which would hide what this swipe approved.
        let reviewedRetainedTx = retainedOrdinarySignedTx
        guard !requiresAmountReview, walletSwitchContext == nil, !isPreparingOnchainSend else { throw CancellationError() }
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

        if try await showEarlierSendIfRepeat() {
            return
        }

        // The fee the warnings and this approval are for; an estimate finishing later must not stand in for it.
        let reviewedFeeSats = UInt64(max(0, transactionFee))

        // Validate payment and show warnings if needed
        let warnings = await validatePayment()
        if !warnings.isEmpty {
            let shouldProceed = try await showWarnings(warnings)
            if !shouldProceed {
                throw CancellationError()
            }
        }

        // Check if authentication is required for payments
        if settings.requirePinForPayments && settings.pinEnabled {
            if settings.useBiometrics && BiometricAuth.isAvailable {
                let result = await BiometricAuth.authenticate()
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
                let shouldProceed = await requestPinCheck()
                guard shouldProceed else {
                    throw CancellationError()
                }
            }
        }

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
            navigationPath.append(.hardwareSign)
        } else {
            try await performPayment(reviewedFeeSats: reviewedFeeSats)
        }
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

    private func showEarlierSendIfRepeat() async throws -> Bool {
        guard app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice else { return false }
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

    static func isSwipeLoading(isFeeRateMissing: Bool, feeRateLoadFailed: Bool, isSubmittingPayment: Bool = false) -> Bool {
        isSubmittingPayment || (isFeeRateMissing && !feeRateLoadFailed)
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
        isPreparingWallet: Bool = false,
        isAmountReviewRequired: Bool = false,
        isPreparingOnchainSend: Bool = false,
        isAwaitingSavingsSync: Bool = false
    ) -> Bool {
        isAwaitingSavingsSync || isAmountReviewRequired || isPreparingWallet || isPreparingOnchainSend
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
            isPreparingWallet: walletSwitchContext != nil,
            isAmountReviewRequired: requiresAmountReview,
            isPreparingOnchainSend: isPreparingOnchainSend,
            isAwaitingSavingsSync: app.selectedWalletToPayFrom == .onchain
                && Self.awaitsSavingsSync(
                    isHardwarePayment: hwSend.isActive,
                    hasSavingsHistory: wallet.hasSavingsHistory,
                    hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart,
                    transactionFee: transactionFee
                )
        )
    }

    private var isPreparingOnchainSend: Bool {
        isPreparingDirectOnchainSend
            || Self.isCalculatingOnchainFee(calculationId: onchainFeeCalculationId, latestCalculationId: feeCalculationId)
    }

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

    /// A hardware preview that fails leaves no fee to send with, so Confirm is left with the reason. After a funding switch
    /// Confirm stays, so another source can still be picked.
    static func leavesConfirmAfterFeeFailure(isHardwarePayment: Bool, afterFundingSwitch: Bool) -> Bool {
        isHardwarePayment && !afterFundingSwitch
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

    private func performPayment(reviewedFeeSats: UInt64) async throws {
        isSubmittingPayment = true
        defer { isSubmittingPayment = false }
        var createdMetadataPaymentId: String? = nil
        var onchainSend: (address: String, requestedSats: UInt64, isMaxAmount: Bool)?

        do {
            if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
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
                wallet.sendAmountSats = savedActivity?.value ?? amount

                Logger.info("Onchain send result txid: \(txid)")

                await navigationPath.append(Self.acceptedOnchainRoute(txid: txid, localFollowupComplete: savedActivity != nil))
            } else {
                throw NSError(
                    domain: "Payment", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid payment method or missing invoice data"]
                )
            }
        } catch is CancellationError {
            return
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
                paymentRequest: app.selectedWalletToPayFrom == .lightning ? app.scannedLightningInvoice?.bolt11 : nil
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
        presentationID != nil && presentationID == activePresentationID && address == currentAddress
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
        app.toast(
            type: .info,
            title: t("wallet__send_fee_increased_title"),
            description: t("wallet__send_fee_increased", variables: ["amount": currency.primaryAmountText(sats: reapproval.miningFeeSats)]),
            accessibilityIdentifier: "SendFeeIncreasedToast"
        )
    }

    private func validatePayment() async -> [WarningType] {
        var warnings: [WarningType] = []

        let amount: UInt64 = if app.selectedWalletToPayFrom == .lightning, let invoice = app.scannedLightningInvoice {
            wallet.sendAmountSats ?? invoice.amountSatoshis
        } else if app.selectedWalletToPayFrom == .onchain, let invoice = app.scannedOnchainInvoice {
            wallet.sendAmountSats ?? invoice.amountSatoshis
        } else {
            0
        }

        if let address = app.scannedOnchainInvoice?.address {
            let status = await hwSend.retainedSendStatus(address: address, sats: amount)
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
        if app.selectedWalletToPayFrom == .onchain {
            let fee = UInt64(max(0, transactionFee))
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
            app.selectedWalletToPayFrom = .lightning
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
        guard feeReapproval == nil, !Self.isSendApproved(isSwipeRunning: swipeLock.isRunning, route: navigationPath.last) else { return }
        Task {
            await selectCoinsForDirectOnchainSendIfNeeded()
            await calculateTransactionFee()
        }
    }

    private func selectCoinsForDirectOnchainSendIfNeeded() async {
        guard walletSwitchContext == nil, walletSwitchRun == nil,
              app.scannedLightningInvoice == nil,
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
            let status = await hwSend.retainedSendStatus(address: address, sats: amountSats)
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
                guard let fee = try await hwSend.preparePreview(
                    manager: hwWalletManager,
                    address: address,
                    sats: amountSats,
                    satsPerVByte: UInt64(feeRate)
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
            if hwSend.isActive {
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
                    afterFundingSwitch: afterFundingSwitch
                ) {
                    leaveAfterPreparationFailure()
                }
                return
            }
            // Stored coins can miss a deposit until this run's on-chain sync, which calculates the fee again when it lands.
            guard !Self.defersFeeFailureUntilSync(isHardwarePayment: hwSend.isActive, hasSyncedSavings: wallet.hasSyncedOnchainSinceStart)
            else { return }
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

    /// What a swipe pays, compared after an async step so a swipe never goes on with a changed payment.
    private var swipedPayment: SwipedPayment {
        SwipedPayment(
            walletType: app.selectedWalletToPayFrom,
            bolt11: app.scannedLightningInvoice?.bolt11,
            onchainAddress: app.scannedOnchainInvoice?.address,
            // An invoice's own amount, which stays the same while the send amount is filled in from it after PIN.
            amountSats: app.scannedLightningInvoice.map(\.amountSatoshis).flatMap { $0 > 0 ? $0 : nil } ?? wallet.sendAmountSats
        )
    }
}

/// The payment a swipe on Confirm started on: its source, route, invoices and amount.
struct SwipedPayment: Equatable {
    let walletType: WalletType
    let bolt11: String?
    let onchainAddress: String?
    let amountSats: UInt64?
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
