import BitkitCore
import LDKNode
import os
import SwiftUI

struct HourglassLoadingView: View {
    @State private var rotation: Double = -16

    private var size: CGFloat {
        UIScreen.main.isSmall ? 160 : 256
    }

    var body: some View {
        Image("hourglass")
            .resizable()
            .scaledToFit()
            // Shrinks when the screen needs the room, so the text above never truncates.
            .frame(minHeight: 0, maxHeight: size)
            .frame(width: size)
            .rotationEffect(.degrees(rotation))
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
            .onAppear {
                withAnimation(.easeInOut(duration: 3).repeatForever(autoreverses: true)) {
                    rotation = 16
                }
            }
    }
}

struct SendPendingScreen: View {
    /// A Paykit payment a hardware wallet signed, which its Paykit attempt settles.
    struct HardwarePayment: Equatable {
        let attemptId: String
        let walletId: String
        let transactionId: String
    }

    let paymentHash: String?
    let retryRoute: SendRetryRoute
    let paymentRequest: String?
    let routingCacheResetAttempted: Bool
    var attemptService: OnchainSendAttemptService = .shared
    var ordinaryPendingContext: OnchainSendPendingContext?
    /// The Spark withdrawal this screen waits on, whose journal settles it.
    var sparkWithdrawal: SparkWithdrawalAttempt?
    var hardware: HardwarePayment?
    /// A payment that may have gone out with nothing to follow it by, so the screen only says that.
    var isUnclear = false
    var releaseService: OnchainFundingReleaseService = .shared
    var paykitRetry = PaykitSavingsRetry()
    var requestPinCheck: () async -> Bool = { false }
    /// False once another send took over, whose amount this payment must not change.
    var ownsSend: () -> Bool = { true }
    /// Whether a retry the user made on this screen went to the node, which the node's queue notes right before it does.
    @State var retrySubmission = OSAllocatedUnfairLock(initialState: false)
    @Binding var navigationPath: [SendRoute]

    @EnvironmentObject private var activityList: ActivityListViewModel
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel

    @State private var foundActivity: Activity?
    @State private var onchainAttempt: OnchainSendAttempt?
    @State private var onchainStateUnavailable = false
    @State private var ordinarySendResolved = false
    @State private var localFollowupUnavailable = false
    @State private var refreshingOrdinaryOutcome = false
    @State private var showingRetryConfirmation = false
    @State private var retryFeeRate = ""
    @State private var retryingOnchain = false
    @State private var retryApprovalMessage: String?
    @State private var retryApprovalTitle = t("wallet__onchain_retry_original")
    @State private var retryApprovalContinuation: CheckedContinuation<Bool, Never>?
    @State private var abandonableAttempt: OnchainSendAttempt?
    @State private var isSparkExitFunding = false
    @State private var isPaykitRetryOffered = false
    @State private var showingAbandonConfirmation = false
    @State private var abandoningOnchain = false
    @State private var isAuthenticatingRecovery = false

    private var pendingAmountSats: UInt64? {
        if let sparkWithdrawal {
            return sparkWithdrawal.amountSats
        }
        // Bitcoin picked before USDT leaves its amount.
        return onchainAttempt?.amountSats ?? (app.paykitUsesUsdt ? nil : wallet.sendAmountSats)
    }

    private var readsNodeOnchainAttempts: Bool {
        paymentHash == nil && !isUnclear && Self.readsNodeOnchainAttempts(sparkWithdrawal: sparkWithdrawal, hardware: hardware)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__send_pending"), showBackButton: false)

            if let sendAmountSats = pendingAmountSats {
                if onchainAttempt?.requestId == nil, onchainAttempt != nil {
                    BodySSBText(t("wallet__onchain_earlier_payment"))
                        .accessibilityIdentifier("EarlierOnchainPayment")
                }
                MoneyStack(sats: Int(sendAmountSats), showSymbol: true)
                    .padding(.bottom, 32)
            }

            if paymentHash == nil {
                BodyMText(onchainPendingMessage)
                    .fixedSize(horizontal: false, vertical: true)
                if let txid = hardware?.transactionId ?? onchainAttempt?.txid {
                    BodyMText(t("wallet__onchain_transaction_id", variables: ["txid": txid]))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 16)
                }
            } else {
                BodyMText(t("wallet__send_pending_note"))
            }

            Spacer()

            HourglassLoadingView()

            Spacer()

            if Self.offersRetry(
                onchainAttempt, isSparkExitFunding: isSparkExitFunding, releaseOffered: abandonableAttempt != nil,
                isPaykitRetryOffered: isPaykitRetryOffered
            ), !ordinarySendResolved, !onchainStateUnavailable {
                CustomButton(
                    title: t("wallet__onchain_retry_original"), variant: .secondary, isDisabled: retryingOnchain || abandoningOnchain
                ) {
                    retryFeeRate = String(onchainAttempt?.recoveryContext?.satsPerVbyte ?? 1)
                    showingRetryConfirmation = true
                }
                .accessibilityIdentifier("RetryOriginalOnchainPayment")
                .padding(.bottom, 16)
            }

            if abandonableAttempt != nil, !ordinarySendResolved {
                CustomButton(title: t("wallet__onchain_abandon"), variant: .secondary, isDisabled: abandoningOnchain || retryingOnchain) {
                    showingAbandonConfirmation = true
                }
                .accessibilityIdentifier("AbandonExpiredOnchainPayment")
                .padding(.bottom, abandoningOnchain ? 8 : 16)
                if abandoningOnchain {
                    BodyMText(t("wallet__onchain_abandon_checking"))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 16)
                }
            }

            HStack(spacing: 16) {
                CustomButton(
                    title: t("wallet__send_details"),
                    variant: .secondary,
                    isDisabled: foundActivity == nil
                ) {
                    if let foundActivity {
                        navigation.navigate(.activityDetail(foundActivity))
                        sheets.hideSheet()
                    }
                }

                CustomButton(title: t("common__close")) {
                    sheets.hideSheet()
                }
            }
        }
        .alert(t("wallet__onchain_retry_original"), isPresented: $showingRetryConfirmation) {
            if onchainAttempt?.isMaxAmount != true {
                TextField(t("wallet__onchain_retry_fee"), text: $retryFeeRate).keyboardType(.numberPad)
            }
            Button(t("common__cancel"), role: .cancel) {}
            Button(t("common__continue")) {
                guard let rate = UInt32(retryFeeRate), rate > 0, rate <= 999 else {
                    app.toast(type: .warning, title: t("wallet__onchain_retry_invalid_fee"))
                    return
                }
                Task {
                    await retryOriginalPayment(feeRate: rate)
                    // The transaction may be out now, so the button waits for a new check.
                    isPaykitRetryOffered = false
                    await checkPaykitRetry()
                }
            }
            .disabled(UInt32(retryFeeRate).map { $0 > 0 && $0 <= 999 } != true)
        } message: {
            Text(t(onchainAttempt?.isMaxAmount == true ? "wallet__onchain_retry_max_note" : "wallet__onchain_retry_note", variables: [
                "amount": CurrencyFormatter.formatSats(onchainAttempt?.amountSats ?? 0),
                "address": onchainAttempt?.address ?? "",
                "fee": String(onchainAttempt?.recoveryContext?.satsPerVbyte ?? 1),
            ]))
        }
        .alert(retryApprovalTitle, isPresented: Binding(
            get: { retryApprovalMessage != nil },
            set: {
                if !$0 {
                    finishRetryApproval(false)
                }
            }
        )) {
            Button(t("common__cancel"), role: .cancel) { finishRetryApproval(false) }
            Button(t("wallet__send_yes")) { finishRetryApproval(true) }
        } message: {
            Text(retryApprovalMessage ?? "")
        }
        .alert(t("wallet__onchain_abandon"), isPresented: $showingAbandonConfirmation) {
            Button(t("common__cancel"), role: .cancel) {}
            Button(t("common__continue")) {
                Task { await abandonExpiredPayment() }
            }
        } message: {
            Text(t(Self.abandonNoteKey(abandonableAttempt)))
        }
        .onAppear { app.attemptOnScreen = hardware?.attemptId }
        .onDisappear {
            finishRetryApproval(false)
            if app.attemptOnScreen == hardware?.attemptId {
                app.attemptOnScreen = nil
            }
        }
        .navigationBarHidden(true)
        .allowSwipeBack(false)
        .padding(.horizontal, 16)
        .sheetBackground()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            if readsNodeOnchainAttempts {
                do {
                    let loaded = try await Self.loadOrdinaryPending(
                        using: attemptService, context: ordinaryPendingContext,
                        walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex)
                    )
                    if let attempt = loaded.attempt {
                        isSparkExitFunding = await releaseService.isSparkExitFunding(attempt)
                    }
                    onchainAttempt = loaded.attempt
                    localFollowupUnavailable = loaded.followupUnavailable
                    if let resolution = loaded.resolution {
                        applyOrdinarySendResolution(resolution)
                    } else if let attempt = onchainAttempt, attempt.orderId != nil {
                        let context = ordinaryPendingContext ?? OnchainSendPendingContext(
                            attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid
                        )
                        if let resolution = try await wallet.resolvedAcceptedOnchainTransfer(context: context, attempts: attemptService) {
                            applyOrdinarySendResolution(resolution)
                        }
                    }
                } catch { onchainStateUnavailable = true }
            }
            applyPendingResolutionIfNeeded()
            await searchForActivity()
            // Completion events are one-shot. Keep the visible original operation in sync
            // with its durable result even when an event preceded subscription or initialization.
            while readsNodeOnchainAttempts, !ordinarySendResolved, !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                await refreshVisibleOrdinaryOutcome()
            }
        }
        .task {
            while let hardware, !ordinarySendResolved, !Task.isCancelled {
                applyHardwareOutcome(of: hardware)
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
        .task(id: onchainAttempt?.paykitAttemptId) {
            // The request can end, or the network drop the payment, while this screen stays open.
            while onchainAttempt?.paykitAttemptId != nil, !ordinarySendResolved, !Task.isCancelled {
                if !retryingOnchain {
                    await checkPaykitRetry()
                }
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
            }
        }
        .task {
            // The request can end, or a failed check recover, while this screen stays open.
            while readsNodeOnchainAttempts, abandonableAttempt == nil, !Task.isCancelled {
                guard await loadAbandonableAttempt(), abandonableAttempt == nil else { return }
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
            }
        }
        .onChange(of: paymentHash.flatMap { app.sendSheetPendingResolutions[$0] }) {
            applyPendingResolutionIfNeeded()
        }
        .onReceive(activityList.activitiesChangedPublisher.receive(on: DispatchQueue.main)) { _ in
            Task { await refreshVisibleOrdinaryOutcome() }
        }
        .onReceive(OnchainSendAttemptService.localResolutionPublisher.receive(on: DispatchQueue.main)) { resolution in
            applyOrdinarySendResolution(resolution)
        }
        .onReceive(SparkManager.contactWithdrawalResolutionPublisher.receive(on: DispatchQueue.main)) { resolution in
            applySparkWithdrawalResolution(resolution)
        }
        .task {
            // The journal may have closed before this screen subscribed.
            guard let attempt = sparkWithdrawal, SparkManager.pendingContactWithdrawal?.attempt != attempt,
                  let resolution = SparkManager.lastContactWithdrawalResolution
            else { return }
            applySparkWithdrawalResolution(resolution)
        }
    }

    private func checkPaykitRetry() async {
        guard let attempt = onchainAttempt, attempt.paykitAttemptId != nil else { return }
        isPaykitRetryOffered = await paykitRetry.isOffered(attempt)
    }

    private func applyHardwareOutcome(of payment: HardwarePayment) {
        guard let route = Self.hardwareRoute(
            for: try? PaykitMethodJournal.live.attempt(payment.attemptId), payment: payment,
            context: app.followedContext(ofAttempt: payment.attemptId)
        ) else { return }
        ordinarySendResolved = true
        showEnd(route)
    }

    private func showEnd(_ route: SendRoute) {
        if case .failure = route {
            app.showedPaymentEnd(isPaid: false)
        } else {
            app.showedPaymentEnd(isPaid: true)
        }
        navigationPath.append(route)
    }

    /// Where the end of a signed payment takes the screen that waits on it; nil while it is open.
    static func hardwareRoute(for attempt: PaykitMethodAttempt?, payment: HardwarePayment, context: ContactPaymentContext?) -> SendRoute? {
        switch attempt?.state {
        case .paid:
            .recoveredSuccess(paymentId: payment.transactionId, walletId: payment.walletId, paysFor: attempt?.paysFor)
        case .failed:
            .failure(SendFailureContext(error: AppError(paymentFailureReason: nil), retryRoute: .confirm, contactPaymentContext: context))
        case .submitting, nil:
            nil
        }
    }

    private func applySparkWithdrawalResolution(_ resolution: SparkContactWithdrawalResolution) {
        guard !ordinarySendResolved, let attempt = sparkWithdrawal,
              let route = Self.sparkWithdrawalRoute(for: resolution, attempt: attempt, context: app.contactPaymentContext)
        else { return }
        ordinarySendResolved = true
        showEnd(route)
    }

    /// Whether "Retry original payment" shows: for a Spark exit's funding only while its release is not offered, so the
    /// exit no longer needing it shows the release in its place. The retry itself checks the exit again before dispatch.
    /// A Paykit payment's shows once `PaykitSavingsRetry` offers it.
    static func offersRetry(
        _ attempt: OnchainSendAttempt?, isSparkExitFunding: Bool, releaseOffered: Bool, isPaykitRetryOffered: Bool = false
    ) -> Bool {
        attempt?.canRetrySamePayment == true && !(isSparkExitFunding && (releaseOffered || attempt?.releaseApproved == true)) &&
            (attempt?.paykitAttemptId == nil || isPaykitRetryOffered)
    }

    static func abandonNoteKey(_ attempt: OnchainSendAttempt?) -> String {
        if attempt?.isBlocktankFunding == true {
            return "wallet__onchain_abandon_transfer_note"
        }
        return attempt?.mayFundSparkExit == true ? "wallet__onchain_abandon_exit_note" : "wallet__onchain_abandon_note"
    }

    /// Whether the screen reads the node wallet's on-chain send attempts: never for a Spark withdrawal or a hardware
    /// wallet's payment, which create none, so an unrelated unresolved send never shows as this one; their own records
    /// settle them instead.
    static func readsNodeOnchainAttempts(sparkWithdrawal: SparkWithdrawalAttempt?, hardware: HardwarePayment? = nil) -> Bool {
        sparkWithdrawal == nil && hardware == nil
    }

    /// Where the journal's close takes the screen waiting on `attempt`: a success once Spark sent it, a failure that can
    /// be tried again once it never did, and nowhere for another withdrawal.
    static func sparkWithdrawalRoute(
        for resolution: SparkContactWithdrawalResolution, attempt: SparkWithdrawalAttempt, context: ContactPaymentContext? = nil
    ) -> SendRoute? {
        guard resolution.attempt == attempt else { return nil }
        if let txId = resolution.txId {
            return .success(paymentId: txId)
        }
        return .failure(SendFailureContext(
            error: AppError(message: "wallet__payment_failed_description", debugMessage: "Spark never sent the contact withdrawal"),
            retryRoute: .confirm,
            contactPaymentContext: context
        ))
    }

    /// Notes in `submission` that `retry` goes to the node, right after `check`, and takes that back once the node refused it: what is
    /// found later is an earlier payment then.
    static func noting(
        _ submission: OSAllocatedUnfairLock<Bool>, check: @escaping () throws -> Void,
        retry: (_ beforeSubmission: @escaping () throws -> Void) async throws -> OnchainSendResult
    ) async throws {
        let wasSubmitted = submission.withLock { $0 }
        let result = try await retry {
            try check()
            submission.withLock { $0 = true }
        }
        if case .rejected = result {
            submission.withLock { $0 = wasSubmitted }
        }
    }

    @MainActor
    private func retryOriginalPayment(feeRate: UInt32) async {
        guard !ordinarySendResolved, !retryingOnchain, let original = onchainAttempt, original.canRetrySamePayment else { return }
        retryingOnchain = true
        defer { retryingOnchain = false }
        let context = OnchainSendPendingContext(attemptId: original.id, walletId: original.walletId, txid: original.txid)
        do {
            // Blocktank no longer sells channels, so an unpaid order is never paid again.
            if original.orderId != nil {
                Logger.warn("Stopped a retry of a transfer to spending: transfers are unavailable", context: "SendPendingScreen")
                sheets.showSheet(.transferUnavailable)
                return
            }
            let feeLimits = await wallet.getFeeLimits()
            guard feeRate > 0, feeRate <= feeLimits.maxFee else {
                app.toast(type: .warning, title: t("wallet__onchain_retry_invalid_fee"))
                return
            }
            let check = try await paykitRetry.submissionCheck(original)
            try await Self.noting(retrySubmission, check: check) { beforeSubmission in
                let result = try await attemptService.retrySamePayment(
                    using: LightningService.shared, context: context, satsPerVbyte: feeRate,
                    beforeSubmission: beforeSubmission,
                    approvePrepared: { prepared in
                        guard let fee = prepared.miningFeeSats else { throw OnchainSendAttemptError.retryUnavailable }
                        let message = original.address + "\n" + CurrencyFormatter.formatSats(original.amountSats) + "\n" +
                            t("wallet__send_fee_total", variables: ["feeSats": String(fee)])
                        guard await requestRetryApproval(message) else { throw CancellationError() }
                        if let usd = currency.convert(sats: fee, to: "USD"), usd.value > 10 {
                            guard await requestRetryApproval(t("wallet__send_dialog4")) else { throw CancellationError() }
                        }
                        if fee > original.amountSats / 2 {
                            guard await requestRetryApproval(t("wallet__send_dialog3")) else { throw CancellationError() }
                        }
                    },
                    authorize: { attempt, _ in
                        if settings.requirePinForPayments && settings.pinEnabled {
                            if settings.useBiometrics && BiometricAuth.isAvailable {
                                isAuthenticatingRecovery = true
                                defer { isAuthenticatingRecovery = false }
                                guard case .success = await BiometricAuth.authenticate() else { throw CancellationError() }
                            } else {
                                guard await requestPinCheck() else { throw CancellationError() }
                            }
                        }
                        // Read right before dispatch: a Spark exit's funding is paid again only while the exit still asks for it.
                        try await SparkExitFundingRelease.authorizePayAgain(attempt)
                        if attempt.requestId != nil {
                            try await paykitRetry.authorize(attempt)
                        }
                    }
                )
                // As after the first send, so the balance doesn't wait for the next regular look.
                if case .accepted = result {
                    Task { try? await wallet.sync() }
                }
                return result
            }
            try await refreshOriginalOutcome(context: context)
        } catch is CancellationError {
            // A positive original observation may have won while authentication awaited.
            try? await refreshOriginalOutcome(context: context)
        } catch {
            try? await refreshOriginalOutcome(context: context)
            app.toast(error is NodeError ? OnchainSendAttemptError.retryUnavailable : error)
        }
    }

    /// Returns whether to check again later. Transfers do not come back once unavailable, so one check decides a
    /// Blocktank funding.
    @MainActor
    private func loadAbandonableAttempt() async -> Bool {
        guard let attempt = try? await attemptService.blockingAttempt(), attempt.canBeAbandoned else { return true }
        let hasEnded = await releaseService.fundingHasEnded(attempt)
        abandonableAttempt = hasEnded ? attempt : nil
        return !attempt.isBlocktankFunding
    }

    private func abandonExpiredPayment() async {
        guard !abandoningOnchain, let attempt = abandonableAttempt else { return }
        abandoningOnchain = true
        defer { abandoningOnchain = false }
        do {
            try await releaseService.abandonUnbroadcastOnchainPayment(
                context: OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid),
                wallet: LightningService.shared,
                approveRelease: { prepared in
                    guard let fee = prepared.miningFeeSats else { throw OnchainSendAttemptError.retryUnavailable }
                    retryApprovalTitle = t("wallet__onchain_abandon")
                    defer { retryApprovalTitle = t("wallet__onchain_retry_original") }
                    let message = t("wallet__onchain_abandon_release", variables: ["fee": CurrencyFormatter.formatSats(fee)])
                    guard await requestRetryApproval(message) else { throw CancellationError() }
                    if settings.requirePinForPayments && settings.pinEnabled {
                        if settings.useBiometrics && BiometricAuth.isAvailable {
                            isAuthenticatingRecovery = true
                            defer { isAuthenticatingRecovery = false }
                            guard case .success = await BiometricAuth.authenticate() else { throw CancellationError() }
                        } else {
                            guard await requestPinCheck() else { throw CancellationError() }
                        }
                    }
                }
            )
            abandonableAttempt = nil
            app.toast(type: .success, title: t("wallet__onchain_abandon_done"))
            sheets.hideSheet()
        } catch is CancellationError {
            return
        } catch OnchainSendAbandonError.releasePending {
            app.toast(type: .info, title: t("wallet__onchain_abandon_pending"))
        } catch {
            Logger.warn("Could not release on-chain payment \(attempt.txid ?? ""): \(error)", context: "SendPendingScreen")
            app.toast(error)
        }
    }

    private func requestRetryApproval(_ message: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                retryApprovalContinuation = continuation
                retryApprovalMessage = message
            }
        } onCancel: {
            Task { @MainActor in finishRetryApproval(false) }
        }
    }

    private func finishRetryApproval(_ approved: Bool) {
        let continuation = retryApprovalContinuation
        retryApprovalContinuation = nil
        retryApprovalMessage = nil
        continuation?.resume(returning: approved)
    }

    @MainActor
    private func refreshOriginalOutcome(context: OnchainSendPendingContext) async throws {
        onchainAttempt = try await attemptService.pendingAttempt(context: context)
        guard let original = onchainAttempt, original.status == .accepted, original.txid != nil else { return }
        if original.requestId != nil {
            if let resolution = try await attemptService.resolveAcceptedRequestSend(context: context) {
                applyOrdinarySendResolution(resolution)
            }
        } else if original.orderId != nil {
            if let resolution = try await wallet.resolvedAcceptedOnchainTransfer(context: context, attempts: attemptService) {
                applyOrdinarySendResolution(resolution)
            }
        } else if let resolution = try await attemptService.resumeAcceptedOrdinarySend(walletId: original.walletId, pendingContext: context) {
            applyOrdinarySendResolution(resolution)
        }
    }

    private var onchainPendingMessage: String {
        if hardware != nil {
            return t("wallet__onchain_hardware_pending")
        }
        if sparkWithdrawal != nil || isUnclear {
            return t("wallet__onchain_unknown_pending")
        }
        if onchainStateUnavailable {
            return t("wallet__onchain_state_unavailable")
        }
        if ordinarySendResolved {
            return t("wallet__onchain_earlier_restored")
        }
        return Self.pendingMessage(of: onchainAttempt, localFollowupUnavailable: localFollowupUnavailable)
    }

    static func pendingMessage(of attempt: OnchainSendAttempt?, localFollowupUnavailable: Bool) -> String {
        switch attempt?.status {
        case .rejected: t("wallet__onchain_rejected_pending", variables: ["reason": attempt?.rejectionReason ?? ""])
        case .unknown, .pending: t("wallet__onchain_unknown_pending")
        case .accepted: t(localFollowupUnavailable ? "wallet__onchain_pending_followup_failed" : "wallet__onchain_pending_followup")
        case .none: t("wallet__send_pending_note")
        }
    }

    static func loadOrdinaryPending(
        using service: OnchainSendAttemptService, context: OnchainSendPendingContext?,
        walletId: String
    ) async throws -> (attempt: OnchainSendAttempt?, resolution: OnchainSendLocalResolution?, followupUnavailable: Bool) {
        let attempt: OnchainSendAttempt? = if let context {
            try await service.pendingAttempt(context: context)
        } else {
            try await service.unresolvedAttempt(walletId: walletId)
        }
        if let attempt {
            do {
                // A Paykit v0.1 request this version can no longer pay resolves once its transaction was accepted.
                let resolution = if attempt.requestId != nil {
                    try await service.resolveAcceptedRequestSend(context: context ?? OnchainSendPendingContext(
                        attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid
                    ))
                } else {
                    try await service.resumeAcceptedOrdinarySend(walletId: attempt.walletId, pendingContext: context)
                }
                return (attempt, resolution, false)
            } catch {
                // Retain original txid/amount/status even if durable local follow-up is unavailable.
                return (attempt, nil, true)
            }
        }
        return (attempt, nil, false)
    }

    @MainActor
    private func refreshVisibleOrdinaryOutcome() async {
        guard paymentHash == nil, !ordinarySendResolved, !refreshingOrdinaryOutcome, let original = onchainAttempt else { return }
        refreshingOrdinaryOutcome = true
        defer { refreshingOrdinaryOutcome = false }
        let context = ordinaryPendingContext ?? OnchainSendPendingContext(
            attemptId: original.id, walletId: original.walletId, txid: original.txid
        )
        do {
            // Recover a one-shot resolution missed while the visible sheet changed routes.
            // The existing path validates the original operation before reading durable Details.
            try await refreshOriginalOutcome(context: context)
        } catch {
            localFollowupUnavailable = true
        }
    }

    private func applyOrdinarySendResolution(_ resolution: OnchainSendLocalResolution) {
        guard paymentHash == nil, !ordinarySendResolved,
              Self.matchesLocalResolution(resolution, attempt: onchainAttempt, context: ordinaryPendingContext,
                                          walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex))
        else { return }
        ordinarySendResolved = true
        foundActivity = .onchain(resolution.activity)
        onchainAttempt?.status = .accepted
        onchainAttempt?.localFollowupComplete = true
        app.showedPaymentEnd(isPaid: true)
        // A payment the user's retry sent ends like any other; "restored, nothing new sent" is for one only found again.
        let isSentByRetry = retrySubmission.withLock { $0 } && !resolution.isSparkFunding
        let paysFor = onchainAttempt.flatMap(paykitRetry.paysFor)
        if isSentByRetry || paysFor != nil {
            navigationPath.append(.recoveredSuccess(paymentId: resolution.txid, walletId: WalletScope.default, paysFor: paysFor))
            return
        }
        if resolution.isSparkFunding {
            sheets.hideSheet(reason: "Recovered Spark funding")
            // An open Spending Confirm follows it at the chosen speed; otherwise leave the funding flow for home.
            if SparkFundingRecovery.pendingScreenGoesHome(confirmScreenOpen: SparkFundingRecovery.confirmScreenOpen) {
                navigation.reset()
            }
        }
    }

    static func matchesLocalResolution(_ resolution: OnchainSendLocalResolution, attempt: OnchainSendAttempt?,
                                       context: OnchainSendPendingContext?, walletId: String) -> Bool
    {
        guard let attempt, attempt.id == resolution.attemptId,
              attempt.walletId == resolution.walletId, resolution.walletId == (context?.walletId ?? walletId),
              context == nil || context?.attemptId == attempt.id,
              attempt.containsCandidate(resolution.txid),
              context?.txid == nil || attempt.containsCandidate(context?.txid)
        else { return false }
        return true
    }

    private func applyPendingResolutionIfNeeded() {
        guard let paymentHash, let resolution = app.consumeSendSheetPendingResolution(paymentHash: paymentHash) else { return }
        if resolution.success {
            Task { @MainActor in
                if retryRoute == .quickpay, ownsSend(), let feePaidSats = resolution.feePaidSats, let amountSats = wallet.sendAmountSats {
                    wallet.sendAmountSats = QuickPayLimits.amountWithFeeSats(
                        amountSats: amountSats,
                        feePaidSats: feePaidSats
                    )
                }
                navigationPath.append(.success(paymentId: paymentHash))
            }
        } else {
            navigationPath.append(.failure(SendFailureContext(
                error: AppError(paymentFailureReason: resolution.failureReason),
                retryRoute: retryRoute,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: paymentRequest,
                contactPaymentContext: app.contactPaymentContext
            )))
        }
    }

    private func searchForActivity() async {
        guard let paymentHash else { return }
        do {
            try? await activityList.syncLdkNodePayments()

            let activity = try await tryNTimes(
                toTry: { try await activityList.findActivity(byPaymentId: paymentHash) },
                times: 12,
                interval: 2
            )
            foundActivity = activity
        } catch {
            Logger.warn("Could not find activity for pending payment \(paymentHash): \(error)")
        }
    }
}
