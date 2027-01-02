import BitkitCore
import SwiftUI

enum SendFundingSource: Equatable {
    case spending
    case savings
    case usdt
    case hardware(walletId: String)
}

/// What runs once Continue is tapped on Amount. A contact's quote can take minutes, so another amount or balance ends it.
@MainActor
@Observable
final class SendAmountContinue {
    private var running: Task<Void, Never>?
    @ObservationIgnored private var isQuoting = false

    var isRunning: Bool {
        running != nil
    }

    func run(_ work: @escaping () async -> Void) async {
        guard running == nil else { return }
        let task = Task { await work() }
        running = task
        await task.value
        if running == task {
            running = nil
        }
    }

    /// The answer of `ask`, or a `CancellationError` once `endQuote` ended the wait for it or the identity that pays `context` left,
    /// so nothing is told of the answer.
    func quote<Answer>(for context: ContactPaymentContext? = nil, _ ask: () async throws -> Answer) async throws -> Answer {
        isQuoting = true
        let answer: Result<Answer, Error>
        do {
            answer = try await .success(ask())
        } catch {
            answer = .failure(error)
        }
        // Checked first, as `isQuoting` may be about the next Continue by now.
        try Task.checkCancellation()
        isQuoting = false
        guard context?.isPayerSignedIn != false else { throw CancellationError() }
        return try answer.get()
    }

    /// Frees Continue at once and drops what the quote still answers. Without a quote under way it changes nothing.
    func endQuote(_ app: AppViewModel) {
        guard isQuoting else { return }
        isQuoting = false
        running?.cancel()
        running = nil
        // The router's answer is for a payment nobody asks for any more, its refusal too.
        app.paykitRoutingGeneration += 1
    }
}

struct SendAmountView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(UsdtWalletManager.self) private var usdt
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator

    @State private var amountViewModel: AmountInputViewModel
    @State private var maxSendableAmount: UInt64?
    @State private var maximumIncludesFirstSync = false
    /// The amount Available filled in, so a recovered fee rate can tell a tap of Available from the same number typed
    @State private var availableTapSats: UInt64?
    @State private var routingFee: UInt64 = 0
    @State private var continuing: SendAmountContinue
    @State private var usdtAmount = ""
    @State private var amountConversion = PaykitAmountEntryConversion()
    @State private var conversionError: String?
    @State private var showingFundingSources = false
    @State private var retainedRetrySats: UInt64?

    init(
        navigationPath: Binding<[SendRoute]>,
        hwSend: HwSendCoordinator,
        amountViewModel: AmountInputViewModel? = nil,
        continuing: SendAmountContinue? = nil
    ) {
        _navigationPath = navigationPath
        self.hwSend = hwSend
        _amountViewModel = State(initialValue: amountViewModel ?? AmountInputViewModel())
        _continuing = State(initialValue: continuing ?? SendAmountContinue())
    }

    var amountSats: UInt64 {
        amountViewModel.amountSats
    }

    private var canEditAmount: Bool {
        app.contactPaymentContext?.incomingPaymentRequest == nil && app.fixedLightningAmountSats == nil
    }

    private var fundingSources: [SendFundingSource] {
        if app.paykitSwapRoute != nil {
            return [.spending]
        }
        var sources: [SendFundingSource] = []
        // A Spark leg can carry an on-chain contact payment from Spending.
        if app.scannedLightningInvoice != nil || app.lnurlPayData != nil || app.paykitRoute?.offersSparkLeg == true {
            sources.append(.spending)
        }
        if app.scannedOnchainInvoice != nil {
            sources.append(.savings)
            sources.append(contentsOf: hwWalletManager.wallets.compactMap { hardwareWallet in
                guard hardwareWallet.fundingBalanceSats > 0 || hardwareWallet.walletId == hwSend.walletId else {
                    return nil
                }
                return .hardware(walletId: hardwareWallet.walletId)
            })
        }
        if settings.isUsdtEnabled, app.contactPaymentContext?.destination(.usdt) != nil {
            sources.append(.usdt)
        }
        return sources
    }

    private var selectedFundingSource: SendFundingSource {
        if app.paykitUsesUsdt {
            return .usdt
        }
        if let walletId = hwSend.walletId {
            return .hardware(walletId: walletId)
        }
        return app.selectedWalletToPayFrom == .lightning ? .spending : .savings
    }

    private var canSwitchFundingSource: Bool {
        fundingSources.count > 1
    }

    private var selectedSourceLabel: String {
        fundingSourceLabel(selectedFundingSource)
    }

    private var selectedSourceColor: Color {
        fundingSourceColor(selectedFundingSource)
    }

    private var assetButtonTestIdentifier: String {
        if canSwitchFundingSource {
            return "switch"
        }
        return switch selectedFundingSource {
        case .spending: "spending"
        case .savings: "savings"
        case .usdt: "usdt"
        case .hardware: "trezor"
        }
    }

    /// The amount to display in the available balance section
    /// For onchain transactions, this shows the max sendable amount (balance minus fees)
    /// For lightning transactions, this shows the max sendable lightning amount minus routing fees
    var availableAmount: UInt64 {
        if hwSend.isActive {
            return hwSend.availableSats
        } else if app.selectedWalletToPayFrom == .lightning {
            let maxSendLightning = UInt64(max(0, wallet.maxSendLightningSats))
            return maxSendLightning >= routingFee ? maxSendLightning - routingFee : 0
        } else {
            // For onchain, show max sendable amount if calculated, otherwise fall back to total balance
            return maxSendableAmount ?? UInt64(wallet.spendableOnchainBalanceSats)
        }
    }

    private var isValidAmount: Bool {
        if app.paykitUsesUsdt {
            return (try? parsePaykitAmountInput(asset: .usdt, value: usdtAmount)).map { $0.atomic > 0 && $0.atomic <= (usdt.balance ?? 0) } ?? false
        }
        let minAmount = app.selectedWalletToPayFrom == .lightning ? 1 : Env.dustLimit

        if !hwSend.isActive, app.selectedWalletToPayFrom == .lightning, let valid = sparkWithdrawalValidity {
            return valid
        }
        if app.selectedWalletToPayFrom == .lightning, let data = app.lnurlPayData,
           app.lnurlRefusal(data, amountSats: amountSats) != nil
        {
            return false
        }
        return amountSats >= minAmount && Self.isWithinSendableLimit(
            amountSats: amountSats,
            availableSats: availableAmount,
            retainedRetrySats: retainedRetrySats
        )
    }

    static func isWithinSendableLimit(amountSats: UInt64, availableSats: UInt64, retainedRetrySats: UInt64?) -> Bool {
        amountSats <= availableSats || amountSats == retainedRetrySats
    }

    /// Without a cap when nothing is sendable, so the pad stays usable (Continue stays disabled instead).
    static func amountInputCap(availableSats: UInt64, retainedRetrySats: UInt64?) -> UInt64? {
        let cap = max(availableSats, retainedRetrySats ?? 0)
        return cap > 0 ? cap : nil
    }

    /// Spark's whole balance pays a withdrawal to the contact, so Lightning's limit never caps it.
    private var sparkWithdrawalBalanceSats: UInt64 {
        guard app.contactPaymentContext != nil, app.paykitRoute?.offersSparkLeg == true, SparkManager.shared.isReady else { return 0 }
        return SparkManager.shared.balanceSats
    }

    private var sparkWithdrawalValidity: Bool? {
        PaykitRouteService.sparkWithdrawalValidity(
            route: app.paykitRoute,
            amountSats: amountSats,
            sparkBalanceSats: sparkWithdrawalBalanceSats
        )
    }

    /// The pad's cap: what Spending can send, or Spark's whole balance when a withdrawal can carry more.
    private var inputCapSats: UInt64 {
        guard !hwSend.isActive, app.selectedWalletToPayFrom == .lightning else { return availableAmount }
        return max(availableAmount, sparkWithdrawalBalanceSats)
    }

    /// A synced balance below the request is enough even when no fee rate or send-all estimate is available.
    static func canShowSavingsShortfall(
        amountSats: UInt64, spendableSats: Int, hasSynced: Bool, maximumIncludesFirstSync: Bool
    ) -> Bool {
        hasSynced && (UInt64(max(0, spendableSats)) < amountSats || maximumIncludesFirstSync)
    }

    private var canShowRequestShortfall: Bool {
        guard !hwSend.isActive, !hwSend.isFundingSourceLoading else { return false }
        if selectedFundingSource == .savings {
            return Self.canShowSavingsShortfall(
                amountSats: amountSats, spendableSats: wallet.spendableOnchainBalanceSats,
                hasSynced: wallet.hasSyncedOnchainSinceStart, maximumIncludesFirstSync: maximumIncludesFirstSync
            )
        }
        let spark = SparkManager.shared
        return Self.canShowSpendingShortfall(
            amountSats: amountSats, isSparkStarting: spark.isSupported && !spark.isReady && !spark.hasStartFailed,
            hasUsableChannels: wallet.hasUsableChannels,
            channelCount: wallet.channelCount, outboundSats: wallet.channels.map(LightningService.outboundSats)
        )
    }

    /// Let a channel that could pay reconnect before showing a shortfall, unless one is already usable.
    static func canShowSpendingShortfall(
        amountSats: UInt64, isSparkStarting: Bool, hasUsableChannels: Bool, channelCount: Int, outboundSats: UInt64?
    ) -> Bool {
        guard !isSparkStarting else { return false }
        if hasUsableChannels {
            return true
        }
        guard let outboundSats else { return channelCount == 0 }
        return outboundSats <= amountSats
    }

    /// Determines if the current amount is a max amount send
    var isMaxAmountSend: Bool {
        guard app.selectedWalletToPayFrom == .onchain, app.contactPaymentContext?.incomingPaymentRequest == nil else { return false }
        return amountSats == availableAmount && amountSats > 0
    }

    var body: some View {
        if app.paykitUsesUsdt, !settings.isUsdtEnabled {
            UsdtIntroContent(isEnablePrompt: true, onDecline: { dismiss() },
                             onEnable: { settings.setUsdtPreference(.enabled) })
        } else {
            content
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            SheetHeader(
                title: t(app.paykitUsesUsdt ? "usdt__amount" : "wallet__send_amount"),
                showBackButton: true,
                action: AnyView(SendContactHeaderAvatar()),
                topPadding: app.paykitUsesUsdt ? 28 : 32,
                bottomPadding: app.paykitUsesUsdt ? 22 : 24,
                dragIndicatorTopPadding: app.paykitUsesUsdt ? 8 : nil
            )

            VStack(alignment: .leading, spacing: 0) {
                if app.paykitUsesUsdt {
                    UsdtAmountHeader(amount: usdtAmount.isEmpty ? "0" : usdtAmount)
                        .accessibilityIdentifier("SendNumberField")
                } else {
                    NumberPadTextField(viewModel: amountViewModel, testIdentifier: "SendNumberField")
                        .onTapGesture { amountViewModel.togglePrimaryDisplay(currency: currency) }
                }
                if let conversionError {
                    BodySText(conversionError, textColor: .brandAccent).padding(.top, 12)
                }

                Spacer()

                // Available balance section
                HStack(alignment: .bottom) {
                    if app.paykitUsesUsdt {
                        VStack(alignment: .leading, spacing: 4) {
                            CaptionMText(t("wallet__send_available"), kerning: 1, lineHeight: 18)
                            BodySSBText(settings.hideBalance ? "•••••" : "<accent>$</accent> " + (usdt.balance.map { usdtOverviewAmount($0) } ?? "—"),
                                        accentColor: .textSecondary, kerning: 0, lineHeight: 20)
                        }
                    } else {
                        AvailableAmount(
                            label: t("wallet__send_available"),
                            amount: Int(availableAmount),
                            testIdentifier: "AvailableAmount"
                        )
                        .onTapGesture {
                            guard canEditAmount else { return }
                            amountConversion.reset()
                            amountViewModel.updateFromSats(availableAmount, currency: currency)
                            availableTapSats = app.selectedWalletToPayFrom == .onchain && !hwSend.isActive ? availableAmount : nil

                            if app.selectedWalletToPayFrom == .lightning {
                                app.toast(
                                    type: .info,
                                    title: t("wallet__send_max_spending__title"),
                                    description: t("wallet__send_max_spending__description")
                                )
                            }
                        }
                    }
                    Spacer()

                    NumberPadActionButton(
                        text: selectedSourceLabel,
                        trailingImageName: canSwitchFundingSource ? "chevron-down" : nil,
                        titleKerning: app.paykitUsesUsdt ? 1 : 0.8,
                        titleLineHeight: app.paykitUsesUsdt ? 18 : nil,
                        color: selectedSourceColor,
                        variant: .secondary,
                        disabled: continuing.isRunning,
                        isLoading: hwSend.isFundingSourceLoading
                    ) {
                        showingFundingSources = true
                    }
                    .accessibilityIdentifier("AssetButton-\(assetButtonTestIdentifier)")
                    .popover(isPresented: $showingFundingSources, arrowEdge: .bottom) {
                        fundingSourceMenu
                            .presentationCompactAdaptation(.popover)
                            .presentationBackground(Color.gray6)
                    }

                    if !app.paykitUsesUsdt {
                        NumberPadActionButton(
                            text: currency.primaryDisplay == .bitcoin ? "Bitcoin" : currency.selectedCurrency,
                            imageName: "arrow-up-down",
                            color: .brandAccent
                        ) {
                            withAnimation {
                                amountViewModel.togglePrimaryDisplay(currency: currency)
                            }
                        }
                        .accessibilityIdentifier("SendNumberPadUnit")
                    }
                }
                .padding(.bottom, app.paykitUsesUsdt ? 16 : 12)

                Divider()

                if let request = app.contactPaymentContext?.incomingPaymentRequest, request.period == nil,
                   !app.paykitUsesUsdt, amountSats > inputCapSats, !isValidAmount
                {
                    let note = request.note.trimmingCharacters(in: .whitespacesAndNewlines)
                    VStack(spacing: 24) {
                        PaymentRequestSummary(
                            contactName: contactsManager.shownContact(request.payee)?.displayName ?? PubkyPublicKeyFormat
                                .displayTruncated(request.payee),
                            note: note.isEmpty ? nil : note,
                            accentColor: selectedSourceColor,
                            showsFullNote: true
                        )
                        if canShowRequestShortfall {
                            BodySSBText(t(selectedFundingSource == .spending ? "other__pay_insufficient_spending" :
                                    "other__pay_insufficient_savings"))
                                .accessibilityIdentifier("PaymentRequestInsufficientFunds")
                        }
                    }
                    .frame(height: NumberPad.contentHeight)
                } else {
                    NumberPad(
                        type: app.paykitUsesUsdt ? .decimal : amountViewModel.getNumberPadType(currency: currency),
                        errorKey: amountViewModel.errorKey,
                        isDisabled: !canEditAmount
                    ) { key in
                        amountConversion.reset()
                        if app.paykitUsesUsdt {
                            usdtAmount = NumberPadInputHandler.handleInput(
                                key: key,
                                current: usdtAmount,
                                maxLength: 21,
                                maxDecimals: 6
                            )
                        } else {
                            amountViewModel.handleNumberPadInput(key, currency: currency)
                        }
                    }
                }

                CustomButton(
                    title: t("common__continue"),
                    isDisabled: !isValidAmount || conversionError != nil || hwSend.isFundingSourceLoading,
                    isLoading: continuing.isRunning,
                    titleKerning: app.paykitUsesUsdt ? 0 : 0.4,
                    titleLineHeight: app.paykitUsesUsdt ? 20 : nil
                ) {
                    await continuing.run(onContinue)
                }
                .accessibilityIdentifier("ContinueAmount")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SendAmount")
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .modifier(SheetBackgroundModifier(base: app.paykitUsesUsdt ? .gray7 : .black, applyGradient: !app.paykitUsesUsdt))
        .preference(key: SheetBackgroundPreferenceKey.self, value: app.paykitUsesUsdt ? .gray7 : nil)
        .onAppear {
            showSwitchedAmount()

            if !fundingSources.contains(selectedFundingSource), let firstSource = fundingSources.first {
                selectFundingSource(firstSource)
            }

            if let draftGeneration = wallet.sendAmountDraftGeneration, draftGeneration != app.sendStateGeneration {
                // A draft another send saved is not this send's amount
                wallet.sendAmountDraftGeneration = nil
                wallet.sendAmountSats = nil
            }

            // The sheet keeps this keypad for the recipient, so Back from Confirm or the sync overlay showing Amount again
            // keeps the payer's last edit rather than the amount Continue saved
            if amountViewModel.isSeeded {
                // The kept keypad's text may be in the unit shown before, such as after a switch to fiat on the signer
                amountViewModel.refreshDisplay(currency: currency)
            }
            if app.contactPaymentContext?.incomingPaymentRequest == nil, !amountViewModel.isSeeded {
                amountViewModel.isSeeded = true
                if Self.keepsDraft(draftGeneration: wallet.sendAmountDraftGeneration, sendGeneration: app.sendStateGeneration) {
                    // A draft saved by a funding switch outlives the view, a cleared one too; a scanned amount was only
                    // its prefill
                    if let draft = wallet.sendAmountSats, draft > 0 {
                        amountViewModel.updateFromSats(draft, currency: currency)
                    }
                } else if let invoice = app.scannedOnchainInvoice, invoice.amountSatoshis > 0 {
                    // Set the amount to the scanned onchain invoice amount if it exists
                    amountViewModel.updateFromSats(invoice.amountSatoshis, currency: currency)
                    wallet.restoreScannedSendAmount(invoice.amountSatoshis)
                } else if let lightningInvoice = app.scannedLightningInvoice,
                          lightningInvoice.amountSatoshis > 0,
                          wallet.sendAmountSats == nil || wallet.sendAmountSats == 0
                {
                    amountViewModel.updateFromSats(lightningInvoice.amountSatoshis, currency: currency)
                    wallet.sendAmountSats = lightningInvoice.amountSatoshis
                } else if let existingAmount = wallet.sendAmountSats, existingAmount > 0 {
                    amountViewModel.updateFromSats(existingAmount, currency: currency)
                }
            }

            updateRequestAmount()
            updateFixedLightningAmount()

            // Calculate max sendable amount for onchain transactions
            if hwSend.isActive || app.selectedWalletToPayFrom == .onchain {
                Task {
                    await calculateMaxSendableAmount()
                }
            } else if app.selectedWalletToPayFrom == .lightning {
                Task {
                    await calculateRoutingFee()
                }
            }
        }
        .task {
            if usdt.shouldRefresh(enabled: settings.isUsdtEnabled) {
                await usdt.refresh()
            }
        }
        .onChange(of: amountSats) { _, newValue in
            if newValue != availableTapSats {
                availableTapSats = nil
            }
            continuing.endQuote(app)
        }
        .onChange(of: usdtAmount) { continuing.endQuote(app) }
        .onChange(of: hwSend.isActive) { availableTapSats = nil }
        .onChange(of: app.selectedWalletToPayFrom) { _, newValue in
            // Send can move a code to Savings by itself
            showSwitchedAmount()
            availableTapSats = nil
            // Recalculate max sendable amount when switching wallet types
            if hwSend.isActive || newValue == .onchain {
                Task {
                    await calculateMaxSendableAmount()
                }
                routingFee = 0
            } else if newValue == .lightning {
                Task {
                    await calculateRoutingFee()
                }
                maxSendableAmount = nil
                maximumIncludesFirstSync = false
            }
        }
        .onChange(of: hwSend.walletId) {
            Task {
                await calculateMaxSendableAmount()
            }
        }
        .onChange(of: wallet.hasSyncedOnchainSinceStart) { _, hasSynced in
            // A maximum taken before the first sync counted no coins
            if Self.recalculatesMaxAfterSync(hasSynced: hasSynced, isHardwarePayment: hwSend.isActive, walletType: app.selectedWalletToPayFrom) {
                Task {
                    await calculateMaxSendableAmount()
                }
            }
        }
        .onChange(of: wallet.selectedFeeRateSatsPerVByte) {
            // Recalculate max sendable amount when fee rate becomes available or changes
            if hwSend.isActive || app.selectedWalletToPayFrom == .onchain {
                Task {
                    await calculateMaxSendableAmount()
                }
            }
        }
        .task(id: [hwSend.walletId, app.scannedOnchainInvoice?.address]) {
            await loadRetainedRetrySats()
        }
        .onChange(of: inputCapSats, initial: true) { updateInputCap() }
        .onChange(of: retainedRetrySats) { updateInputCap() }
        .onChange(of: amountViewModel.maxExceededCount) { showMaxExceededToast() }
    }

    private func onContinue() async {
        let generation = app.sendStateGeneration
        let pathAtContinue = navigationPath
        let continuedAmountSats = amountSats
        // Back, a new recipient or an edited amount while a request runs ends this Continue; the edit stays on Amount
        // for a fresh Continue
        let ownsVisit = { Self.continueOwnsVisit(
            generation: generation,
            currentGeneration: app.sendStateGeneration,
            pathAtContinue: pathAtContinue,
            path: navigationPath,
            continuedAmountSats: continuedAmountSats,
            amountSats: amountSats
        ) }

        do {
            if app.contactPaymentContext?.incomingPaymentRequest != nil {
                guard let terms = app.paykitDestination, let expected = terms.price else { throw PaykitAmountError.rateUnavailable }
                let entered = try enteredPaykitAmount()
                guard expected == entered else { updateRequestAmount(); return }
                app.paykitPaymentTerms = terms
            } else if app.contactPaymentContext != nil {
                let entered = try enteredPaykitAmount()
                do {
                    _ = try await continuing.quote { try await app.previewContactPayment(entered, hwSend: hwSend) }
                } catch let error where !(error is CancellationError) {
                    Logger.error(error, context: "Failed to check the contact's payment details")
                    guard ownsVisit() else { return }
                    PaymentNavigationHelper.tellContactNotOpened(.error, AppViewModel.toastDescription(for: error), in: app)
                    return
                }
                guard ownsVisit(), try enteredPaykitAmount() == entered else { return }
            }
            if app.contactPaymentContext != nil {
                app.paykitReviewedAmount = try enteredPaykitAmount()
            }
            if app.paykitUsesUsdt {
                guard let recipient = app.contactPaymentContext?.destination(.usdt)?.value else { return }
                let amount = try parsePaykitAmountInput(asset: .usdt, value: usdtAmount)
                navigationPath.append(.usdt(recipient: recipient, amount: amount.inputValue))
                return
            }
            wallet.sendAmountSats = amountSats
            wallet.isMaxAmountSend = isMaxAmountSend

            if hwSend.isActive {
                let retainedSignedTx: HwFundingSignedTx? = if let address = app.scannedOnchainInvoice?.address {
                    await hwSend.retainedSendStatus(address: address, sats: amountSats).retrySignedTx
                } else {
                    nil
                }
                if retainedSignedTx == nil {
                    // The rate can still be loading after a switch, and the device's review loads none
                    await wallet.loadMissingFeeRate(isCurrentSend: { app.sendStateGeneration == generation })
                    guard ownsVisit() else { return }
                }
                guard let address = app.scannedOnchainInvoice?.address,
                      let feeRate = SendConfirmationView.confirmationFeeRate(
                          retained: retainedSignedTx,
                          selected: wallet.selectedFeeRateSatsPerVByte
                      )
                else {
                    throw AppError(message: t("other__try_again"), debugMessage: "Missing hardware send address or fee rate")
                }
                guard try await hwSend.preparePreview(
                    manager: hwWalletManager,
                    address: address,
                    sats: amountSats,
                    satsPerVByte: UInt64(feeRate)
                ) != nil else { return }
                navigationPath.append(.confirm)
                return
            }

            // A swap route alone is quoted below; next to a Spark route, the router goes first and the swap covers what
            // Spark can't pay, so a smaller amount entered later goes back to Spark.
            if !app.paykitUsesUsdt, app.paykitSwapRoute == nil || app.paykitRoute != nil, let context = app.contactPaymentContext,
               let route = app.paykitRoute ?? PaykitRouteService.routeUi(for: context, canRouteThroughSpark: PaykitRouteService.canRouteThroughSpark)
            {
                let swapFallback = route.offersSparkLeg && app.selectedWalletToPayFrom == .lightning ? swapRouteFallback(context) : nil
                let routedAmountSats = amountSats
                let outcome = try await continuing.quote {
                    await routePaykitPayment(route, request: context.incomingPaymentRequest, hasSwapFallback: swapFallback != nil)
                }
                // An amount edited while the router answered no longer matches the saved send amount, so the answer is
                // dropped and the next Continue routes the new amount.
                guard amountSats == routedAmountSats else { return }
                switch outcome {
                case .leg:
                    app.paykitSwapRoute = nil
                    navigationPath.append(.confirm)
                    return
                case .refused, .waiting, .stale:
                    return
                case .direct:
                    app.paykitSwapRoute = nil
                case .swapFallback:
                    app.paykitSwapRoute = swapFallback
                }
            }

            // Lightning payment
            if app.selectedWalletToPayFrom == .lightning {
                if UInt64(max(0, wallet.maxSendLightningSats)) < amountSats {
                    app.toast(
                        type: .error,
                        title: "Insufficient Funds",
                        description: "You do not have enough funds in the selected wallet."
                    )
                    return
                }

                if let route = app.paykitSwapRoute {
                    guard await quoteSwapRoute(route) else { return }
                    navigationPath.append(.confirm)
                    return
                }

                let paysLnurl = app.lnurlPayData != nil && app.scannedLightningInvoice == nil
                guard !paysLnurl || app.validateRoutedLnurlAmount(amountSats: amountSats) else { return }
                navigationPath.append(paysLnurl ? .lnurlPayConfirm : .confirm)
                return
            }

            // Onchain transaction
            if wallet.selectedFeeRateSatsPerVByte == nil {
                // Earlier lookups failed (a fee outage), so coin selection would have no rate: load it again here,
                // keeping the typed amount, rather than leave Continue failing until Confirm could offer Try Again
                let tookAvailable = Self.tookAvailable(tapSats: availableTapSats, amountSats: amountSats)
                let speed = wallet.selectedSpeed
                // A send that replaced this one owns the rate and its failure flag
                try await wallet.loadFeeRateWithRetry(speed: speed, isCurrentSend: {
                    app.sendStateGeneration == generation && wallet.selectedSpeed == speed
                })
                guard ownsVisit() else { return }
                // The limit counted the whole balance without a rate; it is the maximum left after the fee from now on
                await calculateMaxSendableAmount()
                guard ownsVisit() else { return }
                // An edit while the rate loaded makes the amount typed, even when it reads the same again
                if tookAvailable, Self.tookAvailable(tapSats: availableTapSats, amountSats: amountSats) {
                    // The payer reviews the reduced maximum and continues again
                    amountViewModel.updateFromSats(availableAmount, currency: currency)
                    availableTapSats = availableAmount
                    return
                }
                // A typed amount stays as typed. Over the new limit, Continue stays disabled until the payer lowers it.
                guard amountSats <= availableAmount else { return }
                // The amount may now equal the post-fee maximum, which coin selection spends as the whole balance
                wallet.isMaxAmountSend = isMaxAmountSend
            }
            if settings.coinSelectionMethod == .manual {
                try await wallet.loadAvailableUtxos()
                guard ownsVisit() else { return }

                if wallet.availableUtxos.isEmpty {
                    app.toast(
                        type: .error,
                        title: "No UTXOs",
                        description: "You do not have any UTXOs to spend."
                    )
                    return
                }

                if wallet.availableUtxos.reduce(0, { $0 + $1.valueSats }) < amountSats {
                    app.toast(
                        type: .error,
                        title: "Insufficient Funds",
                        description: "You do not have enough funds in the selected wallet."
                    )
                    return
                }

                navigationPath.append(.utxoSelection) // User needs to select utxos
            } else {
                try await wallet.setUtxoSelection(coinSelectionAlgorythm: settings.coinSelectionAlgorithm)
                guard ownsVisit() else { return }

                let totalSelectedSats = wallet.selectedUtxos?.reduce(0) { $0 + $1.valueSats } ?? 0
                if totalSelectedSats < amountSats {
                    app.toast(
                        type: .error,
                        title: "Insufficient Funds",
                        description: "You do not have enough funds in the selected wallet."
                    )
                    return
                }

                navigationPath.append(.confirm)
            }
        } catch {
            Logger.error(error, context: "Failed to set fee rate or send amount")
            // A request that failed after Back or a new recipient belongs to a screen the payer has left
            guard !(error is CancellationError), ownsVisit() else { return }
            app.toast(type: .error, title: "Send Error", description: AppViewModel.toastDescription(for: error))
        }
    }

    private func enteredPaykitAmount() throws -> PaykitAmount {
        try app.paykitUsesUsdt ? parsePaykitAmountInput(asset: .usdt, value: usdtAmount) : PaykitAmount(asset: .btc, atomic: amountSats)
    }

    /// Available filled in this amount, rather than the payer typing the same number.
    static func tookAvailable(tapSats: UInt64?, amountSats: UInt64) -> Bool {
        tapSats == amountSats && amountSats > 0
    }

    /// An on-chain Continue routes only from the Amount visit it started in, for the recipient it started with.
    static func continueOwnsVisit(
        generation: UUID,
        currentGeneration: UUID,
        pathAtContinue: [SendRoute],
        path: [SendRoute],
        continuedAmountSats: UInt64,
        amountSats: UInt64
    ) -> Bool {
        generation == currentGeneration && path == pathAtContinue && amountSats == continuedAmountSats
    }

    private func quoteSwapRoute(_ route: PaykitSwapRoute) async -> Bool {
        let generation = app.sendStateGeneration
        let context = app.contactPaymentContext
        let quotedAmountSats = amountSats
        do {
            let paykitRoute = try await continuing.quote(for: context) {
                try await PubkySwapsRouteService.quote(
                    amountSats: quotedAmountSats,
                    endpoint: route.endpoint,
                    lightningSpendableSats: UInt64(max(0, wallet.maxSendLightningSats)),
                    onchainSpendableSats: UInt64(wallet.spendableOnchainBalanceSats),
                    contacts: contactsManager.contacts.map(\.publicKey)
                )
            }
            // A quote for a replaced send, another contact or an edited amount is dropped.
            guard app.sendStateGeneration == generation, app.contactPaymentContext == context,
                  app.paykitSwapRoute == route, amountSats == quotedAmountSats
            else { return false }
            switch paykitRoute {
            case let .swap(quote):
                app.paykitSwapRoute = route.quoted(quote, contacts: contactsManager.contacts)
                return true
            case let .none(reason):
                PaymentNavigationHelper.tellContactNotOpened(.error, reason, in: app)
            case let .service(leg):
                Logger.error("Unexpected service route \(leg.service)", context: "SendAmountView")
                PaymentNavigationHelper.tellContactNotOpened(.error, t("common__error_body"), in: app)
            case .direct:
                // Savings now covers the payment, so it goes on-chain directly.
                app.paykitSwapRoute = nil
                selectFundingSource(.savings)
                PaymentNavigationHelper.tellContactNotOpened(.error, t("common__error_body"), in: app)
            }
        } catch is CancellationError {
            return false
        } catch {
            Logger.error("Failed to route Paykit payment through Pubky Swaps: \(error)", context: "SendAmountView")
            PaymentNavigationHelper.tellContactNotOpened(.error, error.localizedDescription, in: app)
        }
        return false
    }

    /// The Pubky Swaps route that pays an on-chain contact from Spending when Spark can't, or nil when no swap can.
    private func swapRouteFallback(_ context: ContactPaymentContext) -> PaykitSwapRoute? {
        guard let address = app.scannedOnchainInvoice?.address else { return nil }
        return PubkySwapsRouteService.route(
            for: context,
            address: address,
            onchainBalanceSats: UInt64(max(0, wallet.spendableOnchainBalanceSats)),
            lightningBalanceSats: UInt64(max(0, wallet.maxSendLightningSats))
        )
    }

    private func routePaykitPayment(
        _ route: PaykitRouteUi,
        request: PaykitIncomingRequest?,
        hasSwapFallback: Bool = false
    ) async -> PaykitRouteOutcome {
        let source: PaykitRouteService.Source = app.selectedWalletToPayFrom == .lightning ? .spending : .savings
        return await app.routeContactPayment(
            route,
            amountSats: amountSats,
            source: source,
            lightningSpendableSats: PaykitRouteService.lightningSpendableSats(source: source, maxSendLightningSats: wallet.maxSendLightningSats),
            onchainSpendableSats: source == .savings ? maxSendableAmount ?? UInt64(max(0, wallet.spendableOnchainBalanceSats)) : 0,
            request: request,
            hasSwapFallback: hasSwapFallback
        )
    }

    private func updateInputCap() {
        amountViewModel.maxAmountOverride = Self.amountInputCap(availableSats: inputCapSats, retainedRetrySats: retainedRetrySats)
    }

    private func loadRetainedRetrySats() async {
        guard let address = app.scannedOnchainInvoice?.address else {
            retainedRetrySats = nil
            return
        }
        let sats = await hwSend.retainedRetrySats(address: address)
        guard !Task.isCancelled else { return }
        retainedRetrySats = sats
    }

    private var fundingSourceMenu: some View {
        let sources: [SendFundingSource] = [.savings, .spending] + hwWalletManager.wallets.map {
            .hardware(walletId: $0.walletId)
        } + (settings.isUsdtEnabled || app.paykitUsesUsdt ? [.usdt] : [])
        return SendFundingSourceMenu(
            options: sources.map { source in
                var isConnected: Bool?
                var isQr = false
                if case let .hardware(walletId) = source, let wallet = hwWalletManager.wallets.first(where: { $0.walletId == walletId }) {
                    isConnected = wallet.isConnected
                    isQr = wallet.isQr
                }
                return SendFundingSourceOption(
                    source: source,
                    label: fundingSourceLabel(source),
                    icon: fundingSourceIcon(source),
                    color: fundingSourceColor(source),
                    balance: source == .usdt ? .usdt(usdt.balance) : .sats(fundingSourceBalance(source)),
                    isEnabled: fundingSources.contains(source),
                    isConnected: isConnected,
                    isQr: isQr
                )
            },
            selected: selectedFundingSource,
            isDisabled: hwSend.isFundingSourceLoading
        ) { source in
            showingFundingSources = false
            Self.pick(source, over: selectedFundingSource, app: app) {
                // Not once Continue took the amount on.
                if !continuing.isRunning, navigationPath.last == nil || navigationPath.last == .amount {
                    selectFundingSource(source)
                }
            }
        }
    }

    private func fundingSourceLabel(_ source: SendFundingSource) -> String {
        switch source {
        case .savings: t("wallet__savings__title")
        case .spending: t("wallet__spending__title")
        case .usdt: "USDT"
        case let .hardware(walletId):
            hwWalletManager.wallets.first { $0.walletId == walletId }?.name ?? hwWalletManager.vendor(walletId: walletId).modelName
        }
    }

    private func fundingSourceColor(_ source: SendFundingSource) -> Color {
        switch source {
        case .savings: .brandAccent
        case .spending: .purpleAccent
        case .usdt: .usdtAccent
        case .hardware: .blueAccent
        }
    }

    private func fundingSourceIcon(_ source: SendFundingSource) -> String {
        switch source {
        case .savings: "btc"
        case .spending: "ln"
        case .usdt: "tether-circle"
        case .hardware: "btc-circle-blue"
        }
    }

    private func fundingSourceBalance(_ source: SendFundingSource) -> UInt64 {
        switch source {
        case .savings: UInt64(wallet.spendableOnchainBalanceSats)
        case .spending: UInt64(wallet.maxSendLightningSats)
        case let .hardware(walletId): hwWalletManager.fundingBalance(walletId: walletId)
        case .usdt: 0
        }
    }

    /// The last pick counts, so the source already selected ends a switch that still waits.
    static func pick(_ source: SendFundingSource, over selected: SendFundingSource, app: AppViewModel, switchSource: @escaping () -> Void) {
        app.stopLeavingLightning()
        guard source != selected else { return }
        app.leaveLightning(switchSource)
    }

    private func selectFundingSource(_ source: SendFundingSource) {
        guard source != selectedFundingSource, fundingSources.contains(source) else { return }
        let target: PaykitAsset = source == .usdt ? .usdt : .btc
        let selectsFixedLightning = source == .spending &&
            ((app.scannedLightningInvoice?.amountSatoshis ?? 0) > 0 || app.lnurlPayData?.isFixedAmount == true)
        if app.contactPaymentContext?.incomingPaymentRequest != nil || (!selectsFixedLightning && app.paykitUsesUsdt != (source == .usdt)) {
            do {
                let converted: PaykitAmount
                if app.contactPaymentContext?.incomingPaymentRequest != nil {
                    let method = source == .usdt ? .usdt : app.paykitBitcoinMethod(for: source == .spending ? .lightning : .onchain)
                    guard let price = app.paykitDestination(for: method)?.price else { throw PaykitAmountError.rateUnavailable }
                    converted = price
                } else {
                    let value = app.paykitUsesUsdt ? try? parsePaykitAmountInput(asset: .usdt, value: usdtAmount) : PaykitAmount(
                        asset: .btc,
                        atomic: amountSats
                    )
                    converted = try amountConversion.converted(value, to: target, rate: currency.paykitRate, at: Date())
                }
                if target == .usdt {
                    usdtAmount = converted.atomic == 0 ? "" : converted.inputValue
                } else {
                    amountViewModel.updateFromSats(converted.atomic, currency: currency)
                }
            } catch { conversionError = t("wallet__payment_request_rate_unavailable"); return }
        }
        continuing.endQuote(app)
        conversionError = nil
        app.paykitUsesUsdt = source == .usdt
        switch source {
        case .usdt, .spending, .savings:
            hwSend.selectWallet(nil)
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
        }
        // Switching to Savings before the node runs swaps Amount for the sync screen, which drops this view's draft
        if let draft = Self.draftToKeep(amountSats: amountSats, usesUsdt: app.paykitUsesUsdt) {
            wallet.sendAmountSats = draft > 0 ? draft : nil
            wallet.sendAmountDraftGeneration = app.sendStateGeneration
        }
        Self.selectWallet(of: source, app: app, wallet: wallet)
        showSwitchedAmount()
        updateFixedLightningAmount()
    }

    /// A code can ask for another amount from another source, also when that was picked on Confirm.
    private func showSwitchedAmount() {
        guard let sats = app.takeSwitchedAmount(), sats != amountSats else { return }
        amountViewModel.updateFromSats(sats, currency: currency)
    }

    /// The typed bitcoin amount to keep across a funding-source switch, which can replace this view before Continue.
    static func draftToKeep(amountSats: UInt64, usesUsdt: Bool) -> UInt64? {
        usesUsdt ? nil : amountSats
    }

    /// Whether Amount restores the draft a funding switch saved: only within the send that saved it, so another
    /// recipient scanned after Back gets its own amount.
    static func keepsDraft(draftGeneration: UUID?, sendGeneration: UUID) -> Bool {
        draftGeneration == sendGeneration
    }

    /// Points the send at the wallet `source` pays from. A hardware wallet skips the router on Continue, so a Spark leg
    /// routed for Spending is dropped here, as Confirm's own switch does. The instant speed is left with Spending, and the
    /// rate that is missing then loads.
    static func selectWallet(of source: SendFundingSource, app: AppViewModel, wallet: WalletViewModel) {
        let paidInstantly = wallet.selectedSpeed == .instant
        switch source {
        case .usdt:
            break
        case .spending:
            app.payFromSpending(wallet)
        case .savings:
            app.payOnchain(from: wallet)
        case .hardware:
            app.paykitRoute = SendConfirmationView.route(app.paykitRoute, afterSelecting: source)
            app.payOnchain(from: wallet)
        }
        guard paidInstantly, wallet.selectedSpeed != .instant else { return }
        let generation = app.sendStateGeneration
        Task { await wallet.loadMissingFeeRate(isCurrentSend: { app.sendStateGeneration == generation }) }
    }

    private func updateFixedLightningAmount() {
        guard app.contactPaymentContext?.incomingPaymentRequest == nil, let amount = app.fixedLightningAmountSats else { return }
        amountViewModel.updateFromSats(amount, currency: currency)
        wallet.sendAmountSats = amount
    }

    private func updateRequestAmount() {
        guard app.contactPaymentContext?.incomingPaymentRequest != nil else { return }
        guard let price = app.paykitDestination?.price else {
            conversionError = t("wallet__payment_request_rate_unavailable")
            return
        }
        if app.paykitUsesUsdt {
            usdtAmount = price.inputValue
        } else {
            amountViewModel.updateFromSats(price.atomic, currency: currency)
        }
        conversionError = nil
    }

    private func showMaxExceededToast() {
        app.toast(
            type: .warning,
            title: t("wallet__send_amount_exceeded__title"),
            description: t("wallet__send_amount_exceeded__description"),
            visibilityTime: Toast.visibilityTimeShort,
            accessibilityIdentifier: "SendAmountExceededToast"
        )
    }

    static func recalculatesMaxAfterSync(hasSynced: Bool, isHardwarePayment: Bool, walletType: WalletType) -> Bool {
        hasSynced && !isHardwarePayment && walletType == .onchain
    }

    private func calculateMaxSendableAmount() async {
        // Make sure we have everything we need to calculate the max sendable amount
        guard hwSend.isActive || app.selectedWalletToPayFrom == .onchain else { return }

        if hwSend.isActive {
            await hwSend.refreshAvailable(
                manager: hwWalletManager,
                destinationAddress: app.scannedOnchainInvoice?.address ?? "",
                satsPerVByte: wallet.selectedFeeRateSatsPerVByte.map(UInt64.init)
            )
            return
        }

        guard let address = app.scannedOnchainInvoice?.address, let feeRate = wallet.selectedFeeRateSatsPerVByte else { return }

        // The sync observer starts a new estimate. Do not let an earlier one replace its answer.
        let synced = wallet.hasSyncedOnchainSinceStart
        func isCurrent() -> Bool {
            !hwSend.isActive && app.selectedWalletToPayFrom == .onchain && wallet.hasSyncedOnchainSinceStart == synced &&
                app.scannedOnchainInvoice?.address == address && wallet.selectedFeeRateSatsPerVByte == feeRate
        }
        do {
            let maxAmount = try await wallet.calculateMaxSendableAmount(
                address: address, satsPerVByte: feeRate, isCurrentSend: isCurrent
            )
            guard isCurrent() else { return }
            maxSendableAmount = maxAmount
            maximumIncludesFirstSync = synced
        } catch {
            guard isCurrent() else { return }
            Logger.error("Failed to calculate max sendable amount: \(error)")
            // Keep as nil on error - availableAmount will fall back to total balance
            maxSendableAmount = nil
            maximumIncludesFirstSync = false
        }
    }

    private func calculateRoutingFee() async {
        guard app.selectedWalletToPayFrom == .lightning, let bolt11 = app.scannedLightningInvoice?.bolt11 else { return }

        let buffer: UInt64 = 2 // TODO: find out why this is needed

        // Without usable outbound capacity (e.g. peer offline) there is nothing to estimate,
        // and subtracting the buffer below would underflow `UInt64`.
        let maxSendable = UInt64(clamping: wallet.maxSendLightningSats)
        guard maxSendable > buffer else {
            await MainActor.run {
                routingFee = 0
            }
            return
        }

        do {
            let fee = try await wallet.estimateRoutingFees(bolt11: bolt11, amountSats: maxSendable - buffer)
            await MainActor.run {
                routingFee = fee + buffer
            }
        } catch {
            Logger.error("Failed to calculate lightning routing fee: \(error)")
            await MainActor.run {
                routingFee = 0
            }
        }
    }
}

#Preview {
    VStack {}.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.gray6)
        .sheet(
            isPresented: .constant(true),
            content: {
                NavigationStack {
                    SendAmountView(
                        navigationPath: .constant([]),
                        hwSend: HwSendCoordinator(walletId: nil)
                    )
                    .environmentObject(AppViewModel())
                    .environmentObject(WalletViewModel())
                    .environmentObject(CurrencyViewModel())
                    .environmentObject(SettingsViewModel.shared)
                    .environment(HwWalletManager())
                }
                .presentationDetents([.height(UIScreen.screenHeight - 120)])
            }
        )
        .preferredColorScheme(.dark)
}
