import Paykit
import SwiftUI

/// A payment request as the request screens list it, received or sent, or a payment from Bitkit 3.2.
enum PaymentRequestEntry: Identifiable {
    enum ID: Hashable {
        case incoming(PaykitIncomingRequest.ID)
        case sent(UUID)
        case legacy(String)
    }

    enum Direction {
        case incoming, outgoing
    }

    /// `needsCheck`: a payment of it may already have gone out, so it is never offered again.
    case incoming(PaykitIncomingRequest, needsCheck: Bool)
    case sent(PaykitSentRequest)
    case legacy(LegacyPaykitPayment)

    var id: ID {
        switch self {
        case let .incoming(request, _): .incoming(request.id)
        case let .sent(request): .sent(request.id)
        case let .legacy(payment): .legacy(payment.id)
        }
    }

    var accessibilityId: String {
        switch self {
        case let .incoming(request, _): request.requestId.requestHash.hex + (request.id.periodStart.map { "-\($0)" } ?? "")
        case let .sent(request): request.id.uuidString
        case let .legacy(payment): payment.id
        }
    }

    var counterparty: String {
        switch self {
        case let .incoming(request, _): request.payee
        case let .sent(request): request.payer
        case let .legacy(payment): payment.contact
        }
    }

    var amount: Amount {
        switch self {
        case let .incoming(request, _): request.amount
        case let .sent(request): request.price.wire
        case let .legacy(payment): payment.amount
        }
    }

    var note: String {
        switch self {
        case let .incoming(request, _): request.note
        case let .sent(request): request.note
        case let .legacy(payment): payment.note
        }
    }

    /// What the other side gave as its reason to reject or cancel, for display only.
    var stopReason: String? {
        switch self {
        case let .incoming(request, _): request.stopReason
        case let .sent(request): request.stopReason
        case .legacy: nil
        }
    }

    var createdAt: Date? {
        switch self {
        case let .incoming(request, _): request.createdAt
        case let .sent(request): request.createdAt
        case let .legacy(payment): payment.date
        }
    }

    var expiresAt: Date? {
        switch self {
        case let .incoming(request, _): request.expiresAt
        case let .sent(request): request.expiresAt
        case .legacy: nil
        }
    }

    /// Whether this wallet paid it under an Allowance.
    var isAutoPaid: Bool {
        switch self {
        case let .incoming(request, _): request.isAutoPaid
        case .sent: false
        case let .legacy(payment): payment.isAutoPaid
        }
    }

    var isBeingPaidAutomatically: Bool {
        if case let .incoming(request, _) = self {
            return request.isBeingPaidAutomatically
        }
        return false
    }

    /// The request the user can still pay or dismiss, nil when it can be neither.
    var actionable: PaykitIncomingRequest? {
        guard case let .incoming(request, needsCheck) = self, request.isPayable, !needsCheck else { return nil }
        return request
    }

    /// False for a request past its expiry, and for a USDT one on a build without USDT, which can only be dismissed.
    var canPay: Bool {
        actionable.map { !$0.isPastExpiry && (!$0.isUsdt || Env.isUsdtEnabled) } ?? false
    }

    /// Whether it still waits on someone: the user to pay an incoming one, the payer to pay a sent one.
    var isActive: Bool {
        switch self {
        case let .incoming(request, needsCheck): PaymentRequestDisplay.isActive(request.status) || needsCheck
        case let .sent(request): PaymentRequestDisplay.isActive(request.shownStatus())
        case .legacy: false
        }
    }

    /// The way the money moved, once a payment counts: a payer's proof alone moved none.
    var paymentDirection: Direction? {
        switch self {
        case let .incoming(request, needsCheck): request.status == .paid && !needsCheck ? .incoming : nil
        case let .sent(request): request.shownStatus() == .paid ? .outgoing : nil
        case let .legacy(payment):
            switch payment.kind {
            case .paid: .incoming
            case .received: .outgoing
            case .pending, .failed: nil
            }
        }
    }

    var statusText: String {
        switch self {
        case let .incoming(request, needsCheck):
            t(needsCheck ? "wallet__payment_request_needs_check" : PaymentRequestDisplay.statusKey(request.status))
        case let .sent(request):
            usdtReceiptText ?? t(PaymentRequestDisplay.statusKey(request))
        case let .legacy(payment):
            t(payment.kind == .pending ? "wallet__payment_request_status_pending" : "wallet__payment_request_status_paid")
        }
    }

    /// What a card shows under the amount.
    var amountStatus: String? {
        if case let .legacy(payment) = self, payment.kind == .pending {
            return statusText
        }
        guard case let .sent(request) = self else { return nil }
        if let usdtReceiptText {
            return usdtReceiptText
        }
        switch request.shownStatus() {
        case .sending: return t("wallet__payment_request_sending").localizedLowercase
        case .requested, .accepted, .proofReceived: return t("wallet__payment_request_status_pending").localizedLowercase
        case .failed: return t(PaymentRequestDisplay.statusKey(request)).localizedLowercase
        case .declined, .cancelled, .expired, .paid: return nil
        }
    }

    private var usdtReceiptText: String? {
        guard case let .sent(request) = self, let received = request.usdtReceived, let fit = request.usdtPaymentFit else { return nil }
        return t(PaymentRequestDisplay.statusKey(fit)) + " · " + usdtExactAmount(received.units) + " USDT"
    }

    /// The balance the payment moved on, nil when what Paykit tells about the request doesn't say.
    var paymentOption: PaykitPaymentOption? {
        switch self {
        case let .incoming(request, _):
            if request.isUsdt {
                return .usdt
            }
            return request.paidViaSpending ? .spending : request.paidEndpoint.flatMap { PaykitPaymentOption(endpoint: $0) }
        case let .sent(request):
            guard request.usdtPaymentFit == nil else { return .usdt }
            let options: [PaykitPaymentOption?] = [
                request.address == nil ? nil : .savings,
                request.invoice == nil ? nil : .spending,
                // `paidAtMs` is when bitcoin arrived, but a receipt says what paid it.
                request.usdtUnits == nil || request.paidAtMs != nil && request.receipt?.payments == nil ? nil : .usdt,
            ]
            let offered = options.compactMap { $0 }
            guard offered.count > 1 else { return offered.first }
            // Offered several ways, so the payment Paykit credited says which one the payer took, or without a proof the one
            // that arrived here.
            guard let paid = request.receipt?.payments else {
                return request.paidWith.map { $0 == .lightning ? .spending : .savings }
            }
            if let paymentHash = request.paymentHash, paid.contains(where: { $0.caseInsensitiveCompare(paymentHash) == .orderedSame }) {
                return .spending
            }
            return request.address == nil ? .usdt : .savings
        case .legacy: return nil
        }
    }

    /// The color of a paid one's arrow, calendar and clock, by the way its money went. Where this wallet can't tell that way,
    /// it is purple, so that it doesn't read as on-chain.
    var paymentColors: (icon: Color, background: Color) {
        paymentColors(onlyWay: nil)
    }

    /// `onlyWay` is the one way the terms of its subscription accept, which tells the way where the request doesn't.
    func paymentColors(onlyWay: PaykitPaymentOption?) -> (icon: Color, background: Color) {
        switch paymentOption ?? onlyWay {
        case .usdt: (.usdtAccent, .usdtAccent.opacity(0.16))
        case .spending, nil: (.purpleAccent, .purple16)
        case .savings: (.brandAccent, .brand16)
        }
    }
}

enum PaymentRequestDisplay {
    /// The text for a payment Paykit refused with `code`. `otherwise` is for a refusal without a text of its own, and for one
    /// whose text speaks of the request while a contact is paid without one.
    static func refusalKey(_ code: String?, isRequest: Bool, otherwise: String) -> String {
        switch PaymentRequestObstacle(refusal: code) {
        case .waitingForDetails: "wallet__payment_request_waiting_for_details"
        case .clockBehind: "wallet__contact_pay_clock_behind"
        case .contactUnchecked: "wallet__payment_request_identity_unconfirmed"
        case .mayBePaid: "wallet__payment_request_needs_check"
        case .walletPaused: "subscriptions__phone_paused_description"
        case .alreadyPaid where isRequest: "subscriptions__allowance_request_already_paid"
        case .expired where isRequest: "wallet__payment_request_expired"
        case .unavailable where isRequest: "wallet__payment_request_unavailable"
        default: otherwise
        }
    }

    static func statusKey(_ status: PaykitIncomingRequest.Status) -> String {
        switch status {
        case .payable, .held: "wallet__payment_request_waiting"
        case .beingPaid, .handledElsewhere: "wallet__payment_request_status_pending"
        case .mayBePaid: "wallet__payment_request_needs_check"
        case .paid: "wallet__payment_request_status_paid"
        case .declined: "wallet__payment_request_status_rejected"
        case .cancelled: "wallet__payment_request_status_canceled"
        case .expired: "wallet__payment_request_status_expired"
        case .blocked, .unavailable: "wallet__payment_request_status_unavailable"
        }
    }

    static func statusKey(_ request: PaykitSentRequest) -> String {
        request.wasNeverSent ? "settings__support__title_unsuccess" : statusKey(request.shownStatus())
    }

    static func statusKey(_ status: PaykitSentRequest.Status) -> String {
        switch status {
        case .sending: "wallet__payment_request_sending"
        case .requested: "wallet__payment_request_waiting"
        case .accepted: "wallet__payment_request_status_pending"
        case .declined: "wallet__payment_request_status_rejected"
        case .cancelled: "wallet__payment_request_status_canceled"
        case .proofReceived: "wallet__payment_request_status_proof_submitted"
        case .paid: "wallet__payment_request_status_paid"
        case .failed: "wallet__payment_request_status_unavailable"
        case .expired: "wallet__payment_request_status_expired"
        }
    }

    static func statusKey(_ fit: PaykitSentRequest.UsdtPaymentFit) -> String {
        switch fit {
        case .beforeRequest: "wallet__payment_request_before_request"
        case .underpaid: "wallet__payment_request_underpaid"
        case .afterExpiry: "wallet__payment_request_after_expiry"
        case .verified: "wallet__payment_request_payment_verified"
        }
    }

    static func isActive(_ status: PaykitIncomingRequest.Status) -> Bool {
        switch status {
        case .payable, .mayBePaid, .beingPaid, .handledElsewhere, .held: true
        case .paid, .declined, .cancelled, .expired, .blocked, .unavailable: false
        }
    }

    static func isActive(_ status: PaykitSentRequest.Status) -> Bool {
        switch status {
        case .sending, .requested, .accepted: true
        case .proofReceived, .declined, .cancelled, .paid, .failed, .expired: false
        }
    }
}

/// Why a request the user asked to pay doesn't open.
enum PaymentRequestObstacle {
    case alreadyPaid
    case beingPaid
    case mayBePaid
    case expired
    case unavailable
    /// Paykit still reads or waits for something, and can pay once it has it.
    case waitingForDetails
    /// As `waitingForDetails`, for what Paykit can't use while this phone's clock is behind, which is the user's to correct.
    case clockBehind
    /// The payee's identity or server can't be reached or checked now.
    case contactUnchecked
    /// Any other reason, with nothing sent.
    case refused
    /// Another phone took over the Paykit wallet.
    case walletPaused

    /// What Paykit's refusal to pay a request, or to say where it can be paid, means to the user.
    init(refusal code: String?) {
        switch code {
        case "waiting_for_list", "records_unlisted", "records_not_listed", "read_again", "call_again", "client_not_now",
             "scope_keys_awaited", "value_awaits_key", "no_service_time":
            self = .waitingForDetails
        case "waiting_for_list_clock_behind": self = .clockBehind
        case "identity_unconfirmed", "identity_unavailable", "dispatch_unavailable", "wait_ended", "transport_no_answer":
            self = .contactUnchecked
        case "may_be_paid", "may_be_paid_reconcile", "payment_in_progress", "being_handled_by_other_wallet": self = .mayBePaid
        case "already_paid": self = .alreadyPaid
        case "deadline_passed", "payment_time_outside": self = .expired
        case "transfer", "destination", "cancelled", "rejected", "not_found", "blocked", "counterparty_blocked":
            self = .unavailable
        case "paused": self = .walletPaused
        default: self = .refused
        }
    }

    /// What `error` means to the user who opened a request, nil once they left. One that isn't Paykit's refusal, as while its
    /// wallet isn't open, says nothing about the request.
    init?(opening error: Error) {
        if error is CancellationError {
            return nil
        }
        if PaykitWalletPause.isRefusal(error) {
            self = .walletPaused
        } else if let refused = error as? PaykitSendRefused {
            self.init(refusal: refused.reason)
        } else if let unsent = error as? PaykitWalletRequests.NothingSent {
            self.init(refusal: unsent.code)
        } else {
            self.init(refusal: (error as? WalletError).flatMap(PaykitWalletRequests.failure)?.code())
        }
    }

    @MainActor
    func toast(in app: AppViewModel) {
        switch self {
        case .alreadyPaid:
            app.toast(type: .info, title: t("subscriptions__allowance_request_already_paid"))
        case .beingPaid:
            app.toast(type: .info, title: t("subscriptions__allowance_payment_in_progress"))
        case .mayBePaid:
            app.toast(
                type: .info, title: t("wallet__payment_request"), description: t("wallet__payment_request_needs_check"),
                accessibilityIdentifier: "PaymentRequestPendingToast"
            )
        case .expired:
            app.toast(
                type: .error, title: t("wallet__payment_request"), description: t("wallet__payment_request_expired"),
                accessibilityIdentifier: "PaymentRequestExpiredToast"
            )
        case .unavailable:
            app.toast(
                type: .error, title: t("wallet__payment_request"), description: t("wallet__payment_request_unavailable"),
                accessibilityIdentifier: "PaymentRequestUnavailableToast"
            )
        case .waitingForDetails:
            app.toast(
                type: .info, title: t("wallet__payment_request"), description: t("wallet__payment_request_waiting_for_details"),
                accessibilityIdentifier: "PaymentRequestWaitingForDetailsToast"
            )
        case .clockBehind:
            app.toast(
                type: .info, title: t("wallet__payment_request"), description: t("wallet__contact_pay_clock_behind"),
                accessibilityIdentifier: "PaymentRequestWaitingForDetailsToast"
            )
        case .contactUnchecked:
            app.toast(
                type: .error, title: t("wallet__payment_request"), description: t("wallet__payment_request_identity_unconfirmed"),
                accessibilityIdentifier: "PaymentRequestContactToast"
            )
        case .refused:
            app.toast(
                type: .error, title: t("wallet__payment_request"), description: t("wallet__payment_request_refused"),
                accessibilityIdentifier: "PaymentRequestRefusedToast"
            )
        case .walletPaused:
            app.toastWalletPaused()
        }
    }
}
