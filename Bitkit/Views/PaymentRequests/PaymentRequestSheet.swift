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
        case let .mayBePaid(otherAppFailed, pendingAtMethod, unknown):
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
}

/// Opens the sheet for each new payable request once, when nothing else is on screen. It holds at most one check: each
/// trigger cancels the running one and starts its own, so the latest wins and none is dropped.
@Observable @MainActor
final class PaymentRequestPresenter {
    /// What a check reads live from the scene, never a snapshot taken when it started.
    struct Live<Session: Equatable> {
        /// The active Paykit session, if any.
        var session: @MainActor () -> Session?
        var identity: @MainActor (Session) -> String
        /// The identity of the wallet's last complete feed read: before one under the session's identity, the stored
        /// requests may miss what arrived while the app was closed.
        var lastFeedReadIdentity: @MainActor () -> String?
        /// Everything else a payment request waits for, sheets included.
        var isReady: @MainActor () -> Bool
        var present: @MainActor (PaykitIncomingRequest) -> Void
    }

    @ObservationIgnored private var presented: Set<RequestId> = []
    /// The identity whose first counted feed read already had its check; later reads only update the bell.
    @ObservationIgnored private var autoPresentedIdentity: String?
    @ObservationIgnored private var check: Task<Void, Never>?
    private let host: PaykitRequestsHost

    init(host: PaykitRequestsHost = PaykitWalletRequests.shared) {
        self.host = host
    }

    /// The first request nothing has paid yet that wasn't shown before. A request that may already be paid waits in the
    /// list, where the user opens it on purpose.
    static func next(_ requests: [PaykitIncomingRequest], presented: Set<RequestId>) -> PaykitIncomingRequest? {
        requests.first { $0.status == .payable && !presented.contains($0.id) }
    }

    /// Starts a check in place of the running one. A feed read's check presents only for the first counted read under a
    /// session's identity. Returns the check, for tests.
    @discardableResult
    func presentIfReady(_ live: Live<some Equatable>, isFeedRead: Bool = false) -> Task<Void, Never> {
        check?.cancel()
        let task = Task { await self.run(live, isFeedRead: isFeedRead) }
        check = task
        return task
    }

    /// A sign-out or identity switch: its check presents nothing, and the next identity's requests are all new.
    func reset() {
        check?.cancel()
        check = nil
        presented = []
        autoPresentedIdentity = nil
    }

    /// Presents only under the session it started with, still ready after the read, once a read under its identity
    /// brought the stored requests up to date.
    private func run(_ live: Live<some Equatable>, isFeedRead: Bool) async {
        guard let session = live.session(), live.isReady(),
              PubkyPublicKeyFormat.matches(live.lastFeedReadIdentity(), live.identity(session))
        else { return }
        if isFeedRead {
            guard !PubkyPublicKeyFormat.matches(autoPresentedIdentity, live.identity(session)) else { return }
            autoPresentedIdentity = live.identity(session)
        }
        guard let requests = try? await host.incomingRequests(),
              !Task.isCancelled, live.isReady(), live.session() == session,
              let request = Self.next(requests, presented: presented)
        else { return }
        presented.insert(request.id)
        live.present(request)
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
    @EnvironmentObject private var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(UsdtWalletManager.self) private var usdt

    let config: PaymentRequestSheetItem
    var host: PaykitRequestsHost = PaykitWalletRequests.shared

    @State private var path: [PaymentRequestPayRoute] = []
    @State private var option: PaykitPaymentOption?
    @State private var speed: TransactionSpeed = .normal
    @State private var spendingOnchainFee: UInt64?
    @State private var usdtFeeCap: UInt64?
    @State private var authorization = PaymentAuthorization()
    @State private var isPaying = false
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
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, request.payee) }?.displayName
            ?? PubkyPublicKeyFormat.displayTruncated(request.payee)
    }

    private var feeRate: UInt32? {
        feeEstimatesManager.estimates.map { speed.getFeeRate(from: $0) }
    }

    private func estimatedFee(_ speed: TransactionSpeed) -> UInt64? {
        feeEstimatesManager.estimates.map { PaykitPaymentChoice.estimatedFee(satsPerVbyte: speed.getFeeRate(from: $0)) }
    }

    private var plan: PaykitPaymentPlan? {
        if let units = request.usdtUnits {
            return usdtFeeCap.map { .usdt(units: units, feeCap: $0) }
        }
        return PaykitPaymentChoice.plan(sats: sats, option: option, satsPerVbyte: feeRate, spendingOnchainFeeSats: spendingOnchainFee)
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
        .task(id: isReadyToQuote) {
            guard isReadyToQuote else { return }
            if let units = request.usdtUnits {
                do {
                    usdtFeeCap = try await PaykitUsdtLiveRail.shared.feeCap(units: units)
                } catch is CancellationError {
                } catch {
                    // Without a reviewed fee cap the payment can't go out, so the user learns why Pay stays off.
                    Logger.warn("Failed to quote the USDT payment request fee: \(error)", context: "PaymentRequestSheet")
                    guard !Task.isCancelled else { return }
                    app.toast(type: .error, title: t("wallet__payment_request"), description: t("wallet__payment_request_refused"))
                }
                return
            }
            speed = settings.defaultTransactionSpeed == .instant ? .normal : settings.defaultTransactionSpeed
            option = PaykitPaymentChoice.defaultOption(sats: sats, spendingSats: UInt64(max(wallet.maxSendLightningSats, 0)))
            await feeEstimatesManager.getEstimates()
            spendingOnchainFee = await PaykitPaymentChoice.spendingOnchainFeeSats(
                sats: sats ?? 0, lightningSats: UInt64(max(wallet.maxSendLightningSats, 0)), quoteAddress: wallet.onchainAddress
            )
        }
        .paykitConfirmation($question, onCancel: { confirmed = [] }) { refusal in
            confirmed.append(refusal)
            guard let reviewedPlan else { return }
            Task { await pay(reviewedPlan) }
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__payment_request"))

            VStack(alignment: .leading, spacing: 32) {
                PaykitAmountText(amount: request.amount, size: .display)
                    .accessibilityIdentifier("PaymentRequestAmount")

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

                    if option == .savings {
                        PaykitFeeRow(speed: speed, fee: estimatedFee(speed), identifier: "PaymentRequestFee") { path.append(.fee) }
                    } else if option == .spending, let spendingOnchainFee {
                        PaykitSpendingOnchainFeeRow(fee: spendingOnchainFee, identifier: "PaymentRequestSpendingOnchainFee")
                    }
                }
            }

            Spacer(minLength: 16)

            HStack(spacing: 16) {
                CustomButton(
                    title: t("wallet__payment_request_dismiss"),
                    variant: .secondary,
                    isDisabled: isPaying,
                    isLoading: isDeclining
                ) {
                    await decline()
                }
                .accessibilityIdentifier("PaymentRequestDecline")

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
        confirmed = []
        isPaying = true
        let isAuthorized = await authorization.authorize(settings: settings)
        isPaying = false
        guard isAuthorized else { return }
        reviewedPlan = reviewed
        await pay(reviewed)
    }

    private func pay(_ plan: PaykitPaymentPlan) async {
        guard !isPaying else { return }
        isPaying = true
        defer { isPaying = false }
        do {
            switch try await host.pay(request.id, plan: plan, confirmed: confirmed) {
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
        } catch is CancellationError {
            // A wipe or sign-out ended the payment; it has nothing to report.
            confirmed = []
        } catch {
            confirmed = []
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
        settings.usdtPreference = .enabled
        await usdt.refreshNow()
    }

    private func decline() async {
        guard !isDeclining else { return }
        isDeclining = true
        defer { isDeclining = false }
        do {
            try await host.decline(request.id)
            sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Payment request declined")
        } catch is CancellationError {
            // A wipe or sign-out ended the decline; it has nothing to report.
        } catch {
            app.toast(error)
        }
    }
}
