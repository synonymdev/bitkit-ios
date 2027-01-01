import BitkitCore
import SwiftUI

enum SendFundingSource: Equatable {
    case spending
    case savings
    case usdt
    case hardware(walletId: String)
}

struct SendAmountView: View {
    @ObservedObject private var onchain = OnchainReadinessSource.shared
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests
    @Environment(UsdtWalletManager.self) private var usdt
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator

    @State private var amountViewModel: AmountInputViewModel
    @State private var savingsMaximum = SavingsMaximum()
    /// The amount Available filled in, so a recovered fee rate can tell a tap of Available from the same number typed
    @State private var availableTapSats: UInt64?
    @State private var routingFee: UInt64 = 0
    @State private var isContinuing = false
    @State private var usdtAmount = ""
    @State private var amountConversion = PaykitAmountEntryConversion()
    @State private var conversionError: String?
    @State private var showingFundingSources = false
    @State private var retainedRetrySats: UInt64?

    init(navigationPath: Binding<[SendRoute]>, hwSend: HwSendCoordinator, amountViewModel: AmountInputViewModel? = nil) {
        _navigationPath = navigationPath
        self.hwSend = hwSend
        _amountViewModel = State(initialValue: amountViewModel ?? AmountInputViewModel())
    }

    var amountSats: UInt64 {
        amountViewModel.amountSats
    }

    private var canEditAmount: Bool {
        app.contactPaymentContext?.incomingPaymentRequest == nil && app.fixedLightningAmountSats == nil
    }

    private var fundingSources: [SendFundingSource] {
        if let request = app.contactPaymentContext?.incomingPaymentRequest,
           PaykitUsdtPaymentService.shared.hasBinding(for: request.id)
        {
            return [.usdt]
        }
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
        if settings.isUsdtEnabled,
           app.contactPaymentContext?.endpoints.contains(where: { $0.methodId == .usdtArbitrum }) == true
        {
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
            guard savingsRefusal == nil else { return 0 }
            return savingsMaximum.available(balanceSats: UInt64(wallet.spendableOnchainBalanceSats))
        }
    }

    /// Why savings, when they are what pays, can send nothing now.
    private var savingsRefusal: String? {
        guard SendConfirmationView.spendsSavings(
            walletType: app.selectedWalletToPayFrom, isHardwarePayment: hwSend.isActive, usesUsdt: app.paykitUsesUsdt,
            isRouted: app.paykitSwapRoute != nil || app.paykitRoute?.serviceLeg != nil
        ) else { return nil }
        return onchain.current.sendRefusal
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
           !data.accepts(amountSats: amountSats)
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

    /// Off while a send of all savings has no price. A typed amount can still have one.
    private var isMaximumOn: Bool {
        hwSend.isActive || app.selectedWalletToPayFrom != .onchain || !savingsMaximum.hasFailed
    }

    enum AvailableTap: Equatable {
        case fill(UInt64)
        case askAgain
    }

    /// What a tap on the available amount does: it enters the maximum, or asks for it again while it has no price.
    static func availableTap(isMaximumOn: Bool, availableSats: UInt64) -> AvailableTap {
        isMaximumOn ? .fill(availableSats) : .askAgain
    }

    /// Determines if the current amount is a max amount send
    var isMaxAmountSend: Bool {
        guard app.selectedWalletToPayFrom == .onchain, app.contactPaymentContext?.incomingPaymentRequest == nil, isMaximumOn else { return false }
        return amountSats == availableAmount && amountSats > 0 &&
            !Self.isAskedAmount(amountSats, onchain: app.scannedOnchainInvoice, lightning: app.scannedLightningInvoice)
    }

    /// Whether a scanned invoice asks for exactly this amount. The payee needs it whole then, so it is never sent as
    /// "everything", which may pay less, also when it takes all coins.
    static func isAskedAmount(_ amountSats: UInt64, onchain: OnChainInvoice?, lightning: LightningInvoice?) -> Bool {
        amountSats > 0 && (onchain?.amountSatoshis == amountSats || lightning?.amountSatoshis == amountSats)
    }

    var body: some View {
        if app.paykitUsesUsdt, !settings.isUsdtEnabled {
            UsdtIntroContent(isEnablePrompt: true, onDecline: { dismiss() },
                             onEnable: { settings.usdtPreference = .enabled })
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
                            guard case let .fill(maximum) = Self.availableTap(
                                isMaximumOn: isMaximumOn, availableSats: availableAmount
                            ) else {
                                Task { await calculateMaxSendableAmount() }
                                return
                            }
                            amountConversion.reset()
                            amountViewModel.updateFromSats(maximum, currency: currency)
                            availableTapSats = app.selectedWalletToPayFrom == .onchain && !hwSend.isActive ? maximum : nil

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
                        disabled: isContinuing,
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

                if savingsRefusal != nil {
                    SavingsNotReadyNote()
                        .padding(.bottom, 12)
                }

                Divider()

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

                CustomButton(
                    title: t("common__continue"),
                    isDisabled: !isValidAmount || conversionError != nil || hwSend.isFundingSourceLoading,
                    isLoading: isContinuing,
                    titleKerning: app.paykitUsesUsdt ? 0 : 0.4,
                    titleLineHeight: app.paykitUsesUsdt ? 20 : nil
                ) {
                    await onContinue()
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
        .onChange(of: paymentRequests.pendingRequests) { updateRequestAmount() }
        .onChange(of: amountSats) { _, newValue in
            if newValue != availableTapSats {
                availableTapSats = nil
            }
        }
        .onChange(of: hwSend.isActive) { availableTapSats = nil }
        .onChange(of: app.selectedWalletToPayFrom) { _, newValue in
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
                savingsMaximum.calculated(nil)
            }
        }
        .onChange(of: savingsRefusal, initial: true) { _, refusal in
            // What was calculated before savings were ready did not count every coin
            if savingsMaximum.refusalChanged(isRefused: refusal != nil) {
                Task {
                    await loadMissingFeeRate()
                    await calculateMaxSendableAmount()
                }
            }
        }
        .onChange(of: hwSend.walletId) {
            Task {
                await calculateMaxSendableAmount()
            }
        }
        .task(id: app.selectedWalletToPayFrom) {
            // What is typed is refused above the maximum, so a sync that can still raise it is asked for
            guard app.selectedWalletToPayFrom == .onchain, !hwSend.isActive else { return }
            _ = await wallet.savings(atLeast: .max)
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
        guard !isContinuing else { return }
        isContinuing = true
        defer { isContinuing = false }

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
            if let request = app.contactPaymentContext?.incomingPaymentRequest {
                let terms = try request.payment(using: app.paykitPaymentMethod)
                guard terms.isValid(at: Date()) else { throw PaykitPaymentRequestError.requestExpired }
                let expected = terms.amount
                let entered = app.paykitUsesUsdt ? try parsePaykitAmountInput(asset: .usdt, value: usdtAmount) : PaykitAmount(
                    asset: .btc,
                    atomic: amountSats
                )
                guard expected == entered else { updateRequestAmount(); return }
                app.paykitPaymentTerms = terms
            }
            if app.contactPaymentContext != nil {
                app.paykitReviewedAmount = app.paykitUsesUsdt ? try parsePaykitAmountInput(asset: .usdt, value: usdtAmount) : PaykitAmount(
                    asset: .btc,
                    atomic: amountSats
                )
            }
            if app.paykitUsesUsdt {
                guard let recipient = app.contactPaymentContext?.endpoints.first(where: { $0.methodId == .usdtArbitrum })?.value else { return }
                let amount = try parsePaykitAmountInput(asset: .usdt, value: usdtAmount)
                navigationPath.append(.usdt(recipient: recipient, amount: amount.inputValue))
                return
            }
            wallet.sendAmountSats = amountSats
            wallet.isMaxAmountSend = isMaxAmountSend

            if hwSend.isActive {
                let hasIncomingRequest = app.contactPaymentContext?.incomingPaymentRequest != nil
                let retainedSignedTx: HwFundingSignedTx? = if let address = app.scannedOnchainInvoice?.address {
                    await hwSend.retainedSendStatus(address: address, sats: amountSats, hasIncomingRequest: hasIncomingRequest).retrySignedTx
                } else {
                    nil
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
                    satsPerVByte: UInt64(feeRate),
                    hasIncomingRequest: hasIncomingRequest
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
                let outcome = await routePaykitPayment(route, request: context.incomingPaymentRequest, hasSwapFallback: swapFallback != nil)
                // An amount edited while the router answered no longer matches the saved send amount, so the answer is
                // dropped and the next Continue routes the new amount.
                guard amountSats == routedAmountSats else { return }
                switch outcome {
                case .leg:
                    app.paykitSwapRoute = nil
                    navigationPath.append(.confirm)
                    return
                case .refused, .stale:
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
                try await wallet.setUtxoSelection(
                    coinSelectionAlgorythm: settings.coinSelectionAlgorithm, payment: app.newOnchainPayment
                )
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
            app.toast(type: .error, title: "Send Error", description: error.localizedDescription)
        }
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
            let paykitRoute = try await PubkySwapsRouteService.quote(
                amountSats: quotedAmountSats,
                endpoint: route.endpoint,
                lightningSpendableSats: UInt64(max(0, wallet.maxSendLightningSats)),
                onchainSpendableSats: UInt64(wallet.spendableOnchainBalanceSats),
                contacts: contactsManager.contacts.map(\.publicKey)
            )
            // A quote for a replaced send, another contact or an edited amount is dropped.
            guard app.sendStateGeneration == generation, app.contactPaymentContext == context,
                  app.paykitSwapRoute == route, amountSats == quotedAmountSats
            else { return false }
            switch paykitRoute {
            case let .swap(quote):
                var quoted = route
                quoted.quote = quote
                quoted.providerName = contactsManager.contacts
                    .first { PubkyPublicKeyFormat.matches($0.publicKey, quote.providerPubky) }?.displayName
                app.paykitSwapRoute = quoted
                return true
            case let .none(reason):
                app.toast(type: .error, title: t("slashtags__error_pay_title"), description: reason)
            case let .service(leg):
                Logger.error("Unexpected service route \(leg.service)", context: "SendAmountView")
                app.toast(type: .error, title: t("slashtags__error_pay_title"), description: t("common__error_body"))
            case .direct:
                // Savings now covers the payment, so it goes on-chain directly.
                app.paykitSwapRoute = nil
                selectFundingSource(.savings)
                app.toast(type: .error, title: t("slashtags__error_pay_title"), description: t("common__error_body"))
            }
        } catch {
            Logger.error("Failed to route Paykit payment through Pubky Swaps: \(error)", context: "SendAmountView")
            app.toast(type: .error, title: t("slashtags__error_pay_title"), description: error.localizedDescription)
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
        request: PaykitPaymentRequest?,
        hasSwapFallback: Bool = false
    ) async -> PaykitRouteOutcome {
        let source: PaykitRouteService.Source = app.selectedWalletToPayFrom == .lightning ? .spending : .savings
        return await app.routeContactPayment(
            route,
            amountSats: amountSats,
            source: source,
            lightningSpendableSats: PaykitRouteService.lightningSpendableSats(source: source, maxSendLightningSats: wallet.maxSendLightningSats),
            onchainSpendableSats: source == .savings
                ? savingsMaximum.available(balanceSats: UInt64(max(0, wallet.spendableOnchainBalanceSats))) : 0,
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
        let sats = await hwSend.retainedRetrySats(
            address: address,
            hasIncomingRequest: app.contactPaymentContext?.incomingPaymentRequest != nil
        )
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
            selectFundingSource(source)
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

    private func selectFundingSource(_ source: SendFundingSource) {
        guard source != selectedFundingSource, fundingSources.contains(source) else { return }
        let target: PaykitAsset = source == .usdt ? .usdt : .btc
        let selectsFixedLightning = source == .spending &&
            ((app.scannedLightningInvoice?.amountSatoshis ?? 0) > 0 || app.lnurlPayData?.isFixedAmount == true)
        if app.contactPaymentContext?.incomingPaymentRequest != nil || (!selectsFixedLightning && app.paykitUsesUsdt != (source == .usdt)) {
            do {
                let value = app.contactPaymentContext?.incomingPaymentRequest?.amount ??
                    (app.paykitUsesUsdt ? (try? parsePaykitAmountInput(asset: .usdt, value: usdtAmount)) : PaykitAmount(
                        asset: .btc,
                        atomic: amountSats
                    ))
                let converted = try app.contactPaymentContext?.incomingPaymentRequest?
                    .payment(using: source == .usdt ? .usdtArbitrum : app.paykitBitcoinMethod(for: source == .spending ? .lightning : .onchain))
                    .amount ?? amountConversion.converted(value, to: target, rate: currency.paykitRate, at: Date())
                if target == .usdt {
                    usdtAmount = converted.atomic == 0 ? "" : converted.inputValue
                } else {
                    amountViewModel.updateFromSats(converted.atomic, currency: currency)
                }
            } catch { conversionError = t("wallet__payment_request_rate_unavailable"); return }
        }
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
        Self.selectWallet(of: source, app: app)
        updateFixedLightningAmount()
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
    /// routed for Spending is dropped here, as Confirm's own switch does.
    static func selectWallet(of source: SendFundingSource, app: AppViewModel) {
        switch source {
        case .usdt:
            break
        case .spending:
            app.selectedWalletToPayFrom = .lightning
        case .savings:
            app.selectedWalletToPayFrom = .onchain
        case .hardware:
            app.paykitRoute = SendConfirmationView.route(app.paykitRoute, afterSelecting: source)
            app.selectedWalletToPayFrom = .onchain
        }
    }

    private func updateFixedLightningAmount() {
        guard app.contactPaymentContext?.incomingPaymentRequest == nil, let amount = app.fixedLightningAmountSats else { return }
        amountViewModel.updateFromSats(amount, currency: currency)
        wallet.sendAmountSats = amount
    }

    private func updateRequestAmount() {
        guard let original = app.contactPaymentContext?.incomingPaymentRequest else { return }
        let request = paymentRequests.pendingRequests.first { $0.id == original.id } ?? original
        if request != original {
            app.contactPaymentContext?.incomingPaymentRequest = request
        }
        do {
            let terms = try request.payment(using: app.paykitPaymentMethod)
            guard terms.isValid(at: Date()) else { throw PaykitPaymentRequestError.requestExpired }
            let converted = terms.amount
            if app.paykitUsesUsdt {
                usdtAmount = converted.inputValue
            } else {
                amountViewModel.updateFromSats(converted.atomic, currency: currency)
            }
            conversionError = nil
        } catch { conversionError = t("wallet__payment_request_rate_unavailable") }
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

    /// The maximum needs a rate, and only Continue asks for one that could not be loaded, which is off at a maximum of 0.
    private func loadMissingFeeRate() async {
        guard !hwSend.isActive, app.selectedWalletToPayFrom == .onchain, wallet.selectedFeeRateSatsPerVByte == nil else { return }
        let generation = app.sendStateGeneration
        let speed = wallet.selectedSpeed
        let isCurrentSend = { app.sendStateGeneration == generation && wallet.selectedSpeed == speed }
        do {
            try await wallet.loadFeeRateWithRetry(speed: speed, isCurrentSend: isCurrentSend)
        } catch {
            Logger.warn("No fee rate for the maximum: \(error)", context: "SendAmountView")
        }
        if isCurrentSend(), wallet.selectedFeeRateSatsPerVByte == nil {
            savingsMaximum.rateIsMissing()
        }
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

        do {
            let maxAmount = try await wallet.calculateMaxSendableAmount(
                address: address,
                satsPerVByte: feeRate
            )

            await MainActor.run {
                savingsMaximum.calculated(maxAmount)
            }
        } catch {
            Logger.error("Failed to calculate max sendable amount: \(error)")
            guard !(error is CancellationError) else { return }
            await MainActor.run {
                savingsMaximum.failed()
            }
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

/// The most that savings can send after the fee.
struct SavingsMaximum: Equatable {
    private(set) var sats: UInt64?
    private(set) var isRefused = false
    /// Savings were refused while the screen was open, and nothing was calculated since.
    private(set) var isOutdated = false
    /// A send of everything has no price, as with too many coins for one transaction.
    private(set) var hasFailed = false

    /// Answers whether it has to be calculated again: savings are ready, and it is not known what they can send.
    mutating func refusalChanged(isRefused: Bool) -> Bool {
        self.isRefused = isRefused
        guard isRefused else { return isOutdated }
        sats = nil
        hasFailed = false
        isOutdated = true
        return false
    }

    /// `nil` when it is not known any more.
    mutating func calculated(_ sats: UInt64?) {
        // It began before savings were ready, or before they stopped being so
        guard !isRefused else { return }
        self.sats = sats
        hasFailed = false
        if sats != nil {
            isOutdated = false
        }
    }

    /// The balance stands in then, also after a refusal: a smaller amount can still have a price, which decides.
    mutating func failed() {
        guard !isRefused else { return }
        sats = nil
        hasFailed = true
        isOutdated = false
    }

    /// Without a rate nothing can be calculated. The balance stands in then, and Continue loads the rate, as on a screen
    /// that was never refused.
    mutating func rateIsMissing() {
        guard !isRefused else { return }
        isOutdated = false
    }

    /// The whole balance stands in for a maximum that is not known yet, but not after a refusal: the user has been
    /// waiting for this number and would get it without the fee.
    func available(balanceSats: UInt64) -> UInt64 {
        if isRefused || isOutdated {
            return 0
        }
        return sats ?? balanceSats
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
