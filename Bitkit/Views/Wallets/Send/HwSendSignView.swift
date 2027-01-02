import BitkitCore
import SwiftUI

struct HwSendSignView: View {
    @EnvironmentObject private var app: AppViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    @Binding var isSubmittingPayment: Bool
    let hwSend: HwSendCoordinator
    /// What this screen shows and signs: the send approved on Confirm. A link opened since replaces the app's.
    let send: ReviewedSend
    let presentationID: UUID?
    /// Whether this Send is still open. A link that opens another one closes it, but a link that can't be read doesn't.
    let isShown: () -> Bool
    /// Shows the review of where the payment goes now, once the payee's details changed since the one approved.
    var onDestinationChanged: (ContactPaymentContext) async -> Void = { _ in }
    @State private var signingTask: Task<Void, Never>?
    @State private var passphraseTask: Task<Void, Never>?
    @State private var hasRetainedRetry = false

    struct ReviewedSend: Hashable {
        let address: String
        let sats: UInt64
        let satsPerVbyte: UInt32?
        let contact: ContactPaymentContext?
        let destination: PaykitDestination?
        let tags: [String]
        /// The Lightning invoice of the code the address came with.
        var codeInvoice: LightningInvoice?

        func hash(into hasher: inout Hasher) {
            hasher.combine(address)
            hasher.combine(sats)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: t("hardware__send_sign_title"),
                showBackButton: hwSend.canLeave
            )

            MoneyStack(
                sats: Int(send.sats),
                showSymbol: true,
                testIdPrefix: "HardwareSendSignAmount"
            )

            CaptionMText(t("hardware__send_confirm_address"))
                .padding(.top, 40)

            // The user checks this against the device screen, so it is never truncated: one line when it fits,
            // otherwise two even halves instead of a wrap that leaves a character or two alone on line 2. At text
            // sizes where even a half does not fit, it wraps as plain text rather than rewrapping each half.
            ViewThatFits(in: .horizontal) {
                BodySSBText(send.address, contextualAlternates: false)
                    .lineLimit(1)
                BodySSBText(send.address.splitIntoTwoBalancedLines, contextualAlternates: false)
                    .fixedSize(horizontal: false, vertical: true)
                BodySSBText(send.address, contextualAlternates: false)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // VoiceOver and the journeys read the address, not the inserted line break.
            .accessibilityLabel(send.address)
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
            guard !hwSend.isSigning else { return }
            let retained = await hwSend.retainedRebroadcastTx(address: send.address, sats: send.sats)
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
            isSubmittingPayment = true
            defer {
                isSubmittingPayment = false
                signingTask = nil
            }
            guard let walletId = hwSend.walletId else {
                app.toast(type: .error, title: t("common__error"), description: t("other__try_again"))
                return
            }
            var contact = send.contact
            // The user can have agreed to it on this screen.
            if let shown = app.contactPaymentContext, shown.id == contact?.id {
                contact?.payAgain = shown.payAgain
            }
            // Where a Paykit payment that may have gone out is followed, once its broadcast had no clear answer, or what says why its
            // request is over.
            var openRoute: SendRoute?

            do {
                let retainedSignedTx = await hwSend.retainedRebroadcastTx(address: send.address, sats: send.sats)
                guard let feeRate = SendConfirmationView.confirmationFeeRate(
                    retained: retainedSignedTx, selected: send.satsPerVbyte
                ) else {
                    throw AppError(message: t("other__try_again"), debugMessage: "No fee rate for the hardware send")
                }
                // A transaction an earlier Paykit payment holds is that payment, sent once more, and settles it.
                let paykit = Self.isHeldByPaykit(retainedSignedTx) ? nil : contact
                // Asked before the device signs for nothing.
                if let paykit, paykit.incomingPaymentRequest == nil,
                   case let .open(again) = PaykitWalletRequests.shared.contactHold(paykit.publicKey, asked: paykit.askedPayAgain)
                {
                    throw PaykitEarlierPaymentOpen(again: again)
                }
                let result = try await HardwarePaymentOwnership.shared.withHardwarePaymentOwnership(walletId: walletId) {
                    try await hwSend.signAndBroadcast(
                        manager: hwWalletManager,
                        address: send.address,
                        sats: send.sats,
                        satsPerVByte: UInt64(feeRate),
                        beforeSigning: { try await app.checkHardwareCode(send.codeInvoice, in: presentationID, isShown: isShown) },
                        beforeBroadcastAttempt: { try Self.checkBroadcastAgain(retainedSignedTx) },
                        broadcast: paykit.map { context in
                            { signed, wasHandedOver in
                                try await Self.pay(
                                    signed, wasHandedOver: wasHandedOver, with: PaykitSend(context: context), walletId: walletId, sats: send.sats,
                                    satsPerVbyte: feeRate,
                                    destination: send.destination, tags: send.tags, isShown: isShown, onOpen: { openRoute = $0 }
                                )
                            }
                        }
                    )
                }
                if paykit == nil {
                    await Self.recordPaymentResult(
                        result, walletId: walletId, address: send.address, amount: send.sats, contactPublicKey: contact?.publicKey,
                        tags: send.tags
                    )
                }
                hwSend.completeBroadcast()
                guard isShown() else { return }
                navigationPath.append(.success(paymentId: result.txId, walletId: walletId))
            } catch _ where openRoute != nil {
                hwSend.completeBroadcast()
                guard isShown() else { return }
                if case let .hardwarePending(attemptId, _, _) = openRoute, let contact {
                    app.followPayment(attemptId: attemptId, context: contact)
                }
                openRoute.map { navigationPath.append($0) }
            } catch is CancellationError {
                return
            } catch is PaykitDestinationChanged {
                // The transaction signed for the old address is gone with its refusal, so the new one is signed anew.
                guard let contact else { return }
                await onDestinationChanged(contact)
            } catch let earlier as PaykitEarlierPaymentOpen {
                if let contact {
                    await app.askToPayAgain(earlier, for: contact)
                }
            } catch is HwPassphraseError {
                hwSend.requestPassphrase()
            } catch let error as HwTransferError {
                app.toast(error)
            } catch {
                showHardwareError(error)
            }
        }
    }

    static func isHeldByPaykit(_ signed: HwFundingSignedTx?, sends: PaykitRailOnchainSends = .shared) -> Bool {
        guard let signed, let txid = try? SignedTransactionId.fromHex(signed.serializedTx) else { return false }
        return sends.holds(signedTxid: txid)
    }

    /// Paykit isn't asked when such a transaction goes out again, and would refuse it once another phone took over.
    static func checkBroadcastAgain(_ signed: HwFundingSignedTx?, sends: PaykitRailOnchainSends = .shared) throws {
        guard !PaykitWalletPause.shared.stands || !isHeldByPaykit(signed, sends: sends) else { throw PaykitRequestsError.walletPaused }
    }

    /// Hands the signed transaction to Paykit, which broadcasts it as the payment's only one. Throws
    /// `PreparedOnchainSendNotSubmitted` when nothing went out, and another error after `onOpen` when it may have, also once the
    /// screen is gone: the hardware send has to end either way. One whose request is over never went out, and opens its end too.
    static func pay(
        _ signed: HwFundingSignedTx, wasHandedOver: Bool, with send: PaykitSend, walletId: String, sats: UInt64, satsPerVbyte: UInt32,
        destination: PaykitDestination?, tags: [String], isShown: @escaping @MainActor () -> Bool, onOpen: (SendRoute) -> Void
    ) async throws -> HwFundingBroadcastResult {
        let txid: String
        let payment: PaykitPayment
        do {
            txid = try SignedTransactionId.fromHex(signed.serializedTx)
            var plan = try send.plan(rail: .onchain, sats: sats, destination: destination)
            plan.satsPerVbyte = satsPerVbyte
            plan.tags = tags
            plan.signedTransaction = PaykitSignedTransaction(
                txid: txid, bytes: signed.serializedTx, feeSats: signed.miningFeeSats, walletId: walletId,
                wasHandedOver: wasHandedOver ? true : nil
            )
            payment = try await send.result(of: plan, isShown: isShown)
        } catch {
            throw PreparedOnchainSendNotSubmitted(underlying: error)
        }
        if send.isRequestOver(payment) {
            await onOpen(send.route(after: payment))
            throw PreparedOnchainSendNotSubmitted(underlying: CancellationError())
        }
        if let error = send.failure(payment) {
            throw PreparedOnchainSendNotSubmitted(underlying: isShown() ? error : CancellationError())
        }
        if case let .outcome(outcome) = payment.result, case .paid = PaykitOutcomeRank(outcome) {
            return HwFundingBroadcastResult(
                txId: txid, miningFeeSats: signed.miningFeeSats, feeRate: UInt64(signed.feeRate.rounded(.up)), totalSpent: signed.totalSpent
            )
        }
        await onOpen(send.route(after: payment))
        throw HwTransferError.broadcastUncertain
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
            walletId: walletId,
            // Paykit can report the payment after the user changed its contact.
            preserveExistingContact: true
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

@MainActor
extension HwSendSignView.ReviewedSend {
    /// The app's send as it is now; nil when it isn't on-chain.
    init?(app: AppViewModel, wallet: WalletViewModel, tags: [String]) {
        guard let invoice = app.scannedOnchainInvoice else { return nil }
        self.init(
            address: invoice.address, sats: wallet.sendAmountSats ?? invoice.amountSatoshis, satsPerVbyte: wallet.selectedFeeRateSatsPerVByte,
            contact: app.contactPaymentContext, destination: app.paykitDestination, tags: tags, codeInvoice: app.hardwareCodeInvoice
        )
    }
}
