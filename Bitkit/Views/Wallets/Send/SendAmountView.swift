import BitkitCore
import SwiftUI

enum SendFundingSource: Equatable {
    case spending
    case savings
    case usdt
    case hardware(walletId: String)
}

struct SendAmountView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(UsdtWalletManager.self) private var usdt
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator

    @State private var amountViewModel: AmountInputViewModel
    @State private var maxSendableAmount: UInt64?
    /// The amount Available filled in, so a recovered fee rate can tell a tap of Available from the same number typed
    @State private var availableTapSats: UInt64?
    @State private var routingFee: UInt64 = 0
    @State private var isContinuing = false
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
        app.fixedLightningAmountSats == nil
    }

    private var fundingSources: [SendFundingSource] {
        var sources: [SendFundingSource] = []
        if app.scannedLightningInvoice != nil || app.lnurlPayData != nil {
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
        return sources
    }

    private var selectedFundingSource: SendFundingSource {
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
        let minAmount = app.selectedWalletToPayFrom == .lightning ? 1 : Env.dustLimit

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

    /// Determines if the current amount is a max amount send
    var isMaxAmountSend: Bool {
        guard app.selectedWalletToPayFrom == .onchain else { return false }
        return amountSats == availableAmount && amountSats > 0
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(
                title: t("wallet__send_amount"),
                showBackButton: true,
                topPadding: 32,
                bottomPadding: 24
            )

            VStack(alignment: .leading, spacing: 0) {
                NumberPadTextField(viewModel: amountViewModel, testIdentifier: "SendNumberField")
                    .onTapGesture { amountViewModel.togglePrimaryDisplay(currency: currency) }

                Spacer()

                // Available balance section
                HStack(alignment: .bottom) {
                    AvailableAmount(
                        label: t("wallet__send_available"),
                        amount: Int(availableAmount),
                        testIdentifier: "AvailableAmount"
                    )
                    .onTapGesture {
                        guard canEditAmount else { return }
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
                    Spacer()

                    NumberPadActionButton(
                        text: selectedSourceLabel,
                        trailingImageName: canSwitchFundingSource ? "chevron-down" : nil,
                        titleKerning: 0.8,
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
                .padding(.bottom, 12)

                Divider()

                NumberPad(
                    type: amountViewModel.getNumberPadType(currency: currency),
                    errorKey: amountViewModel.errorKey,
                    isDisabled: !canEditAmount
                ) { key in
                    amountViewModel.handleNumberPadInput(key, currency: currency)
                }

                CustomButton(
                    title: t("common__continue"),
                    isDisabled: !isValidAmount || hwSend.isFundingSourceLoading,
                    isLoading: isContinuing,
                    titleKerning: 0.4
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
        .sheetBackground()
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
            } else {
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
                maxSendableAmount = nil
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
        .onChange(of: availableAmount, initial: true) { updateInputCap() }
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
            wallet.sendAmountSats = amountSats
            wallet.isMaxAmountSend = isMaxAmountSend

            if hwSend.isActive {
                let retainedSignedTx: HwFundingSignedTx? = if let address = app.scannedOnchainInvoice?.address {
                    await hwSend.retainedSendStatus(address: address, sats: amountSats).retrySignedTx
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
                    satsPerVByte: UInt64(feeRate)
                ) != nil else { return }
                navigationPath.append(.confirm)
                return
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

                navigationPath.append(app.lnurlPayData != nil && app.scannedLightningInvoice == nil ? .lnurlPayConfirm : .confirm)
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

    private func updateInputCap() {
        amountViewModel.maxAmountOverride = Self.amountInputCap(availableSats: availableAmount, retainedRetrySats: retainedRetrySats)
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
        } + (settings.isUsdtEnabled ? [.usdt] : [])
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
        wallet.sendAmountSats = amountSats > 0 ? amountSats : nil
        wallet.sendAmountDraftGeneration = app.sendStateGeneration
        Self.selectWallet(of: source, app: app)
        updateFixedLightningAmount()
    }

    /// Whether Amount restores the draft a funding switch saved: only within the send that saved it, so another
    /// recipient scanned after Back gets its own amount.
    static func keepsDraft(draftGeneration: UUID?, sendGeneration: UUID) -> Bool {
        draftGeneration == sendGeneration
    }

    /// Points the send at the wallet `source` pays from.
    static func selectWallet(of source: SendFundingSource, app: AppViewModel) {
        switch source {
        case .usdt:
            break
        case .spending:
            app.selectedWalletToPayFrom = .lightning
        case .savings:
            app.selectedWalletToPayFrom = .onchain
        case .hardware:
            app.selectedWalletToPayFrom = .onchain
        }
    }

    private func updateFixedLightningAmount() {
        guard let amount = app.fixedLightningAmountSats else { return }
        amountViewModel.updateFromSats(amount, currency: currency)
        wallet.sendAmountSats = amount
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

        do {
            let maxAmount = try await wallet.calculateMaxSendableAmount(
                address: address,
                satsPerVByte: feeRate
            )

            await MainActor.run {
                maxSendableAmount = maxAmount
            }
        } catch {
            Logger.error("Failed to calculate max sendable amount: \(error)")
            await MainActor.run {
                // Keep as nil on error - availableAmount will fall back to total balance
                maxSendableAmount = nil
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
