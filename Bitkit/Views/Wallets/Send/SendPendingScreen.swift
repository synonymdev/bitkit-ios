import BitkitCore
import LDKNode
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
    let paymentHash: String?
    let retryRoute: SendRetryRoute
    let paymentRequest: String?
    let paykitPaymentRequestId: PaykitPaymentRequest.ID?
    let routingCacheResetAttempted: Bool
    var attemptService: OnchainSendAttemptService = .shared
    var ordinaryPendingContext: OnchainSendPendingContext?
    var hardwareWalletId: String?
    var hardwareTransactionId: String?
    var hardwarePaymentIdentity: String?
    /// The Spark withdrawal this screen waits on, whose journal settles it.
    var sparkWithdrawal: SparkWithdrawalAttempt?
    var proofService: PaykitPaymentProofService = .shared
    var requestPinCheck: () async -> Bool = { false }
    /// False once another send took over, whose amount this payment must not change.
    var ownsSend: () -> Bool = { true }
    @Binding var navigationPath: [SendRoute]

    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var activityList: ActivityListViewModel
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var settings: SettingsViewModel
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @ObservedObject private var onchain = OnchainReadinessSource.shared
    @State private var scanHold: UUID?

    @State private var foundActivity: Activity?
    @State private var onchainAttempt: OnchainSendAttempt?
    @State private var onchainStateUnavailable = false
    @State private var ordinarySendResolved = false
    @State private var localFollowupUnavailable = false
    @State private var refreshingOrdinaryOutcome = false
    @State private var showingRetryConfirmation = false
    @State private var retryFeeRate = ""
    /// The rate of the earlier tries when the dialog offered a higher one. It does not follow what is typed.
    @State private var raisedFeeRate: UInt32?
    @State private var refusedRetry: RefusedRetry?
    /// The lowest rate the wallet named for a retry of `attemptId`, asked when the dialog opens.
    @State private var namedRetryRate: (attemptId: UUID, rate: UInt64)?
    /// The wallet is asked for the rate a retry starts from.
    @State private var findingRetryRate = false
    @State private var retryingOnchain = false
    @State private var pendingOnchainProof: PendingPaykitPaymentProof?
    @State private var retryApprovalMessage: String?
    @State private var retryApprovalTitle = t("wallet__onchain_retry_original")
    @State private var retryApprovalContinuation: CheckedContinuation<Bool, Never>?
    @State private var abandonableAttempt: OnchainSendAttempt?
    @State private var isSparkExitFunding = false
    /// A confirmed transaction that is not the payment spent one of its coins: ending it sends nothing.
    @State private var coinsSpentElsewhere = false
    /// Some coins of the payment are missing, and those that are left can cancel it.
    @State private var isCoinMissing = false
    /// The payment whose cancel with the coins that were left is out and in no block yet, so either of the two can win.
    @State private var cancelWaiting: OnchainSendAttempt?
    @State private var offerRound = 0
    @State private var showingAbandonConfirmation = false
    @State private var abandoningOnchain = false
    @State private var isAuthenticatingRecovery = false
    @State private var paymentReview: UUID?

    private var isReviewingRecovery: Bool {
        Self.isReviewingRecovery(
            scenePhase: scenePhase,
            showingRetryConfirmation: showingRetryConfirmation,
            retryApprovalMessage: retryApprovalMessage,
            showingAbandonConfirmation: showingAbandonConfirmation,
            isAuthenticatingRecovery: isAuthenticatingRecovery
        )
    }

    static func isReviewingRecovery(
        scenePhase: ScenePhase,
        showingRetryConfirmation: Bool,
        retryApprovalMessage: String?,
        showingAbandonConfirmation: Bool,
        isAuthenticatingRecovery: Bool
    ) -> Bool {
        scenePhase != .background &&
            (showingRetryConfirmation || retryApprovalMessage != nil || showingAbandonConfirmation || isAuthenticatingRecovery)
    }

    private func updatePaymentReview(_ reviewing: Bool) {
        if reviewing, paymentReview == nil {
            paymentReview = PaykitPaymentActivity.shared.beginReview()
        } else if !reviewing, let paymentReview {
            PaykitPaymentActivity.shared.endReview(paymentReview)
            self.paymentReview = nil
        }
    }

    private var pendingHardwareWalletId: String? {
        hardwareWalletId ?? pendingOnchainProof?.onchainWalletId.flatMap { $0 == WalletScope.default ? nil : $0 }
    }

    private var currentRefusal: RefusedRetry? {
        refusedRetry.flatMap { $0.attemptId == onchainAttempt?.id ? $0 : nil }
    }

    /// The lowest rate the wallet named for a retry, when it refused one or was asked.
    private var lowestRetryRate: UInt64? {
        let named = namedRetryRate.flatMap { $0.attemptId == onchainAttempt?.id ? $0.rate : nil }
        return [currentRefusal?.refusal.minFeeRate, named].compactMap { $0 }.max()
    }

    private var pendingAmountSats: UInt64? {
        if let sparkWithdrawal {
            return sparkWithdrawal.amountSats
        }
        return pendingHardwareWalletId == nil ? onchainAttempt?.settledAmountSats ?? pendingOnchainProof?.onchainAmountSats ?? wallet
            .sendAmountSats : pendingOnchainProof?.onchainAmountSats
    }

    private var pendingTransactionId: String? {
        pendingHardwareWalletId == nil ? onchainAttempt?.txid ?? pendingOnchainProof?.paymentIdentifier : pendingOnchainProof?
            .paymentIdentifier ?? hardwareTransactionId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__send_pending"), showBackButton: false)

            if let sendAmountSats = pendingAmountSats {
                if onchainAttempt?.requestId == nil, onchainAttempt != nil, ordinaryPendingContext?.isOwnPayment != true {
                    BodySSBText(t("wallet__onchain_earlier_payment"))
                        .accessibilityIdentifier("EarlierOnchainPayment")
                }
                MoneyStack(sats: Int(sendAmountSats), showSymbol: true)
                    .padding(.bottom, 32)
            }

            if paymentHash == nil {
                BodyMText(onchainPendingMessage)
                    .fixedSize(horizontal: false, vertical: true)
                if let txid = pendingTransactionId {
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

            if let refused = currentRefusal, refused.refusal.earlierTxid != nil, !ordinarySendResolved {
                BodyMText(refused.refusal.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("RetryRefusedForEarlierPayment")
                    .padding(.bottom, 16)
                if let earlier = refused.earlier {
                    CustomButton(title: t("wallet__send_dropped_prompt_view"), variant: .secondary) {
                        navigation.navigate(.activityDetail(earlier))
                        sheets.hideSheet()
                    }
                    .accessibilityIdentifier("ViewEarlierPayment")
                    .padding(.bottom, 16)
                }
            }

            if pendingHardwareWalletId == nil,
               Self.offersRetry(
                   onchainAttempt, isSparkExitFunding: isSparkExitFunding, releaseOffered: abandonableAttempt != nil,
                   coinsSpentElsewhere: coinsSpentElsewhere, refusal: currentRefusal.flatMap { $0.isEarlierOpen ? $0.refusal : nil }
               ),
               !ordinarySendResolved, !onchainStateUnavailable, cancelWaiting == nil
            {
                CustomButton(
                    title: t("wallet__onchain_retry_original"), variant: .secondary,
                    isDisabled: retryingOnchain || abandoningOnchain || findingRetryRate
                ) {
                    // A second tap while the wallet is asked does nothing
                    guard !findingRetryRate else { return }
                    let asked = onchainAttempt?.id
                    await findRetryRate()
                    // The payment can have ended meanwhile
                    guard asked != nil, asked == onchainAttempt?.id, onchainAttempt?.canRetrySamePayment == true, !ordinarySendResolved
                    else { return }
                    let (minimum, open) = (lowestRetryRate, OnchainOpenPayments.shared.list)
                    retryFeeRate = String(Self.retryFeeRate(onchainAttempt, refusedMinimum: minimum, openPayments: open))
                    raisedFeeRate = Self.raisedFeeRate(onchainAttempt, refusedMinimum: minimum, openPayments: open)
                    showingRetryConfirmation = true
                }
                .accessibilityIdentifier("RetryOriginalOnchainPayment")
                .padding(.bottom, 16)
            }

            if abandonableAttempt != nil, pendingHardwareWalletId == nil, !ordinarySendResolved {
                CustomButton(title: abandonTitle, variant: .secondary, isDisabled: abandoningOnchain || retryingOnchain || findingRetryRate) {
                    // The offer can be older than the last sync, and the note says why it can be cancelled
                    let offered = abandonableAttempt?.id
                    await refreshCancelOffer()
                    showingAbandonConfirmation = offered != nil && abandonableAttempt?.id == offered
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
            TextField(t("wallet__onchain_retry_fee"), text: $retryFeeRate).keyboardType(.numberPad)
            Button(t("common__cancel"), role: .cancel) {}
            Button(t("common__continue")) {
                guard let rate = UInt32(retryFeeRate), rate > 0, rate <= Self.maxRetryFeeRate else {
                    app.toast(type: .warning, title: Self.invalidRetryFeeText(max: Self.maxRetryFeeRate))
                    return
                }
                Task { await retryOriginalPayment(feeRate: rate) }
            }
            .disabled(UInt32(retryFeeRate).map { $0 > 0 && $0 <= Self.maxRetryFeeRate } != true)
        } message: {
            Text(onchainAttempt.map { Self.retryNote($0, isSparkExitFunding: isSparkExitFunding, raisedFeeRate: raisedFeeRate) } ?? "")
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
        .alert(abandonTitle, isPresented: $showingAbandonConfirmation) {
            Button(t("common__cancel"), role: .cancel) {}
            Button(t("common__continue")) {
                Task { await abandonExpiredPayment() }
            }
        } message: {
            Text(t(Self.abandonNoteKey(
                abandonableAttempt, coinsSpentElsewhere: coinsSpentElsewhere, isCoinMissing: isCoinMissing
            )))
        }
        .onChange(of: isReviewingRecovery, initial: true) { _, reviewing in
            updatePaymentReview(reviewing)
        }
        .onChange(of: abandonableAttempt != nil, initial: true) { _, isOffered in
            // The scan that makes the wallet ready is not held back: it is what makes the cancel possible
            releaseScanHold()
            if isOffered {
                scanHold = onchain.requests.holdScan(.cancel)
            }
        }
        .onChange(of: coinsSpentElsewhere && onchain.current.isViewComplete && !showingAbandonConfirmation) { _, canTell in
            // What was read before, or while the dialog was open, changed nothing
            if canTell {
                Task { await refreshCancelOffer() }
            }
        }
        .keepsScreenAwake(abandonableAttempt != nil && onchain.current.cancelRefusal != nil)
        .onDisappear {
            releaseScanHold()
            finishRetryApproval(false)
            updatePaymentReview(false)
        }
        .navigationBarHidden(true)
        .allowSwipeBack(false)
        .padding(.horizontal, 16)
        .sheetBackground()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            if paymentHash == nil {
                if let requestId = paykitPaymentRequestId {
                    if let identity = hardwarePaymentIdentity ?? pubkyProfile.publicKey {
                        do {
                            pendingOnchainProof = try await proofService.pendingOnchainPayment(requestId: requestId, identity: identity)
                        } catch { onchainStateUnavailable = true }
                    } else {
                        onchainStateUnavailable = true
                    }
                }
                if let walletId = pendingHardwareWalletId {
                    if let proofWalletId = pendingOnchainProof?.onchainWalletId, proofWalletId != walletId {
                        onchainStateUnavailable = true
                    }
                    if let expected = hardwareTransactionId, let stored = pendingOnchainProof?.paymentIdentifier,
                       expected.caseInsensitiveCompare(stored) != .orderedSame
                    {
                        onchainStateUnavailable = true
                    }
                    if !onchainStateUnavailable, let txid = pendingTransactionId,
                       let activity = try? await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
                    {
                        foundActivity = .onchain(activity)
                    }
                    if !onchainStateUnavailable, let requestId = paykitPaymentRequestId,
                       let identity = hardwarePaymentIdentity ?? pendingOnchainProof?.identity,
                       let txid = pendingTransactionId,
                       let resolution = await proofService.resolvedHardwarePayment(
                           requestId: requestId,
                           identity: identity,
                           walletId: walletId,
                           txid: txid
                       )
                    {
                        applyOnchainPaymentResolution(resolution)
                    }
                } else if !onchainStateUnavailable, Self.readsNodeOnchainAttempts(sparkWithdrawal: sparkWithdrawal) {
                    do {
                        let loaded = try await Self.loadOrdinaryPending(
                            using: attemptService, context: ordinaryPendingContext,
                            walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex),
                            isOrdinary: paykitPaymentRequestId == nil
                        )
                        if let attempt = loaded.attempt {
                            isSparkExitFunding = await proofService.isSparkExitFunding(attempt)
                        }
                        onchainAttempt = loaded.attempt
                        if onchainAttempt?.requestId != paykitPaymentRequestId {
                            onchainAttempt = nil
                            onchainStateUnavailable = true
                        }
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
                        if let requestId = paykitPaymentRequestId, let identity = pendingOnchainProof?.identity ?? pubkyProfile.publicKey,
                           let resolution = await proofService.resolvedOnchainPayment(
                               requestId: requestId, identity: identity, context: ordinaryPendingContext
                           )
                        {
                            applyOnchainPaymentResolution(resolution)
                        }
                    } catch { onchainStateUnavailable = true }
                }
            }
            applyPendingResolutionIfNeeded(app.sendSheetPendingResolution)
            await searchForActivity()
            // Completion events are one-shot. Keep the visible original operation in sync
            // with its durable result even when an event preceded subscription or initialization.
            while paymentHash == nil, paykitPaymentRequestId == nil, pendingHardwareWalletId == nil, sparkWithdrawal == nil,
                  !ordinarySendResolved, !Task.isCancelled
            {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                await refreshVisibleOrdinaryOutcome()
            }
        }
        .task(id: offerRound) {
            // The request can end, or a failed check recover, while this screen stays open.
            while paymentHash == nil, abandonableAttempt == nil, Self.readsNodeOnchainAttempts(sparkWithdrawal: sparkWithdrawal),
                  !Task.isCancelled
            {
                if pendingHardwareWalletId == nil {
                    guard await loadAbandonableAttempt() else { return }
                }
                guard abandonableAttempt == nil else { return }
                do { try await Task.sleep(for: .seconds(cancelWaiting == nil ? 30 : 2)) }
                catch { return }
            }
        }
        .onChange(of: app.sendSheetPendingResolution) { _, resolution in
            applyPendingResolutionIfNeeded(resolution)
        }
        .onReceive(activityList.activitiesChangedPublisher.receive(on: DispatchQueue.main)) { _ in
            Task {
                await refreshVisibleOrdinaryOutcome()
                await refreshCancelOffer()
            }
        }
        .onReceive(OnchainOpenPayments.shared.publisher.receive(on: DispatchQueue.main)) { openPayments in
            Task { await refreshCancelOffer() }
            if refusedRetry?.stands(with: openPayments) == false {
                refusedRetry = nil
            }
        }
        .onReceive(OnchainSendAttemptService.localResolutionPublisher.receive(on: DispatchQueue.main)) { resolution in
            applyOrdinarySendResolution(resolution)
        }
        .onReceive(PaykitPaymentProofService.onchainPaymentResolutionPublisher.receive(on: DispatchQueue.main)) { resolution in
            applyOnchainPaymentResolution(resolution)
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

    private func applySparkWithdrawalResolution(_ resolution: SparkContactWithdrawalResolution) {
        guard !ordinarySendResolved, let attempt = sparkWithdrawal,
              let route = Self.sparkWithdrawalRoute(for: resolution, attempt: attempt)
        else { return }
        ordinarySendResolved = true
        navigationPath.append(route)
    }

    /// Why a retry of `attemptId` was refused.
    struct RefusedRetry {
        let attemptId: UUID
        let refusal: OnchainRefusal
        /// The activity of the payment that stands in its way.
        let earlier: Activity?
        /// Whether that payment was among the open ones, so that the list tells when it has ended.
        let isEarlierOpen: Bool

        init(attemptId: UUID, refusal: OnchainRefusal, earlier: Activity?, openPayments: [OnchainOpenPayment]) {
            self.attemptId = attemptId
            self.refusal = refusal
            self.earlier = earlier
            isEarlierOpen = Self.isEarlierOpen(refusal, openPayments)
        }

        /// The list is read again first: the refusal can name a payment that is open only since then.
        static func after(
            _ refusal: OnchainRefusal, of attemptId: UUID, earlier: Activity?, openPayments: OnchainOpenPayments = .shared
        ) async -> RefusedRetry {
            if refusal.earlierTxid != nil {
                await openPayments.refresh()
            }
            return RefusedRetry(attemptId: attemptId, refusal: refusal, earlier: earlier, openPayments: openPayments.list)
        }

        /// False once the payment that stood in the way has ended, so the retry can be tried again.
        func stands(with openPayments: [OnchainOpenPayment]) -> Bool {
            !isEarlierOpen || Self.isEarlierOpen(refusal, openPayments)
        }

        private static func isEarlierOpen(_ refusal: OnchainRefusal, _ openPayments: [OnchainOpenPayment]) -> Bool {
            guard let txid = refusal.earlierTxid?.lowercased() else { return false }
            return openPayments.contains { $0.txids.contains(txid) }
        }
    }

    /// Whether "Retry original payment" shows: for a Spark exit's funding only while its release is not offered, so the
    /// exit no longer needing it shows the release in its place. The retry itself checks the exit again before dispatch.
    /// Nor beside the removal of a payment that can never confirm, because its coins were spent elsewhere or are gone,
    /// nor after a `refusal` for another payment, which has to be dealt with first.
    static func offersRetry(
        _ attempt: OnchainSendAttempt?, isSparkExitFunding: Bool, releaseOffered: Bool, coinsSpentElsewhere: Bool = false,
        refusal: OnchainRefusal? = nil
    ) -> Bool {
        guard refusal?.earlierTxid == nil, !(coinsSpentElsewhere && releaseOffered) else { return false }
        return attempt?.canRetrySamePayment == true && !(isSparkExitFunding && (releaseOffered || attempt?.releaseApproved == true))
    }

    static func abandonNoteKey(_ attempt: OnchainSendAttempt?, coinsSpentElsewhere: Bool = false, isCoinMissing: Bool = false) -> String {
        if coinsSpentElsewhere {
            return "wallet__onchain_abandon_spent_note"
        }
        if isCoinMissing {
            return "wallet__onchain_cancel_left_note"
        }
        if attempt?.isBlocktankFunding == true {
            return "wallet__onchain_abandon_transfer_note"
        }
        return attempt?.mayFundSparkExit == true ? "wallet__onchain_abandon_exit_note" : "wallet__onchain_abandon_note"
    }

    /// Whether the screen reads the node wallet's on-chain send attempts: never for a Spark withdrawal, which creates
    /// none, so an unrelated unresolved send never shows as this one; its journal settles it instead.
    static func readsNodeOnchainAttempts(sparkWithdrawal: SparkWithdrawalAttempt?) -> Bool {
        sparkWithdrawal == nil
    }

    /// Where the journal's close takes the screen waiting on `attempt`: a success once Spark sent it, a failure that can
    /// be tried again once it never did, and nowhere for another withdrawal.
    static func sparkWithdrawalRoute(for resolution: SparkContactWithdrawalResolution, attempt: SparkWithdrawalAttempt) -> SendRoute? {
        guard resolution.attempt == attempt else { return nil }
        if let txId = resolution.txId {
            return .success(paymentId: txId)
        }
        return .failure(SendFailureContext(
            error: AppError(message: "wallet__payment_failed_description", debugMessage: "Spark never sent the contact withdrawal"),
            retryRoute: .confirm
        ))
    }

    /// Asks the wallet whether the rate the retry starts from is enough, and keeps the one it names. It is asked once, and
    /// the dialog does not wait longer than `retryRateWait` for it.
    @MainActor
    private func findRetryRate() async {
        guard let attempt = onchainAttempt else { return }
        findingRetryRate = true
        defer { findingRetryRate = false }
        let start = Self.retryFeeRate(attempt, refusedMinimum: lowestRetryRate, openPayments: OnchainOpenPayments.shared.list)
        // Goes on when the screen is left, as the wallet holds coins until it has answered
        let answer = Task {
            let mayPayLess = await !proofService.isSparkExitFunding(attempt)
            return await attemptService.namedRetryFeeRate(
                using: OnchainWallets.sending, attempt: attempt, satsPerVbyte: start, mayPayLess: mayPayLess
            )
        }
        if let named = await answer.value(within: Self.retryRateWait) ?? nil {
            namedRetryRate = (attempt.id, max(named, lowestRetryRate ?? 0))
        }
    }

    @MainActor
    private func retryOriginalPayment(feeRate: UInt32) async {
        guard !ordinarySendResolved, !retryingOnchain, let original = onchainAttempt, original.canRetrySamePayment else { return }
        retryingOnchain = true
        defer { retryingOnchain = false }
        let context = OnchainSendPendingContext(attemptId: original.id, walletId: original.walletId, txid: original.txid)
        // A Spark exit needs the amount it asked for. Asked again here, as the exit may have started to need it since
        let mayPayLess = await !proofService.isSparkExitFunding(original)
        do {
            try OnchainSendAgain(open: original).checkOrder()
            let maxFee = await SendFeeCustom.highestRate(limit: wallet.getFeeLimits().maxFee, named: lowestRetryRate)
            guard feeRate > 0, feeRate <= maxFee else {
                app.toast(type: .warning, title: Self.invalidRetryFeeText(max: maxFee))
                return
            }
            let result = try await OnchainSendAgain.retry(
                original,
                check: { try await $0.authorize(isApproved: $1, requests: paymentRequests, proofs: proofService) },
                authenticate: {
                    guard settings.requirePinForPayments && settings.pinEnabled else { return }
                    if settings.useBiometrics && BiometricAuth.isAvailable {
                        isAuthenticatingRecovery = true
                        defer { isAuthenticatingRecovery = false }
                        guard case .success = await BiometricAuth.authenticate() else { throw CancellationError() }
                    } else {
                        guard await requestPinCheck() else { throw CancellationError() }
                    }
                },
                send: { paymentDeadline, authorize in
                    try await attemptService.retrySamePayment(
                        using: OnchainWallets.sending, context: context, satsPerVbyte: feeRate, paymentDeadline: paymentDeadline,
                        mayPayLess: mayPayLess,
                        approvePrepared: { prepared in
                            guard let fee = prepared.miningFeeSats else { throw OnchainSendAttemptError.retryUnavailable }
                            let message = Self.retryApprovalText(prepared, address: original.address, feeSats: fee)
                            guard await requestRetryApproval(message) else { throw CancellationError() }
                            if let usd = currency.convert(sats: fee, to: "USD"), usd.value > 10 {
                                guard await requestRetryApproval(t("wallet__send_dialog4")) else { throw CancellationError() }
                            }
                            if fee > prepared.recipientAmountSats / 2 {
                                guard await requestRetryApproval(t("wallet__send_dialog3")) else { throw CancellationError() }
                            }
                        },
                        authorize: { attempt, _ in try await authorize(attempt) }
                    )
                }
            )
            let proofPriority: PaykitSdkOperationLock.Priority =
                if case .accepted = result, original.walletId == OnchainSendAttemptService.walletId(index: 0) {
                    .interactive
                } else {
                    .ordered
                }
            try await refreshOriginalOutcome(context: context, proofPriority: proofPriority)
        } catch is OnchainSendAgain.TransferUnavailable {
            Logger.warn("Stopped a retry of a transfer to spending: transfers are unavailable", context: "SendPendingScreen")
            sheets.showSheet(.transferUnavailable)
        } catch is CancellationError {
            // A positive original observation may have won while authentication awaited.
            try? await refreshOriginalOutcome(context: context)
        } catch {
            if let refusal = (error as? OnchainSendAttemptError)?.retryRefusal {
                var earlier: OnchainActivity?
                if let txid = refusal.earlierTxid {
                    earlier = try? await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid)
                }
                refusedRetry = await .after(refusal, of: original.id, earlier: earlier.map(Activity.onchain))
            }
            try? await refreshOriginalOutcome(context: context)
            app.toast(type: .error, title: t("common__error"), description: Self.retryRefusalText(error, readiness: onchain.current))
        }
    }

    private func releaseScanHold() {
        guard let scanHold else { return }
        onchain.requests.releaseScan(scanHold)
        self.scanHold = nil
    }

    /// What the dialog that asks for the fee rate says: whether the amount can change, why the rate is higher than before,
    /// and what the payment pays now.
    static func retryNote(_ attempt: OnchainSendAttempt, isSparkExitFunding: Bool, raisedFeeRate: UInt32? = nil) -> String {
        let canPayLess = attempt.isMaxAmount && !attempt.hasFixedAmount && !isSparkExitFunding
        let texts = [
            t(canPayLess ? "wallet__onchain_retry_max_note" : "wallet__onchain_retry_note"),
            raisedFeeRate.map { t("wallet__send_retry_higher_fee", variables: ["rate": String($0)]) },
            attempt.address + "\n" + CurrencyFormatter.formatSats(attempt.settledAmountSats),
        ]
        return texts.compactMap { $0 }.joined(separator: "\n\n")
    }

    /// What the user approves before a retry is sent. Another amount than the newest transaction pays is named with it.
    static func retryApprovalText(_ prepared: PreparedOnchainSend, address: String, feeSats: UInt64) -> String {
        let amount = CurrencyFormatter.formatSats(prepared.recipientAmountSats)
        var lines = [address, amount]
        if let previous = prepared.insteadOfSats {
            lines.append(t(
                "wallet__send_retry_smaller_amount",
                variables: ["amount": "₿ \(amount)", "previous": "₿ \(CurrencyFormatter.formatSats(previous))"]
            ))
        }
        if prepared.isAmountUnchecked {
            lines.append(t("wallet__send_amount_changed_title"))
        }
        lines.append(t("wallet__send_fee_total", variables: ["feeSats": String(feeSats)]))
        return lines.joined(separator: "\n")
    }

    private static let maxRetryFeeRate: UInt32 = 999
    private static let retryRateWait: Duration = .seconds(3)

    /// The rate a retry is offered at. The wallet builds it only above every earlier transaction of the payment, and
    /// names the rate when that is not enough. A send of everything has no coins left for a higher fee, so it starts from
    /// its own rate until a later version, which pays less, went out at a higher one.
    /// A dropped transaction is offered at its own rate, at which it is sent again as it is.
    static func retryFeeRate(_ attempt: OnchainSendAttempt?, refusedMinimum: UInt64?, openPayments: [OnchainOpenPayment]) -> UInt32 {
        guard let attempt, let recovery = attempt.recoveryContext, let earlier = earlierFeeRate(attempt, openPayments: openPayments)
        else { return 1 }
        let staysAtRate = earlier.isDropped || (attempt.isMaxAmount && earlier.rate == recovery.satsPerVbyte)
        let next = UInt64(earlier.rate) + (staysAtRate ? 0 : 1)
        return UInt32(min(max(next, refusedMinimum ?? 0), UInt64(maxRetryFeeRate)))
    }

    /// The rate of the earlier tries, when a retry is offered at a higher one.
    static func raisedFeeRate(_ attempt: OnchainSendAttempt?, refusedMinimum: UInt64?, openPayments: [OnchainOpenPayment]) -> UInt32? {
        guard let attempt, let earlier = earlierFeeRate(attempt, openPayments: openPayments) else { return nil }
        let offered = retryFeeRate(attempt, refusedMinimum: refusedMinimum, openPayments: openPayments)
        return offered > earlier.rate ? earlier.rate : nil
    }

    /// The rate of the newest transaction when the network dropped it, else the highest of all.
    private static func earlierFeeRate(
        _ attempt: OnchainSendAttempt, openPayments: [OnchainOpenPayment]
    ) -> (rate: UInt32, isDropped: Bool)? {
        guard let recovery = attempt.recoveryContext else { return nil }
        if let open = openPayments.first(where: { !attempt.candidateTxids.isDisjoint(with: $0.txids) }), open.state == .dropped,
           let ownRate = recovery.feeRate(for: open.txid)
        {
            return (ownRate, true)
        }
        return (max(recovery.satsPerVbyte, recovery.candidateFeeRates?.values.max() ?? 0), false)
    }

    private static func invalidRetryFeeText(max: UInt32) -> String {
        t("wallet__onchain_retry_invalid_fee", variables: ["max": String(max)])
    }

    /// Why a retry was not sent. It never says that nothing was sent: the first payment may still go through.
    static func retryRefusalText(_ error: Error, readiness: OnchainReadiness) -> String {
        if let refusal = readiness.sendRefusal {
            return refusal
        }
        if let refusal = (error as? OnchainSendAttemptError)?.retryRefusal {
            return readiness.refusal(refusal.text)
        }
        if case OnchainSendAttemptError.preDispatch = error {
            return readiness.refusal(t("wallet__send_retry_not_sent"))
        }
        if case OnchainSendAttemptError.retryConstruction = error {
            return readiness.refusal(error.localizedDescription)
        }
        return OnchainError.of(error) != nil ? OnchainSendAttemptError.retryUnavailable.localizedDescription : AppViewModel
            .toastDescription(for: error)
    }

    /// Reads an offered cancel again, which can rest on a coin that was missing and is back.
    @MainActor
    private func refreshCancelOffer() async {
        guard !showingAbandonConfirmation, !abandoningOnchain,
              Self.readsOfferAgain(isOffered: abandonableAttempt != nil, readiness: onchain.current)
        else { return }
        let checksAgain = await loadAbandonableAttempt()
        if checksAgain, abandonableAttempt == nil {
            offerRound += 1
        }
    }

    /// While savings are not ready the wallet cannot tell whether a coin is missing, so the offer stays as it was.
    static func readsOfferAgain(isOffered: Bool, readiness: OnchainReadiness) -> Bool {
        isOffered && readiness.cancelRefusal == nil
    }

    /// Whether the removal of a payment that can never confirm stays offered: a look that failed (`isSpent` is nil), or one
    /// at an incomplete view, does not tell that the coins are back.
    static func keepsRemoval(isOffered: Bool, isSpent: Bool?, readiness: OnchainReadiness) -> Bool {
        guard isOffered, isSpent != true else { return false }
        return isSpent == nil || !readiness.isViewComplete
    }

    /// Returns whether to check again later. Transfers do not come back once unavailable, so one check decides a
    /// Blocktank funding.
    @MainActor
    private func loadAbandonableAttempt() async -> Bool {
        if let cancelWaiting, await hasEnded(cancelWaiting) {
            return false
        }
        let current: OnchainSendAttempt?
        do { current = try await attemptService.blockingAttempt() }
        catch { return true }
        guard let attempt = current else {
            abandonableAttempt = nil
            return true
        }
        let sending = OnchainWallets.sending
        // One search of the wallet per refresh
        let isSpent = try? await OnchainSendAttemptService.isSpentWithoutPayment(attempt, wallet: sending)
        let isRemovalOffered = coinsSpentElsewhere && abandonableAttempt?.id == attempt.id
        guard !Self.keepsRemoval(isOffered: isRemovalOffered, isSpent: isSpent, readiness: onchain.current) else { return true }
        let spentElsewhere = isSpent == true
        // The cancel this phone sent is in a block: nothing is left to ask
        if spentElsewhere, attempt.releaseWaitsForBlock == true {
            guard await proofService.endConfirmedCancel(wallet: sending) else { return true }
            showCancelled()
            return false
        }
        let isWaiting = spentElsewhere ? false : await OnchainSendAttemptService.isReleaseWaiting(attempt, wallet: sending)
        let offer = isWaiting ? nil : await proofService.onchainCancelOffer(attempt, coinsSpentElsewhere: spentElsewhere, wallet: sending)
        // What the user is asked, or approved, does not change under the dialog
        guard !showingAbandonConfirmation, !abandoningOnchain else { return true }
        if isWaiting {
            cancelWaiting = attempt
            abandonableAttempt = nil
            return true
        }
        cancelWaiting = nil
        coinsSpentElsewhere = spentElsewhere
        isCoinMissing = offer == .coinMissing
        abandonableAttempt = offer == nil ? nil : attempt
        return !attempt.isBlocktankFunding
    }

    private var abandonTitle: String {
        t(isCoinMissing ? "wallet__onchain_cancel_left" : "wallet__onchain_abandon")
    }

    /// Whether the payment whose cancel was waited for has ended, either way.
    @MainActor
    private func hasEnded(_ waiting: OnchainSendAttempt) async -> Bool {
        guard !ordinarySendResolved else { return true }
        do {
            let current = try await attemptService.journalAttempt()
            guard let current, current.id == waiting.id else {
                showCancelled()
                return true
            }
            guard current.status == .accepted else { return false }
            tellCancelLost()
            return true
        } catch {
            return false
        }
    }

    @MainActor
    private func showCancelled() {
        cancelWaiting = nil
        abandonableAttempt = nil
        app.toast(type: .success, title: t(coinsSpentElsewhere ? "wallet__onchain_abandon_spent_done" : "wallet__onchain_abandon_done"))
        sheets.hideSheet()
    }

    /// Said only by the screen that showed the cancel waiting.
    @MainActor
    private func tellCancelLost() {
        guard cancelWaiting != nil else { return }
        cancelWaiting = nil
        app.toast(type: .info, title: t("wallet__onchain_cancel_lost"))
    }

    /// A cancel with the coins that were left ends nothing before it is in a block. Returns whether one is waited for now.
    @MainActor
    private func waitsForCancel(of attempt: OnchainSendAttempt) async -> Bool {
        guard let current = try? await attemptService.journalAttempt(), current.id == attempt.id, current.releaseWaitsForBlock == true
        else { return false }
        cancelWaiting = current
        isCoinMissing = false
        abandonableAttempt = nil
        offerRound += 1
        return true
    }

    @MainActor
    private func abandonExpiredPayment() async {
        guard !abandoningOnchain, let attempt = abandonableAttempt else { return }
        if let refusal = onchain.current.cancelRefusal {
            // Nothing is asked of the wallet: what it knows now cannot show that the payment never went out
            app.toast(type: .info, title: t("wallet__onchain_abandon"), description: refusal, accessibilityIdentifier: "CancelWaitsToast")
            return
        }
        abandoningOnchain = true
        defer { abandoningOnchain = false }
        do {
            // It can go on after the retry dialog opened, and holds the coins the cancel spends
            await attemptService.waitForRateLookup()
            try await proofService.abandonUnbroadcastOnchainPayment(
                context: OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid),
                wallet: OnchainWallets.sending,
                approveRelease: { prepared in
                    guard let fee = prepared.miningFeeSats else { throw OnchainSendAttemptError.retryUnavailable }
                    retryApprovalTitle = abandonTitle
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
            guard await !waitsForCancel(of: attempt) else { return }
            showCancelled()
        } catch is CancellationError {
            return
        } catch OnchainSendAbandonError.releasePending {
            // Its outcome is not known: it can win, so nothing else is offered until that is read
            guard await !waitsForCancel(of: attempt) else { return }
            app.toast(type: .info, title: t("wallet__onchain_abandon_pending"))
        } catch {
            Logger.warn("Could not release on-chain payment: \(error)", context: "SendPendingScreen")
            // A scan that began since: the payment stays as it is, and the server is not the reason
            if error is OnchainScanRunning {
                return app.toast(type: .info, title: t("wallet__onchain_abandon"), description: error.localizedDescription)
            }
            app.toast(error)
            // After a reorg the coins can be back, which the next look tells
            if coinsSpentElsewhere {
                Task { await refreshCancelOffer() }
            }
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
    private func refreshOriginalOutcome(
        context: OnchainSendPendingContext, proofPriority: PaykitSdkOperationLock.Priority = .ordered
    ) async throws {
        // The wallet may know what became of the payment before any of its events arrives.
        _ = try? await attemptService.settle(using: OnchainWallets.sending)
        onchainAttempt = try await attemptService.pendingAttempt(context: context)
        guard let original = onchainAttempt, original.status == .accepted, original.txid != nil else { return }
        if original.provesRequest, let requestId = original.requestId {
            if proofPriority == .ordered {
                await proofService.reconcile()
            }
            if let payer = original.recoveryContext?.paymentIdentity,
               let resolution = await proofService.resolvedOnchainPayment(
                   requestId: requestId, identity: payer, context: context, priority: proofPriority
               )
            {
                applyOnchainPaymentResolution(resolution)
            }
        } else if original.orderId != nil {
            if let resolution = try await wallet.resolvedAcceptedOnchainTransfer(context: context, attempts: attemptService) {
                applyOrdinarySendResolution(resolution)
            }
        } else if let resolution = try await attemptService.resumeAcceptedOrdinarySend(walletId: original.walletId, pendingContext: context) {
            applyOrdinarySendResolution(resolution)
        }
    }

    private func applyOnchainPaymentResolution(_ resolution: PaykitOnchainPaymentResolution) {
        guard !ordinarySendResolved, resolution.requestId == paykitPaymentRequestId,
              let identity = pubkyProfile.publicKey,
              PubkyPublicKeyFormat.matches(resolution.identity, identity)
        else { return }
        if pendingHardwareWalletId == nil, let attempt = onchainAttempt {
            guard attempt.requestId == resolution.requestId, attempt.containsCandidate(resolution.transactionId),
                  attempt.recoveryContext?.paymentIdentity == nil ||
                  PubkyPublicKeyFormat.matches(attempt.recoveryContext?.paymentIdentity, resolution.identity)
            else { return }
        }
        if let walletId = pendingHardwareWalletId {
            guard resolution.walletId == walletId,
                  hardwareTransactionId == nil || hardwareTransactionId?.caseInsensitiveCompare(resolution.transactionId) == .orderedSame,
                  let txid = pendingTransactionId,
                  txid.caseInsensitiveCompare(resolution.transactionId) == .orderedSame,
                  PubkyPublicKeyFormat.matches(resolution.identity, hardwarePaymentIdentity ?? pendingOnchainProof?.identity)
            else { return }
        }
        ordinarySendResolved = true
        tellCancelLost()
        app.prepareResolvedOnchainContactContext(resolution, isHardware: pendingHardwareWalletId != nil)
        navigationPath.append(.recoveredSuccess(
            paymentId: resolution.transactionId, walletId: resolution.walletId, requestId: resolution.requestId
        ))
        Task {
            await proofService.consumeOnchainPaymentResolution(resolution, activeIdentity: pubkyProfile.publicKey)
        }
    }

    private var onchainPendingMessage: String {
        if sparkWithdrawal != nil {
            return t("wallet__onchain_unknown_pending")
        }
        if onchainStateUnavailable {
            return t("wallet__onchain_state_unavailable")
        }
        if pendingHardwareWalletId != nil {
            return t("wallet__onchain_hardware_pending")
        }
        if cancelWaiting != nil {
            return t("wallet__onchain_cancel_waiting")
        }
        switch onchainAttempt?.status {
        case .rejected:
            return t("wallet__onchain_rejected_pending", variables: ["reason": onchainAttempt?.rejectionReason ?? ""])
        case .unknown, .pending:
            return t("wallet__onchain_unknown_pending")
        case .accepted:
            if localFollowupUnavailable {
                return t("wallet__onchain_pending_followup_failed")
            }
            return t("wallet__onchain_pending_followup")
        case .none:
            return t("wallet__send_pending_note")
        }
    }

    static func loadOrdinaryPending(
        using service: OnchainSendAttemptService, context: OnchainSendPendingContext?,
        walletId: String, isOrdinary: Bool = true
    ) async throws -> (attempt: OnchainSendAttempt?, resolution: OnchainSendLocalResolution?, followupUnavailable: Bool) {
        let attempt: OnchainSendAttempt? = if let context {
            try await service.pendingAttempt(context: context)
        } else {
            try await service.unresolvedAttempt(walletId: walletId)
        }
        if isOrdinary, let attempt {
            do {
                let resolution = try await service.resumeAcceptedOrdinarySend(walletId: attempt.walletId, pendingContext: context)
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
        guard paymentHash == nil, paykitPaymentRequestId == nil, pendingHardwareWalletId == nil,
              !ordinarySendResolved, !refreshingOrdinaryOutcome, let original = onchainAttempt,
              original.requestId == nil
        else { return }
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
        guard paymentHash == nil, paykitPaymentRequestId == nil, !ordinarySendResolved,
              Self.matchesLocalResolution(resolution, attempt: onchainAttempt, context: ordinaryPendingContext,
                                          walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex))
        else { return }
        ordinarySendResolved = true
        tellCancelLost()
        foundActivity = .onchain(resolution.activity)
        onchainAttempt?.status = .accepted
        onchainAttempt?.localFollowupComplete = true
        if resolution.isSparkFunding {
            sheets.hideSheet(reason: "Recovered Spark funding")
            // An open Spending Confirm follows it at the chosen speed; otherwise leave the funding flow for home.
            if SparkFundingRecovery.pendingScreenGoesHome(confirmScreenOpen: SparkFundingRecovery.confirmScreenOpen) {
                navigation.reset()
            }
        } else if onchainAttempt?.orderId != nil {
            // A transfer goes on by itself. It is no payment to somebody, so no Sent screen follows
            sheets.hideSheet(reason: "Recovered transfer to spending")
            navigation.reset()
        } else {
            navigationPath.append(.recoveredSuccess(
                paymentId: resolution.activity.txId, walletId: resolution.activity.walletId, requestId: nil,
                isOwnPayment: ordinaryPendingContext?.isOwnPayment == true
            ))
        }
    }

    static func matchesLocalResolution(_ resolution: OnchainSendLocalResolution, attempt: OnchainSendAttempt?,
                                       context: OnchainSendPendingContext?, walletId: String) -> Bool
    {
        guard let attempt, attempt.requestId == nil, attempt.id == resolution.attemptId,
              attempt.walletId == resolution.walletId, resolution.walletId == (context?.walletId ?? walletId),
              context == nil || context?.attemptId == attempt.id,
              attempt.containsCandidate(resolution.txid),
              context?.txid == nil || attempt.containsCandidate(context?.txid)
        else { return false }
        return true
    }

    private func applyPendingResolutionIfNeeded(_ resolution: SendSheetPendingResolution?) {
        guard let paymentHash, let resolution, resolution.paymentHash == paymentHash else { return }
        app.consumeSendSheetPendingResolution(paymentHash: paymentHash)
        if resolution.success {
            Task { @MainActor in
                if retryRoute == .quickpay, ownsSend(), let feePaidSats = resolution.feePaidSats, let amountSats = wallet.sendAmountSats {
                    wallet.sendAmountSats = QuickPayLimits.amountWithFeeSats(
                        amountSats: amountSats,
                        feePaidSats: feePaidSats
                    )
                }
                await applyPendingContactContextIfNeeded()
                navigationPath.append(.success(paymentId: paymentHash))
            }
        } else {
            let contactPaymentContext = app.contactPaymentContext(forPendingPaymentHash: paymentHash) ?? app.contactPaymentContext
            app.consumeContactPaymentContext(forPendingPaymentHash: paymentHash)
            navigationPath.append(.failure(SendFailureContext(
                error: AppError(paymentFailureReason: resolution.failureReason),
                retryRoute: retryRoute,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: paymentRequest,
                contactPaymentContext: contactPaymentContext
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
            await applyPendingContactContextIfNeeded()
            let updatedActivity = try? await activityList.findActivity(byPaymentId: paymentHash)
            foundActivity = updatedActivity ?? activity
        } catch {
            Logger.warn("Could not find activity for pending payment \(paymentHash): \(error)")
        }
    }

    private func applyPendingContactContextIfNeeded() async {
        guard let paymentHash,
              let contactPublicKey = app.contactPaymentContext(forPendingPaymentHash: paymentHash)?.publicKey
        else {
            return
        }

        do {
            try await activityList.setContact(contactPublicKey, forPaymentId: paymentHash)
            app.consumeContactPaymentContext(forPendingPaymentHash: paymentHash)
        } catch {
            Logger.warn("Failed to set pending contact for payment \(paymentHash): \(error)", context: "SendPendingScreen")
        }
    }
}
