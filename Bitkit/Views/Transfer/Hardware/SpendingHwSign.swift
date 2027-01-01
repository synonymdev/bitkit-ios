import SwiftUI

/// Sign a transfer to spending on the paired hardware wallet: the device pays the Spark deposit address, then the
/// setting-up screen claims the deposit at the chosen speed.
struct SpendingHwSign: View {
    let walletId: String

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(SparkTransferFlow.self) private var flow

    @State private var signingTask: Task<Void, Never>?
    @State private var passphraseTask: Task<Void, Never>?
    @State private var hasSignedOnThisScreen = false
    @State private var newSignatureQuote: SparkTransferQuote?
    /// A reopened transfer whose retained bytes go out again on Retry, priced at their original fee.
    @State private var isRetainedRetry = false
    @StateObject private var earlierTransfer = EarlierTransferFlow()

    private var hwSend: HwSendCoordinator {
        flow.hwSend
    }

    private struct QuoteInputs: Equatable {
        let amountSats: UInt64
        let speed: SparkTransferSpeed
    }

    enum SigningStep: Equatable {
        case sign
        case confirmNewSignature
    }

    /// A blocking retained send needs the user's consent before the device signs anew. A Retry on this screen rebroadcasts the
    /// bytes it already sent, so it never asks: consenting there would sign a second payment.
    static func signingStep(retainedStatus: HwRetainedSendStatus, isRetryOnThisScreen: Bool) -> SigningStep {
        guard !isRetryOnThisScreen, retainedStatus == .blocking else { return .sign }
        return .confirmNewSignature
    }

    /// The quote a Retry of a retained transfer shows and rebroadcasts: the fee its signed bytes fixed, which today's fee can't
    /// change or make unfundable. Nil when the retained fee rate can't be shown, which prices the transfer anew.
    static func retainedRetryQuote(
        address: String,
        depositSats: UInt64,
        signedTx: HwFundingSignedTx,
        claimFees: SparkClaimFees
    ) -> SparkTransferQuote? {
        guard let satsPerVbyte = SendConfirmationView.confirmationFeeRate(retained: signedTx, selected: nil) else { return nil }
        return SparkTransferQuote(
            address: address,
            satsPerVbyte: satsPerVbyte,
            networkFeeSats: signedTx.miningFeeSats,
            depositSats: depositSats,
            claimFees: claimFees
        )
    }

    /// Prices the transfer, and says whether it is a Retry of a retained transfer. That Retry is priced from its signed bytes, so
    /// a fee rise that puts its amount above today's maximum can't fail its quote and take the Retry away. A request a later one
    /// superseded returns no quote and no Retry, as a superseded fresh quote does.
    @MainActor
    static func refreshQuote(
        flow: SparkTransferFlow,
        wallet: WalletViewModel,
        feeEstimatesManager: FeeEstimatesManager,
        hwWalletManager: HwWalletManager
    ) async -> (quote: SparkTransferQuote?, isRetainedRetry: Bool) {
        switch await flow.refreshRetainedRetryQuote() {
        case let .retry(quote):
            return (quote, true)
        case .superseded:
            return (nil, false)
        case .priceAnew:
            let quote = await flow.refreshQuote(wallet: wallet, feeEstimatesManager: feeEstimatesManager, hwWalletManager: hwWalletManager)
            return (quote, false)
        }
    }

    /// Starts the claim of a broadcast deposit at the early-claim fee of the quote the user signed, not that of whatever quote
    /// a refresh that ended during the broadcast left on the flow, so a higher claim fee still asks first.
    @MainActor
    static func startClaim(flow: SparkTransferFlow, txid: String, signed quote: SparkTransferQuote) {
        flow.onBroadcast(txid: txid, ceilingSats: quote.claimFees.instantMaxSats)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationBar(title: t("lightning__transfer__nav_title"))
                .disabled(!hwSend.canLeave)
                .padding(.bottom, 16)

            ZStack(alignment: .bottom) {
                GeometryReader { geometry in
                    ScrollView(showsIndicators: false) {
                        // As in the frame: 32 under the title, 10 between the fee rows and 10 above the speed rows.
                        VStack(alignment: .leading, spacing: 0) {
                            DisplayText(
                                t(hwSend.hasPendingBroadcast ? "lightning__transfer_hw__signed_title" : "lightning__transfer_hw__sign_title"),
                                accentColor: .purpleAccent
                            )

                            SpendingConfirmFees(
                                quote: flow.quote,
                                speed: flow.speed,
                                isLoading: flow.quote == nil && flow.quoteError == nil,
                                address: flow.quote?.address,
                                rowSpacing: 10
                            )
                            .padding(.top, 32)

                            if let error = flow.quoteError {
                                BodyMText(error, textColor: .redAccent)
                                    .padding(.top, 10)
                            }

                            SpendingSpeedPicker(
                                quote: flow.quote,
                                speed: Bindable(flow).speed,
                                isLoading: flow.quote == nil && flow.quoteError == nil
                            )
                            .disabled(isBusy || hwSend.hasPendingBroadcast)
                            .padding(.top, 10)

                            // At least 56 above the device on short screens.
                            Spacer(minLength: 56)

                            // As in the frame: the device's top 187 of 254 points shows, its lower part behind the button.
                            Image(vendor.transferSignImageName)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 254, height: 254)
                                .rotationEffect(vendor.imageRotation)
                                .frame(height: 187, alignment: .top)
                                .clipped()
                                .frame(maxWidth: .infinity)
                                .accessibilityHidden(true)
                        }
                        // Fills the free space on tall screens so the device sits at the bottom, and scrolls on short ones.
                        .frame(minHeight: geometry.size.height)
                    }
                }

                CustomButton(
                    title: hwSend.hasPendingBroadcast || isRetainedRetry ? t("common__retry") : vendor.sendSignButtonTitle,
                    isDisabled: isBusy || flow.quote == nil,
                    isLoading: isBusy
                ) {
                    startSigning()
                }
                .accessibilityIdentifier("HardwareTransferOpenTrezorConnect")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HardwareTransferSign")
        .navigationBarHidden(true)
        .allowSwipeBack(hwSend.canLeave)
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
        .offlineOverlay(title: t("lightning__transfer__nav_title"))
        .task(id: QuoteInputs(amountSats: flow.amountSats, speed: flow.speed)) {
            guard !SparkTransferFlow.isRunningInPreview, !hwSend.hasPendingBroadcast else { return }
            hwWalletManager.warmUpConnection(walletId: walletId)
            let priced = await Self.refreshQuote(
                flow: flow, wallet: wallet, feeEstimatesManager: feeEstimatesManager, hwWalletManager: hwWalletManager
            )
            guard !Task.isCancelled else { return }
            isRetainedRetry = priced.isRetainedRetry
        }
        .sheet(isPresented: passphrasePromptBinding) {
            HwPassphrasePromptSheet(
                isVerifying: hwSend.isVerifyingPassphrase,
                onSubmit: reconnectWithPassphrase,
                onCancel: dismissPassphrase
            )
        }
        .alert(
            t("lightning__transfer_hw__broadcast_uncertain_title"),
            isPresented: newSignaturePromptBinding
        ) {
            Button(t("common__dialog_cancel"), role: .cancel) {
                newSignatureQuote = nil
            }
            Button(t("wallet__send_yes")) {
                if let quote = newSignatureQuote {
                    newSignatureQuote = nil
                    signAfterConsent(quote)
                }
            }
        } message: {
            Text(t("lightning__transfer_hw__broadcast_uncertain_description"))
        }
        .earlierPaymentAlert(earlierTransfer.alert)
        .onDisappear {
            let stillInFlow = navigation.path.contains {
                if case .spendingHwSign = $0 {
                    return true
                }
                return false
            }
            guard !stillInFlow, !hwSend.isBroadcastUnresolved else { return }
            signingTask?.cancel()
            signingTask = nil
            passphraseTask?.cancel()
            passphraseTask = nil
            hwSend.cancel()
        }
    }

    private var isBusy: Bool {
        hwSend.isSigning || flow.isQuoting
    }

    private var vendor: HwWalletVendor {
        hwWalletManager.wallets.first { $0.id == walletId }?.vendor ?? .trezor
    }

    private var passphrasePromptBinding: Binding<Bool> {
        Binding(
            get: { hwSend.isPassphraseRequired },
            set: {
                if !$0 {
                    dismissPassphrase()
                }
            }
        )
    }

    private var newSignaturePromptBinding: Binding<Bool> {
        Binding(
            get: { newSignatureQuote != nil },
            set: {
                if !$0 {
                    newSignatureQuote = nil
                }
            }
        )
    }

    private func startSigning() {
        guard signingTask == nil else { return }
        signingTask = Task { @MainActor in
            defer { signingTask = nil }
            guard await confirmsAfterEarlierTransfer(), let quote = await quoteToSign() else { return }
            let status = await hwSend.retainedSendStatus(address: quote.address, sats: quote.depositSats, hasIncomingRequest: false)
            let isRetryOnThisScreen = hasSignedOnThisScreen && hwSend.hasPendingBroadcast
            switch Self.signingStep(retainedStatus: status, isRetryOnThisScreen: isRetryOnThisScreen) {
            case .sign:
                await sign(quote)
            case .confirmNewSignature:
                newSignatureQuote = quote
            }
        }
    }

    /// Asks before another transfer while an earlier one from Savings can still go through. A retry of the transaction that
    /// is signed already is no other transfer.
    private func confirmsAfterEarlierTransfer() async -> Bool {
        guard !hwSend.hasPendingBroadcast else { return true }
        do {
            try await earlierTransfer.check(
                isFromSavings: false,
                amountText: { currency.bitcoinAmountText(sats: $0) },
                showPending: { txid in
                    let route = await SendConfirmationView.onchainPendingRoute(txid: txid, requestId: nil)
                    sheets.showSheet(.send, data: SendConfig(view: route))
                },
                showActivity: { navigation.navigate(.activityDetail(.onchain($0))) }
            )
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    private func signAfterConsent(_ quote: SparkTransferQuote) {
        guard signingTask == nil else { return }
        hwSend.consentToNewSignature(address: quote.address, sats: quote.depositSats)
        // Consent signs anew, so the button reads the sign label again.
        isRetainedRetry = false
        signingTask = Task { @MainActor in
            defer { signingTask = nil }
            await sign(quote)
        }
    }

    private func sign(_ quote: SparkTransferQuote) async {
        hasSignedOnThisScreen = true
        let generation = SparkManager.shared.walletGeneration
        do {
            let result = try await PaykitPaymentProofService.shared.withHardwarePaymentOwnership(walletId: walletId) {
                try await hwSend.signAndBroadcast(
                    manager: hwWalletManager,
                    address: quote.address,
                    sats: quote.depositSats,
                    satsPerVByte: UInt64(quote.satsPerVbyte)
                )
            }
            await CoreService.shared.activity.createSentOnchainActivityFromSendResult(
                txid: result.txId,
                address: quote.address,
                amount: quote.depositSats,
                fee: result.miningFeeSats,
                feeRate: UInt32(clamping: result.feeRate),
                isTransfer: true,
                walletId: walletId
            )
            hwSend.completeBroadcast()
            guard SparkManager.shared.onDepositBroadcast(
                txid: result.txId, amountSats: quote.depositSats, walletId: walletId, generation: generation
            ) else { return }
            Self.startClaim(flow: flow, txid: result.txId, signed: quote)
            Logger.info("Funded Spark wallet with \(quote.depositSats) sats from hardware wallet", context: "SpendingHwSign")
            navigation.navigate(.spendingHwSigned)
        } catch is CancellationError {
            return
        } catch is HwPassphraseError {
            hwSend.requestPassphrase()
        } catch let error as HwTransferError {
            app.toast(error)
        } catch {
            showHardwareError(error)
        }
    }

    /// A fresh quote to sign with, or nil when it failed or the fees went up since the screen showed them. A retry of a
    /// signed transaction keeps the quote it was signed with.
    private func quoteToSign() async -> SparkTransferQuote? {
        guard let shown = flow.quote else { return nil }
        if hwSend.hasPendingBroadcast {
            return shown
        }
        // A retained transaction's fee is fixed in its bytes, so today's fee must not hold up its Retry after a reopen.
        if await hwSend.retainedSendStatus(address: shown.address, sats: shown.depositSats, hasIncomingRequest: false).retrySignedTx != nil {
            return shown
        }
        guard let fresh = await flow.refreshQuote(wallet: wallet, feeEstimatesManager: feeEstimatesManager, hwWalletManager: hwWalletManager)
        else { return nil }
        guard fresh.coversClaimFee else {
            app.toastBelowClaimFee(fresh)
            return nil
        }
        let increase = fresh.increase(over: shown, speed: flow.speed)
        guard increase == 0 else {
            app.toast(
                type: .info,
                title: t("lightning__spending_confirm__fees_changed_title"),
                description: t(
                    "lightning__spending_confirm__fees_changed_network",
                    variables: ["amount": currency.primaryAmountText(sats: increase)]
                )
            )
            return nil
        }
        return fresh
    }

    private func reconnectWithPassphrase(_ passphrase: String) {
        guard passphraseTask == nil else { return }
        passphraseTask = Task { @MainActor in
            defer { passphraseTask = nil }
            do {
                try await hwSend.reconnectWithPassphrase(passphrase, manager: hwWalletManager)
                startSigning()
            } catch is CancellationError {
                return
            } catch HwPassphraseError.mismatch {
                app.toast(HwTransferError.passphraseMismatch)
            } catch {
                showHardwareError(error)
            }
        }
    }

    private func dismissPassphrase() {
        passphraseTask?.cancel()
        passphraseTask = nil
        hwSend.dismissPassphrase()
    }

    private func showHardwareError(_ error: Error) {
        if error.isHwUserCancellation() {
            return
        }
        if error is HwWalletMismatchError {
            app.toast(HwTransferError.walletMismatch)
        } else if let vendor = error.hwBusyVendor {
            app.toast(HwTransferError.deviceBusy(vendor))
        } else if error.isHwFirmwareError() {
            app.toast(HwTransferError.firmwareReconnect)
        } else if hwSend.hasPendingBroadcast, error.isBroadcastConnectivityFailure() {
            app.toast(HwTransferError.broadcastConnectivity)
        } else {
            app.toast(error)
        }
    }
}
