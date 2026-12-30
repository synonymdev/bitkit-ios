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
        /// Grows with each Continue and each time the screen goes away.
        private var number = 0
        /// The number of the Continue that has not ended yet.
        private var runningNumber: Int?

        /// The number of a new Continue; nil while the current one still runs, as a second tap finds it.
        func beginContinue() -> Int? {
            guard runningNumber != number else { return nil }
            number += 1
            runningNumber = number
            return number
        }

        func endContinue(_ ended: Int) {
            if runningNumber == ended {
                runningNumber = nil
            }
        }

        func leave() {
            isShowing = false
            number += 1
        }

        /// Whether nothing came after the Continue: no other one, and the screen stayed. Its fee lookup can outlast it.
        func isCurrent(_ asked: Int) -> Bool {
            asked == number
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
                await handleContinue()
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
            visit.leave()
            app.endManualContinue()
            app.invalidateManualEntryValidation()
        }
    }

    /// Continue cleared the sheet's fee rate before its lookup. Abandoned, the lookup still fills that rate at the
    /// default speed, so a recipient pasted meanwhile shares it instead of starting a second lookup behind Core's lock.
    static func abandonedLookupFillsRate(feeRate: UInt32?, selectedSpeed: TransactionSpeed, defaultSpeed: TransactionSpeed) -> Bool {
        feeRate == nil && selectedSpeed == defaultSpeed
    }

    /// An abandoned lookup that failed leaves the rate missing. It is loaded once more at the default speed, unless the
    /// payer has picked another or the send has loaded its own.
    private func reloadClearedFeeRate() {
        guard wallet.selectedFeeRateSatsPerVByte == nil else { return }
        let speed = settings.defaultTransactionSpeed
        Task {
            guard wallet.selectedFeeRateSatsPerVByte == nil else { return }
            // Only a missing rate is filled, so a slower reload never replaces a rate the new send already loaded. A rate
            // loaded meanwhile cancels the reload, so its failure shows Try Again only while the send still needs one.
            try? await wallet.loadFeeRateWithRetry(speed: speed, fetch: {
                try await wallet.setFeeRate(speed: $0) { wallet.selectedSpeed == speed && wallet.selectedFeeRateSatsPerVByte == nil }
            })
        }
    }

    /// A Continue routes only into the visit it started from, still showing with the path it saw.
    static func continueOwnsVisit(isShowing: Bool, pathAtContinue: [SendRoute], path: [SendRoute]) -> Bool {
        isShowing && path == pathAtContinue
    }

    /// Decodes a Continue's input at once, its fee rate loading beside it. `waitsForFeeRate`, told whether the input was
    /// decoded, says whether what follows needs that load to have ended.
    @MainActor
    static func decodeBesideFeeRate(
        loadFeeRate: @escaping @MainActor () async -> Void,
        decode: () async throws -> Void,
        waitsForFeeRate: (_ isDecoded: Bool) -> Bool
    ) async throws {
        let load = Task { await loadFeeRate() }
        var failure: Error?
        do {
            try await decode()
        } catch {
            failure = error
        }
        if waitsForFeeRate(failure == nil) {
            await load.value
        }
        if let failure {
            throw failure
        }
    }

    /// Runs a Continue from its decode to the screen it opens, its fee rate loading beside it. Until it ends, a node start or
    /// first sync is noted for it, also once it is decoded. A Continue the payer left is abandoned, and drops that note only while
    /// no newer one has started, whose note it would be by then.
    @MainActor
    static func runContinue(
        app: AppViewModel,
        loadFeeRate: @escaping @MainActor () async -> Void,
        decode: () async throws -> Void,
        waitsForFeeRate: (_ isDecoded: Bool) -> Bool,
        isSameSend: () -> Bool,
        ownsVisit: () -> Bool,
        dropNote: () -> Void,
        abandon: () -> Void,
        open: () -> Void
    ) async {
        let number = app.beginManualContinue()
        defer { app.endManualContinue(number) }
        var failure: Error?
        do {
            try await decodeBesideFeeRate(loadFeeRate: loadFeeRate, decode: decode, waitsForFeeRate: waitsForFeeRate)
        } catch {
            Logger.error(error, context: "Failed to read data from clipboard")
            failure = error
        }
        // A lookup from before a lock, or for a sheet since replaced, is dropped without a toast
        guard isSameSend() else { return }
        guard ownsVisit() else {
            if app.isNewestManualContinue(number) {
                dropNote()
            }
            abandon()
            return
        }
        if let failure {
            app.toast(failure)
        } else {
            open()
        }
    }

    func handleContinue() async {
        let uri = app.normalizeManualEntry(app.manualEntryInput).removingLightningSchemes()

        guard !uri.isEmpty, app.isManualEntryInputValid else { return }
        let visit = visit
        // The button stays tappable while a Continue runs
        guard let number = visit.beginContinue() else { return }
        defer { visit.endContinue(number) }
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
        // Back while the lookup runs abandons it, so its target must not open on top of the step the payer went to
        let pathAtContinue = navigationPath
        // A link or request that replaced the Send sheet owns the send, also before this screen is gone
        let isSameSheet = { sheets.activeSheetConfiguration?.presentationID == presentationID }
        // A recipient pasted or scanned after Back owns the send; the abandoned Continue must not write its fee or target
        let ownsVisit = {
            visit.isCurrent(number) && Self.continueOwnsVisit(isShowing: visit.isShowing, pathAtContinue: pathAtContinue, path: navigationPath)
        }
        let isCurrentContinue = { isBeforeLock() && isSameSheet() && ownsVisit() }
        wallet.resetSendState(speed: settings.defaultTransactionSpeed)

        let defaultSpeed = settings.defaultTransactionSpeed
        await Self.runContinue(
            app: app,
            loadFeeRate: {
                do {
                    try await wallet.setFeeRate(speed: defaultSpeed) {
                        isCurrentContinue() || Self.abandonedLookupFillsRate(
                            feeRate: wallet.selectedFeeRateSatsPerVByte,
                            selectedSpeed: wallet.selectedSpeed,
                            defaultSpeed: defaultSpeed
                        )
                    }
                } catch {
                    Logger.error("Failed to set default fee rate: \(error)")
                }
            },
            decode: {
                try await app.handleScannedData(
                    uri,
                    scope: hwSend.isActive ? .onchainPayments : .unrestricted,
                    alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
                    // Manual entry admits a request before the first sync, so its Savings refusal waits for that sync too
                    hasSyncedSavings: hwSend.isActive || wallet.hasSyncedOnchainSinceStart,
                    sendPresentationID: presentationID,
                    isCurrentScan: isCurrentContinue
                )
            },
            // Spending needs no fee rate. An abandoned Continue waits, so that its reload never overlaps this lookup.
            waitsForFeeRate: { isDecoded in
                !isCurrentContinue() || (isDecoded && (hwSend.isActive || app.selectedWalletToPayFrom != .lightning))
            },
            isSameSend: { isBeforeLock() && isSameSheet() },
            ownsVisit: { ownsVisit() },
            dropNote: { onAbandonedContinue() },
            abandon: { reloadClearedFeeRate() },
            open: {
                if let route = PaymentNavigationHelper.appropriateSendRoute(
                    app: app,
                    currency: currency,
                    settings: settings
                ) {
                    navigationPath.append(route)
                }
            }
        )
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
