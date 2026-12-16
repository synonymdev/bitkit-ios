import Paykit
import SwiftUI

struct PaymentRequestSheetItem: SheetItem {
    let id: SheetID = .paymentRequest
    let size: SheetSize = .large
    let request: PaykitIncomingRequest
    let presentationID: UUID
}

/// The copy for each question Paykit asks before it pays a request.
enum PaymentRequestConfirmationCopy {
    static func messageKey(_ reason: PaykitPaymentConfirmation.Reason) -> String {
        switch reason {
        case let .mayBePaid(otherAppFailed, pendingAtMethod, unknown, _):
            if pendingAtMethod > 0 {
                "wallet__payment_request_still_pending"
            } else if otherAppFailed > 0, unknown == 0 {
                "wallet__payment_request_other_wallet_failed"
            } else {
                "wallet__payment_request_may_be_paid"
            }
        case .blocked: "wallet__payment_request_blocked"
        case .heldAfterRestore: "wallet__payment_request_held_after_restore"
        case .transfer: "wallet__payment_request_transfer"
        case .other: "wallet__payment_request_priced_by_rate"
        }
    }

    /// The question's keys, with a line more when the wallet can't verify its earlier payment history.
    static func messageKeys(_ reason: PaykitPaymentConfirmation.Reason) -> [String] {
        if case .mayBePaid(_, _, _, unverifiedHistory: true) = reason {
            return [messageKey(reason), "wallet__payment_request_unverified_history"]
        }
        return [messageKey(reason)]
    }
}

/// Opens the sheet for each new payable request once, when nothing else is on screen, at every trigger a feed read
/// included, as master does after each refresh. It runs one check at a time: a trigger while one runs asks for one more
/// run after it, so no trigger cancels a check or is dropped. Leaving the scene or a reset cancels it.
@Observable @MainActor
final class PaymentRequestPresenter {
    /// What a check reads live from the scene, never a snapshot taken when it started.
    struct Live<Session: Equatable> {
        /// The active Paykit session, if any; on a cold launch it can come after the wallet opened.
        var session: @MainActor () -> Session?
        var identity: @MainActor (Session) -> String
        /// The identity of the wallet's last complete feed read: before one under the session's identity, the stored
        /// requests may miss what arrived while the app was closed.
        var lastFeedReadIdentity: @MainActor () -> String?
        /// Everything else a payment request waits for, sheets included.
        var isReady: @MainActor () -> Bool
        var present: @MainActor (PaykitIncomingRequest) -> Void
    }

    /// How long a check waits for the wallet to open, the session to be active and a read under it before it gives up,
    /// and how often it looks again meanwhile.
    static let waitBound: Duration = .seconds(30)
    static let waitStep: Duration = .milliseconds(500)

    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private var rerunRequested = false
    private let host: PaykitRequestsHost
    private let shown: PaykitShownRequests
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        host: PaykitRequestsHost = PaykitWalletRequests.shared,
        shown: PaykitShownRequests = .keychain,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.shown = shown
        self.sleep = sleep
    }

    /// The first request nothing has paid yet that wasn't shown before. A request that may already be paid waits in the
    /// list, where the user opens it on purpose.
    static func next(_ requests: [PaykitIncomingRequest], shown: Set<RequestId>) -> PaykitIncomingRequest? {
        requests.first { $0.status == .payable && !shown.contains($0.id) }
    }

    /// Runs a check, or one more after the running one. Returns the check that covers this trigger, for tests.
    @discardableResult
    func presentIfReady(_ live: Live<some Equatable>) -> Task<Void, Never>? {
        if let check {
            rerunRequested = true
            return check
        }
        let task = Task { await self.runChecks(live) }
        check = task
        return task
    }

    /// The app left the foreground, the wipe gate rose or the scene went away: its check presents nothing.
    func sceneLeft() {
        check?.cancel()
        check = nil
        rerunRequested = false
    }

    /// A sign-out or identity switch: its check presents nothing. What each identity was shown stays with it.
    func reset() {
        sceneLeft()
    }

    private func runChecks(_ live: Live<some Equatable>) async {
        repeat {
            guard !Task.isCancelled else { return }
            rerunRequested = false
            await runCheck(live)
        } while rerunRequested && !Task.isCancelled
        if !Task.isCancelled {
            check = nil
        }
    }

    /// Presents only under the session it captured, still ready after the read, once a read under its identity brought
    /// the stored requests up to date: checked before reading them too, so what it reads always postdates that read. It
    /// waits a while for the wallet to open, the session and a read under it.
    private func runCheck(_ live: Live<some Equatable>) async {
        var waited: Duration = .zero
        while !Task.isCancelled {
            if let session = live.session(), PubkyPublicKeyFormat.matches(live.lastFeedReadIdentity(), live.identity(session)),
               let requests = try? await host.incomingRequests()
            {
                guard !Task.isCancelled else { return }
                let identity = live.identity(session)
                if live.session() == session, PubkyPublicKeyFormat.matches(live.lastFeedReadIdentity(), identity) {
                    // Only requests the wallet still lists are kept, as master prunes them.
                    let stored = shown.load(identity)
                    let kept = stored.intersection(requests.map(\.id))
                    if kept != stored {
                        shown.save(kept, identity)
                    }
                    // The sheet marks its request shown once it appears, so one that never came up opens later.
                    guard live.isReady(), let request = Self.next(requests, shown: kept) else { return }
                    live.present(request)
                    return
                }
            }
            // The wallet isn't open, or the session or a read under it isn't there yet.
            guard waited < Self.waitBound else { return }
            try? await sleep(Self.waitStep)
            waited += Self.waitStep
        }
    }
}

private enum PaymentRequestPayRoute: Hashable {
    case fee
}

/// Reviews an incoming request and pays it: the user picks spending or savings, and for savings the fee rate, or for a
/// USDT request reviews its fee cap, then Paykit pays through the wallet's method with that choice staged.
struct PaymentRequestSheet: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(UsdtWalletManager.self) private var usdt

    let config: PaymentRequestSheetItem
    var host: PaykitRequestsHost = PaykitWalletRequests.shared
    var shown: PaykitShownRequests = .keychain

    @State private var path: [PaymentRequestPayRoute] = []
    @State private var option: PaykitPaymentOption?
    @State private var speed: TransactionSpeed = .normal
    @State private var spendingOnchainFee: UInt64?
    /// The most a payment from savings pays in mining fees at each speed, quoted from the inputs coin selection picks.
    @State private var savingsFees: [TransactionSpeed: UInt64] = [:]
    @State private var usdtFeeCap: UInt64?
    @State private var authorization = PaymentAuthorization()
    @State private var isPaying = false
    /// False once the sheet is closed, so a payment authorized meanwhile is never sent.
    @State private var isShown = false
    @State private var isDeclining = false
    @State private var isEnablingUsdt = false
    @State private var question: PaykitPaymentConfirmation?
    @State private var confirmed: [PaymentRefusal] = []
    /// The plan the user reviewed and authorized; a confirmation pays it, not one a later fee estimate changed.
    @State private var reviewedPlan: PaykitPaymentPlan?

    private var request: PaykitIncomingRequest {
        config.request
    }

    /// A USDT request on a build without USDT: it can only be declined.
    private var isUsdtUnavailable: Bool {
        request.isUsdt && !Env.isUsdtEnabled
    }

    /// A USDT request while the user has USDT off: the sheet asks to turn it on, as Send does.
    private var isUsdtOff: Bool {
        request.isUsdt && Env.isUsdtEnabled && !settings.isUsdtEnabled
    }

    /// Whether the review can quote and pay: always for Bitcoin, for USDT once it is on and its balance was read.
    private var isReadyToQuote: Bool {
        !request.isUsdt || (settings.isUsdtEnabled && !isEnablingUsdt)
    }

    private var sats: UInt64? {
        request.sats ?? PaykitBitcoin.satsRoundedUp(request.amount)
    }

    private var contactName: String {
        contactsManager.shownName(request.payee)
    }

    private var feeRates: [UInt32]? {
        feeEstimatesManager.estimates.map { estimates in [TransactionSpeed.fast, .normal, .slow].map { $0.getFeeRate(from: estimates) } }
    }

    private var feeRate: UInt32? {
        feeEstimatesManager.estimates.map { speed.getFeeRate(from: $0) }
    }

    private func estimatedFee(_ speed: TransactionSpeed) -> UInt64? {
        savingsFees[speed]
    }

    private var plan: PaykitPaymentPlan? {
        if let units = request.usdtUnits {
            return usdtFeeCap.map { .usdt(units: units, feeCap: $0) }
        }
        return PaykitPaymentChoice.plan(
            sats: sats, option: option, satsPerVbyte: feeRate, savingsFeeSats: savingsFees[speed], spendingOnchainFeeSats: spendingOnchainFee
        )
    }

    var body: some View {
        Sheet(id: .paymentRequest, data: config) {
            NavigationStack(path: $path) {
                Group {
                    if isEnablingUsdt {
                        enablingUsdt
                    } else if isUsdtOff {
                        UsdtIntroContent(
                            isEnablePrompt: true,
                            onDecline: { sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "USDT left off") },
                            onEnable: { Task { await enableUsdt() } }
                        )
                    } else {
                        review
                    }
                }
                .navigationDestination(for: PaymentRequestPayRoute.self) { _ in
                    PaykitFeeSpeedView(speed: $speed, fee: estimatedFee) { path.removeLast() }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PaymentRequestSheet")
        .interactiveDismissDisabled(isPaying || isDeclining)
        .paymentAuthorization(authorization)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        // Opened from the list too: a request the user saw never opens on its own afterwards.
        .task(id: request.id) {
            if let identity = PaykitWalletService.openWalletIdentity {
                shown.markShown(request.id, identity: identity)
            }
        }
        .task(id: isReadyToQuote) {
            guard isReadyToQuote else { return }
            if let units = request.usdtUnits {
                do {
                    let feeCap = try await PaykitUsdtLiveRail.shared.feeCap(units: units)
                    guard !Task.isCancelled else { return }
                    usdtFeeCap = feeCap
                } catch is CancellationError {
                } catch {
                    // Without a reviewed fee cap the payment can't go out, so the user learns why Pay stays off.
                    Logger.warn("Failed to quote the USDT payment request fee: \(error)", context: "PaymentRequestSheet")
                    guard !Task.isCancelled else { return }
                    app.toast(type: .error, title: t("wallet__payment_request"), description: t("wallet__payment_request_refused"))
                }
                return
            }
            speed = PaykitPaymentChoice.pickerSpeed(settings.defaultTransactionSpeed)
            option = PaykitPaymentChoice.defaultOption(sats: sats, spendingSats: UInt64(max(wallet.maxSendLightningSats, 0)))
            await feeEstimatesManager.getEstimates()
        }
        // Quoted again once the wallet's address, Spark or a balance is ready, so a sheet shown right after launch gets one.
        .task(id: isReadyToQuote && request.usdtUnits == nil ? SpendingQuoteKey(sats: sats, wallet: wallet) : nil) {
            spendingOnchainFee = nil
            guard isReadyToQuote, request.usdtUnits == nil else { return }
            let fee = await PaykitPaymentChoice.spendingOnchainFeeSats(
                sats: sats ?? 0, lightningSats: UInt64(max(wallet.maxSendLightningSats, 0)), quoteAddress: wallet.onchainAddress
            )
            // A sheet closed meanwhile, or a quote for what changed since, keeps none.
            guard !Task.isCancelled else { return }
            spendingOnchainFee = fee
        }
        // Quoted apart from the spending quote, and again once the wallet's address or the fee estimates arrive.
        .task(id: SavingsQuoteKey(
            sats: request.usdtUnits == nil ? sats : nil, address: wallet.onchainAddress, rates: feeRates,
            isNodeRunning: wallet.nodeLifecycleState == .running, savingsSats: wallet.spendableOnchainBalanceSats
        )) {
            savingsFees = [:]
            guard request.usdtUnits == nil else { return }
            let savings = await quoteSavingsFees()
            guard !Task.isCancelled else { return }
            savingsFees = savings
        }
        .paykitConfirmation($question, onCancel: { confirmed = [] }) { refusal in
            confirmed.append(refusal)
            guard let reviewedPlan else { return }
            Task { await pay(reviewedPlan) }
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Paying a subscription's period accepts the subscription, so the sheet says it is one and how often it pays.
            SheetHeader(title: request.recurrence.map(SubscriptionFrequency.title) ?? t("wallet__payment_request"))

            VStack(alignment: .leading, spacing: 32) {
                VStack(alignment: .leading, spacing: 8) {
                    PaykitAmountText(amount: request.amount, size: .display)
                        .accessibilityIdentifier("PaymentRequestAmount")
                    if let recurrence = request.recurrence {
                        BodyMText(SubscriptionFrequency.cadence(recurrence), textColor: .white64)
                            .accessibilityIdentifier("PaymentRequestFrequency")
                    }
                }

                PaymentRequestSummary(
                    contactName: contactName,
                    note: request.note.isEmpty ? nil : request.note,
                    accentColor: request.isUsdt ? .usdtAccent : option?.color ?? .purpleAccent
                )

                if isUsdtUnavailable {
                    BodyMText(t("wallet__payment_request_usdt_unavailable"), textColor: .white64)
                        .accessibilityIdentifier("PaymentRequestUsdtUnavailable")
                } else if request.isUsdt {
                    if let usdtFeeCap {
                        UsdtDetailCell(title: t("wallet__activity_fee"), value: usdtExactAmount(usdtFeeCap), icon: "speed-normal")
                            .accessibilityIdentifier("PaymentRequestFee")
                    }
                } else {
                    PaykitPayFromPicker(option: $option, identifierPrefix: "PaymentRequest")
                        .disabled(isPaying || isDeclining)

                    if option == .savings {
                        PaykitFeeRow(speed: speed, fee: estimatedFee(speed), identifier: "PaymentRequestFee") { path.append(.fee) }
                            .disabled(isPaying || isDeclining)
                    } else if option == .spending, let spendingOnchainFee {
                        PaykitSpendingOnchainFeeRow(fee: spendingOnchainFee, identifier: "PaymentRequestSpendingOnchainFee")
                    }
                }
            }

            Spacer(minLength: 16)

            HStack(spacing: 16) {
                // A recurring request is declined from its card and cancelled from its detail; here a failed payment may
                // already have accepted it, so dismissing could cancel a subscription.
                if request.recurrence == nil {
                    CustomButton(
                        title: t("wallet__payment_request_dismiss"),
                        variant: .secondary,
                        isDisabled: isPaying,
                        isLoading: isDeclining
                    ) {
                        await decline()
                    }
                    .accessibilityIdentifier("PaymentRequestDecline")
                }

                if !isUsdtUnavailable {
                    CustomButton(
                        title: t("common__pay"),
                        isDisabled: plan == nil || isDeclining,
                        isLoading: isPaying
                    ) {
                        await authorizeAndPay()
                    }
                    .accessibilityIdentifier("PaymentRequestConfirmPay")
                }
            }
        }
        .padding(.horizontal, 16)
        .navigationBarHidden(true)
        .sheetBackground()
    }

    /// The same PIN or biometric check as any payment, when the user requires one. The sheet counts as paying from the
    /// check on, so a second tap starts nothing, and pays the plan the user reviewed.
    private func authorizeAndPay() async {
        guard let reviewed = plan, !isPaying else { return }
        let reviewedSpeed = speed
        confirmed = []
        isPaying = true
        let isAuthorized = await authorization.authorize(settings: settings)
        isPaying = false
        guard isAuthorized else { return }
        isPaying = true
        let recheck = await PaykitPaymentChoice.recheck(reviewed, speed: reviewedSpeed, quoteSavingsFees: { await quoteSavingsFees() })
        isPaying = false
        // The button's task outlives the sheet, so a sheet closed or hidden during Face ID, the PIN or the quote pays
        // nothing; a hide counts at once, before the sheet's dismiss animation ends.
        guard isShown, sheets.activeSheetConfiguration?.presentationID == config.presentationID else { return }
        switch recheck {
        case let .pay(plan):
            reviewedPlan = plan
            await pay(plan)
        case let .feeChanged(fee, fees):
            savingsFees = fees
            app.toast(
                type: .warning,
                title: t("wallet__send_fee_increased_title"),
                description: fee.map { currency.primaryAmountText(sats: $0) }
            )
        }
    }

    private func quoteSavingsFees() async -> [TransactionSpeed: UInt64] {
        await PaykitPaymentChoice.savingsFeesSats(
            sats: sats ?? 0, estimates: feeEstimatesManager.estimates, quoteAddress: wallet.onchainAddress
        )
    }

    /// Also reached from the confirmation alert, so it checks the sheet is still the one shown too.
    private func pay(_ plan: PaykitPaymentPlan) async {
        guard !isPaying, isShown, sheets.activeSheetConfiguration?.presentationID == config.presentationID else { return }
        isPaying = true
        defer { isPaying = false }
        do {
            // A recurring request pays only its current period; one without a due period has nothing to pay.
            let result = if request.recurrence != nil {
                try await host.payPeriod(of: request, plan: plan, confirmed: confirmed)
            } else {
                try await host.pay(request.id, plan: plan, confirmed: confirmed)
            }
            // A sheet closed meanwhile, as by a wipe or a sign-out, shows nothing more.
            guard isShown else { return }
            switch result {
            case let .outcome(outcome):
                // A paid or failed outcome is shown by the app's outcome effects; one still open is on its way.
                if PaykitOutcomeRank(outcome) == .open {
                    app.toast(type: .info, title: t("wallet__payment_request"), description: t("wallet__payment_request_on_its_way"))
                }
                sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Payment request paid")
            case .unknown:
                // Funds may have left: never "nothing was sent", so no second payment follows.
                app.toast(type: .info, title: t("wallet__payment_request"), description: t("wallet__payment_request_on_its_way"))
                sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Payment request outcome unknown")
            case let .needsConfirmation(next):
                question = next
            case .refused:
                confirmed = []
                app.toast(type: .error, title: t("wallet__payment_request"), description: t("wallet__payment_request_refused"))
            }
        } catch {
            confirmed = []
            // A wipe or sign-out ended the payment, or the sheet is gone: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: isShown) else { return }
            app.toast(error)
        }
    }

    private var enablingUsdt: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__payment_request"))
            Spacer()
            ProgressView()
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("PaymentRequestEnablingUsdt")
            Spacer()
        }
        .padding(.horizontal, 16)
        .navigationBarHidden(true)
        .sheetBackground()
    }

    /// Turns USDT on and shows the review once a USDT refresh has read the balance Pay checks.
    private func enableUsdt() async {
        guard !isEnablingUsdt else { return }
        isEnablingUsdt = true
        defer { isEnablingUsdt = false }
        settings.setUsdtPreference(.enabled)
        await usdt.refreshNow()
    }

    private func decline() async {
        guard !isDeclining else { return }
        isDeclining = true
        defer { isDeclining = false }
        do {
            try await host.decline(request.id)
            sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Payment request declined")
        } catch {
            // A wipe or sign-out ended the decline, or the sheet is gone: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: isShown) else { return }
            app.toast(error)
        }
    }
}
