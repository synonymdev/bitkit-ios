import BitkitCore
import SwiftUI

struct HwSendSignView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var tagManager: TagManager
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator
    @State private var signingTask: Task<Void, Never>?
    @State private var passphraseTask: Task<Void, Never>?
    @State private var hasRetainedRetry = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: t("hardware__send_sign_title"),
                showBackButton: hwSend.canLeave
            )

            if let invoice = app.scannedOnchainInvoice {
                MoneyStack(
                    sats: Int(wallet.sendAmountSats ?? invoice.amountSatoshis),
                    showSymbol: true,
                    testIdPrefix: "HardwareSendSignAmount"
                )

                CaptionMText(t("hardware__send_confirm_address"))
                    .padding(.top, 40)

                // The user checks this against the device screen, so it is never truncated: one line when it fits,
                // otherwise two even halves instead of a wrap that leaves a character or two alone on line 2. At text
                // sizes where even a half does not fit, it wraps as plain text rather than rewrapping each half.
                ViewThatFits(in: .horizontal) {
                    BodySSBText(invoice.address, contextualAlternates: false)
                        .lineLimit(1)
                    BodySSBText(invoice.address.splitIntoTwoBalancedLines, contextualAlternates: false)
                        .fixedSize(horizontal: false, vertical: true)
                    BodySSBText(invoice.address, contextualAlternates: false)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // VoiceOver and the journeys read the address, not the inserted line break.
                .accessibilityLabel(invoice.address)
                .padding(.top, 8)

                Divider()
                    .padding(.top, 16)

                Spacer(minLength: 16)

                Image(vendor.signImageName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 256, height: 256)
                    .rotationEffect(vendor.imageRotation)
                    .frame(maxWidth: .infinity)
                    .offset(y: 54)
                    .accessibilityHidden(true)

                Spacer(minLength: 0)

                CustomButton(
                    title: hwSend.hasPendingBroadcast || hasRetainedRetry ? t("common__retry") : vendor.sendSignButtonTitle,
                    isDisabled: hwSend.isSigning,
                    isLoading: hwSend.isSigning
                ) {
                    startSigning()
                }
                .accessibilityIdentifier("HardwareSendOpenTrezorConnect")
            }
        }
        .navigationBarHidden(true)
        .allowSwipeBack(false)
        .padding(.horizontal, 16)
        .sheetBackground()
        .sheet(isPresented: passphrasePromptBinding) {
            HwPassphrasePromptSheet(
                isVerifying: hwSend.isVerifyingPassphrase,
                onSubmit: reconnectWithPassphrase,
                onCancel: dismissPassphrase
            )
        }
        .task(id: hwSend.isSigning) {
            guard !hwSend.isSigning, let invoice = app.scannedOnchainInvoice, let amount = wallet.sendAmountSats else { return }
            let retained = await hwSend.retainedRebroadcastTx(address: invoice.address, sats: amount)
            guard !Task.isCancelled else { return }
            hasRetainedRetry = retained != nil
        }
        .onDisappear {
            guard !hwSend.isBroadcastUnresolved else { return }
            signingTask?.cancel()
            signingTask = nil
            passphraseTask?.cancel()
            passphraseTask = nil
            hwSend.cancel()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HardwareSendSign")
    }

    private var vendor: HwWalletVendor {
        hwWalletManager.wallets.first { $0.id == hwSend.walletId }?.vendor ?? .trezor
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

    private func startSigning() {
        guard signingTask == nil else { return }
        signingTask = Task { @MainActor in
            defer { signingTask = nil }
            guard let invoice = app.scannedOnchainInvoice,
                  let amount = wallet.sendAmountSats,
                  let walletId = hwSend.walletId
            else {
                app.toast(type: .error, title: t("common__error"), description: t("other__try_again"))
                return
            }
            let tags = tagManager.selectedTagsArray

            do {
                let retainedSignedTx = await hwSend.retainedRebroadcastTx(address: invoice.address, sats: amount)
                guard let feeRate = SendConfirmationView.confirmationFeeRate(
                    retained: retainedSignedTx, selected: wallet.selectedFeeRateSatsPerVByte
                ) else {
                    throw AppError(message: t("other__try_again"), debugMessage: "No fee rate for the hardware send")
                }
                let result = try await HardwarePaymentOwnership.shared.withHardwarePaymentOwnership(walletId: walletId) {
                    try await hwSend.signAndBroadcast(
                        manager: hwWalletManager,
                        address: invoice.address,
                        sats: amount,
                        satsPerVByte: UInt64(feeRate)
                    )
                }
                await Self.recordPaymentResult(result, walletId: walletId, address: invoice.address, amount: amount, tags: tags)
                hwSend.completeBroadcast()
                navigationPath.append(.success(paymentId: result.txId, walletId: walletId))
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

    static func recordPaymentResult(
        _ result: HwFundingBroadcastResult,
        walletId: String,
        address: String,
        amount: UInt64,
        contactPublicKey: String? = nil,
        tags: [String]
    ) async {
        let metadata = PreActivityMetadata(
            walletId: walletId,
            paymentId: result.txId,
            tags: tags,
            paymentHash: nil,
            txId: result.txId,
            address: address,
            isReceive: false,
            feeRate: result.feeRate,
            isTransfer: false,
            channelId: nil,
            createdAt: UInt64(Date().timeIntervalSince1970)
        )
        try? await CoreService.shared.activity.addPreActivityMetadata(metadata)

        await CoreService.shared.activity.createSentOnchainActivityFromSendResult(
            txid: result.txId,
            address: address,
            amount: amount,
            fee: result.miningFeeSats,
            feeRate: UInt32(clamping: result.feeRate),
            contact: contactPublicKey,
            walletId: walletId
        )
        if !tags.isEmpty {
            try? await CoreService.shared.activity.appendTags(
                toActivity: result.txId,
                tags,
                walletId: walletId
            )
        }

        Logger.info("Hardware onchain send result txid: \(result.txId)")
    }
}
