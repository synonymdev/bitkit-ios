import SwiftUI

struct SendEnterManuallyView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var scanner: ScannerManager
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator
    /// Called when a Continue the payer left is dropped, so its sync bookkeeping does not outlive it.
    var onAbandonedContinue: () -> Void = {}
    @FocusState private var isTextEditorFocused: Bool
    /// This visit to the screen. Back and Enter Manually again make a new one, though the path looks the same.
    @State private var visit = Visit()

    final class Visit {
        var isShowing = true
        /// The newest Continue while it runs, as it ends the look-up of the one before.
        private var continuing: (recipient: String, id: UUID)?

        /// Runs `work` unless the newest Continue is the same recipient's and still runs. Another recipient continues at once.
        @MainActor
        func continueOnce(_ recipient: String, _ work: () async -> Void) async {
            guard continuing?.recipient != recipient else { return }
            let id = UUID()
            continuing = (recipient, id)
            await work()
            if continuing?.id == id {
                continuing = nil
            }
        }
    }

    private var manualEntryBinding: Binding<String> {
        Binding(
            get: { app.manualEntryInput },
            set: { newValue in
                app.manualEntryInput = newValue
                validateInput(newValue)
            }
        )
    }

    private func validateInput(_ input: String) {
        app.validateManualEntryInput(
            input,
            savingsBalanceSats: AppViewModel.manualEntrySavingsSats(
                storedSats: wallet.spendableOnchainBalanceSats,
                hardwareSats: Int(clamping: hwWalletManager.maximumFundingBalanceSats),
                hasSyncedSavings: wallet.hasSyncedOnchainSinceStart,
                isHardwareSend: hwSend.isActive
            ),
            spendingBalanceSats: wallet.maxSendLightningSats,
            scope: hwSend.isActive ? .onchainPayments : .unrestricted
        )
    }

    private var isUsdtInput: Bool {
        guard !hwSend.isActive, settings.isUsdtEnabled else { return false }
        let input = app.manualEntryInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return input.hasPrefix("0x") || input.hasPrefix("ethereum:")
    }

    var body: some View {
        VStack {
            SheetHeader(title: t(isUsdtInput ? "usdt__send_title" : "wallet__send_bitcoin"), showBackButton: true)

            CaptionMText(t("wallet__send_to"))
                .frame(maxWidth: .infinity, alignment: .leading)

            PaymentAddressInput(
                text: manualEntryBinding,
                isFocused: $isTextEditorFocused,
                placeholder: t("wallet__send_address_placeholder"),
                testIdentifier: "RecipientInput"
            )

            Spacer(minLength: 16)

            CustomButton(title: "Continue", isDisabled: !app.isManualEntryInputValid) {
                await visit.continueOnce(typedRecipient) { await handleContinue() }
            }
            .buttonBottomPadding(isFocused: isTextEditorFocused)
            .accessibilityIdentifier("AddressContinue")
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            visit.isShowing = true
            isTextEditorFocused = true
            if !app.manualEntryInput.isEmpty {
                validateInput(app.manualEntryInput)
            }
        }
        .onChange(of: wallet.maxSendLightningSats) {
            // A rising Spending limit, such as Spark becoming ready during startup, can make the typed invoice payable
            if !app.manualEntryInput.isEmpty {
                validateInput(app.manualEntryInput)
            }
        }
        .onChange(of: wallet.hasSyncedOnchainSinceStart) {
            // Savings are checked from the first on-chain sync on
            if !app.manualEntryInput.isEmpty {
                validateInput(app.manualEntryInput)
            }
        }
        .onDisappear {
            visit.isShowing = false
            app.invalidateManualEntryValidation()
        }
    }

    /// Runs once the abandoned Continue's own lookup has ended, so the reload never overlaps it. It covers a lookup that
    /// failed before the payer left during decoding as well as one that failed after.
    private func abandonContinue(isSameSend: @escaping () -> Bool) {
        onAbandonedContinue()
        reloadClearedFeeRate(isSameSend: isSameSend)
    }

    /// Continue cleared the sheet's fee rate before its lookup. Abandoned, the lookup still fills that rate at the
    /// default speed, so a recipient pasted meanwhile shares it instead of starting a second lookup behind Core's lock.
    static func abandonedLookupFillsRate(feeRate: UInt32?, selectedSpeed: TransactionSpeed, defaultSpeed: TransactionSpeed) -> Bool {
        feeRate == nil && selectedSpeed == defaultSpeed
    }

    /// Continue's own look-up of the default rate. One that fails while the Continue still runs is loaded again behind it,
    /// which marks a rate that cannot be read, as a hardware wallet's Confirm asks for none itself. An abandoned one fills
    /// the rate of its own send only, as the next send loads its own.
    @MainActor
    static func loadContinueFeeRate(
        _ wallet: WalletViewModel,
        speed: TransactionSpeed,
        isCurrentContinue: () -> Bool,
        isSameSend: () -> Bool,
        loadAgain: () -> Void
    ) async {
        do {
            try await wallet.setFeeRate(speed: speed) {
                isCurrentContinue() || (isSameSend() && abandonedLookupFillsRate(
                    feeRate: wallet.selectedFeeRateSatsPerVByte,
                    selectedSpeed: wallet.selectedSpeed,
                    defaultSpeed: speed
                ))
            }
        } catch {
            Logger.error("Failed to set default fee rate: \(error)")
            if isCurrentContinue() {
                loadAgain()
            }
        }
    }

    /// Loads a rate a Continue cleared and left missing: its abandoned lookup failed, or it did not wait for one.
    private func reloadClearedFeeRate(isSameSend: @escaping () -> Bool) {
        Task { await wallet.loadMissingFeeRate(isCurrentSend: isSameSend) }
    }

    /// A Continue routes only into the visit it started from, still showing with the path it saw, and only while the
    /// recipient it was tapped with is still the typed one.
    static func continueOwnsVisit(
        isShowing: Bool, pathAtContinue: [SendRoute], path: [SendRoute], continuedRecipient: String, recipient: String
    ) -> Bool {
        isShowing && path == pathAtContinue && recipient == continuedRecipient
    }

    private var typedRecipient: String {
        app.normalizeManualEntry(app.manualEntryInput).removingLightningSchemes()
    }

    func handleContinue() async {
        let uri = typedRecipient

        guard !uri.isEmpty, app.isManualEntryInputValid else { return }
        let presentationID = sheets.activeSheetConfiguration?.presentationID

        if !hwSend.isActive, let route = resolvePubkyRoute(
            input: uri,
            ownPublicKey: pubkyProfile.publicKey,
            contacts: contactsManager.contacts
        ) {
            sheets.hideSheetIfActive(.send, reason: "Manual pubky entry routed to contacts")
            navigation.navigate(route)
            return
        }

        if uri.lowercased().hasPrefix("ethereum:") || uri.lowercased().hasPrefix("0x") {
            await scanner.handleSendScan(uri, scope: hwSend.isActive ? .onchainPayments : .unrestricted) { route in
                if let route {
                    navigationPath.append(route)
                }
            }
            return
        }

        // A lookup (LNURL, Lightning address) can outlast a PIN lock; its result must not route, or choose QuickPay,
        // after the unlock.
        let isBeforeLock = app.lockCheck()
        // Back or another recipient while the lookup runs abandons it, so its target must not open
        let pathAtContinue = navigationPath
        let visit = visit
        // A recipient pasted or scanned after Back owns the send; the abandoned Continue must not write its fee or target
        let ownsVisit = { Self.continueOwnsVisit(
            isShowing: visit.isShowing,
            pathAtContinue: pathAtContinue,
            path: navigationPath,
            continuedRecipient: uri,
            recipient: typedRecipient
        ) }
        let isCurrentContinue = { isBeforeLock() && ownsVisit() }
        let defaultSpeed = settings.defaultTransactionSpeed
        wallet.resetSendState(speed: defaultSpeed)
        // The next reset of the send or pick of a speed ends this choice, and with it the reloads of this Continue
        let choice = wallet.beginFeeRateChoice(defaultSpeed)
        // The default is not the payer's pick, so there is nothing to take back
        wallet.keepFeeRateChoice(choice, speed: defaultSpeed)
        let isSameSend = {
            sheets.activeSheetConfiguration?.presentationID == presentationID && wallet.isCurrentFeeRateChoice(choice, speed: defaultSpeed)
        }
        do {
            // Nothing an input only Lightning can pay opens needs the on-chain fee rate, so that loads behind its decode
            if ScannedPaymentRequest.isPaidByLightningOnly(uri) {
                reloadClearedFeeRate(isSameSend: isSameSend)
            } else {
                await Self.loadContinueFeeRate(
                    wallet, speed: defaultSpeed, isCurrentContinue: isCurrentContinue, isSameSend: isSameSend
                ) {
                    reloadClearedFeeRate(isSameSend: isSameSend)
                }
            }

            guard sheets.activeSheetConfiguration?.presentationID == presentationID, isBeforeLock() else { return }
            guard ownsVisit() else {
                abandonContinue(isSameSend: isSameSend)
                return
            }
            try await app.handleScannedData(
                uri,
                scope: hwSend.isActive ? .onchainPayments : .unrestricted,
                alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
                // Manual entry admits a request before the first sync, so its Savings refusal waits for that sync too
                hasSyncedSavings: hwSend.isActive || wallet.hasSyncedOnchainSinceStart,
                sendPresentationID: presentationID,
                isCurrentScan: isCurrentContinue
            )

            guard isBeforeLock() else { return }
            guard ownsVisit() else {
                abandonContinue(isSameSend: isSameSend)
                return
            }
            if let route = PaymentNavigationHelper.appropriateSendRoute(
                app: app,
                currency: currency,
                settings: settings
            ) {
                navigationPath.append(route)
            }
        } catch {
            Logger.error(error, context: "Failed to read data from clipboard")
            // A lookup from before a lock that fails after the unlock is dropped without a toast.
            guard isBeforeLock() else { return }
            guard ownsVisit() else {
                abandonContinue(isSameSend: isSameSend)
                return
            }
            app.toast(error)
        }
    }
}

#Preview {
    SendEnterManuallyView(navigationPath: .constant([]), hwSend: HwSendCoordinator())
        .environmentObject(AppViewModel())
        .environmentObject(WalletViewModel())
        .environmentObject(CurrencyViewModel())
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(ContactsManager())
        .environmentObject(NavigationViewModel())
        .environmentObject(PubkyProfileManager())
        .environmentObject(SheetViewModel())
        .environmentObject(ScannerManager())
        .environment(HwWalletManager())
        .preferredColorScheme(.dark)
}
