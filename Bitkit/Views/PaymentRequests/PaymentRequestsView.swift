import Paykit
import SwiftUI

enum PaymentRequestDisplay {
    /// The text for a payment Paykit refused with `code`; `otherwise` is for a refusal without a text of its own.
    static func refusalKey(_ code: String, otherwise: String) -> String {
        code == "identity_unconfirmed" ? "wallet__payment_request_identity_unconfirmed" : otherwise
    }

    static func statusKey(_ status: PaykitIncomingRequest.Status) -> String {
        switch status {
        case .payable, .held: "wallet__payment_request_waiting"
        case .beingPaid, .handledElsewhere: "wallet__payment_request_status_pending"
        case .mayBePaid: "wallet__payment_request_status_pending_ask_new"
        case .paid: "wallet__payment_request_status_paid"
        case .declined: "wallet__payment_request_status_rejected"
        case .cancelled: "wallet__payment_request_status_canceled"
        case .expired: "wallet__payment_request_status_expired"
        case .blocked, .unavailable: "wallet__payment_request_status_unavailable"
        }
    }

    static func statusKey(_ status: PaykitSentRequest.Status) -> String {
        switch status {
        case .sending: "wallet__payment_request_sending"
        case .requested: "wallet__payment_request_waiting"
        case .accepted: "wallet__payment_request_status_accepted"
        case .declined: "wallet__payment_request_status_rejected"
        case .cancelled: "wallet__payment_request_status_canceled"
        case .proofReceived: "wallet__payment_request_status_proof_submitted"
        case .paid: "wallet__payment_request_status_paid"
        case .failed: "wallet__payment_request_status_unavailable"
        case .expired: "wallet__payment_request_status_expired"
        }
    }

    /// Whether a request still waits on someone: the user to pay an incoming one, the payer to pay a sent one.
    static func isActive(_ status: PaykitIncomingRequest.Status) -> Bool {
        switch status {
        case .payable, .mayBePaid, .beingPaid, .handledElsewhere, .held, .blocked: true
        case .paid, .declined, .cancelled, .expired, .unavailable: false
        }
    }

    static func isActive(_ status: PaykitSentRequest.Status) -> Bool {
        switch status {
        case .sending, .requested, .accepted, .proofReceived: true
        case .declined, .cancelled, .paid, .failed, .expired: false
        }
    }
}

/// The requests this identity received and sent, read through `PaykitWalletRequests` and reloaded when they change.
@Observable @MainActor
final class PaymentRequestsModel {
    private(set) var incoming: [PaykitIncomingRequest] = []
    private(set) var sent: [PaykitSentRequest] = []
    /// Requests whose payment may already have been paid and needs checking.
    private(set) var checked: Set<Data> = []
    private(set) var hasLoaded = false

    private let host: PaykitRequestsHost
    private let checks: PaykitPaymentChecks
    /// The latest load; an older one that ends later keeps its result to itself.
    private var loads = 0

    init(host: PaykitRequestsHost = PaykitWalletRequests.shared, checks: PaykitPaymentChecks = .live) {
        self.host = host
        self.checks = checks
    }

    /// Loads the requests, and again at each change until cancelled. A request being paid shows it at once, since the load
    /// itself waits for the payment to end.
    func follow() async {
        let changes = NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification)
        await load()
        for await _ in changes {
            let beingPaid = host.requestsBeingPaid
            incoming = incoming.map { $0.shown(beingPaid: beingPaid) }
            Task { await load() }
        }
    }

    func load() async {
        loads += 1
        let load = loads
        do {
            let incoming = try await host.incomingRequests()
            let sent = try await host.sentRequests()
            // A file read, so off the main actor, as `PaykitPaymentCheckRefresh` reads it.
            let checks = checks
            let checked = await Task.detached { Set(checks.all().compactMap(\.requestHash)) }.value
            guard load == loads else { return }
            self.incoming = incoming
            self.sent = sent
            self.checked = checked
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            // No wallet, as after a sign-out or one that closed while this read, shows no requests; the next change
            // notification loads them once it opens.
            guard load == loads else { return }
            incoming = []
            sent = []
            checked = []
        } catch {
            guard load == loads, !Task.isCancelled, !(error is CancellationError) else { return }
            Logger.warn("Payment requests not loaded: \(error)", context: "PaymentRequestsModel")
        }
        guard load == loads else { return }
        hasLoaded = true
    }

    func decline(_ request: PaykitIncomingRequest) async throws {
        try await host.decline(request.id)
        await load()
    }
}

struct PaymentRequestCard: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let counterparty: String
    let amount: Amount
    let note: String
    let status: String?
    var isHighlighted = true
    var accessibilityId: String
    var onPay: (() -> Void)?
    var onDecline: (() async -> Void)?
    /// Shown above Dismiss, for a request that can only be declined.
    var actionStatus: String?

    @State private var isDeclining = false

    private var contact: PubkyContact? {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, counterparty) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("PaymentRequestRow-\(accessibilityId)")

            if onPay != nil || onDecline != nil {
                if let actionStatus {
                    statusLine(actionStatus)
                }
                actions
            } else if let status {
                statusLine(status)
            }
        }
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(isHighlighted ? Color.brand50 : Color.clear, lineWidth: 1)
        }
        .shadow(color: isHighlighted ? .brandAccent.opacity(0.16) : .clear, radius: 64)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 16) {
            if let contact {
                PubkyContactAvatar(contact: contact, size: 40)
            } else {
                ContactAvatarLetter(source: counterparty, size: 40)
            }
            VStack(alignment: .leading, spacing: 4) {
                BodyMSBText(contact?.displayName ?? PubkyPublicKeyFormat.displayTruncated(counterparty))
                    .lineLimit(1)
                CaptionText(note.isEmpty ? t("wallet__payment_request") : note, textColor: .white64)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            PaykitAmountText(amount: amount)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(16)
    }

    private func statusLine(_ text: String) -> some View {
        VStack(spacing: 0) {
            CustomDivider()
            HStack {
                CaptionMText(text, textColor: .brandAccent)
                Spacer()
            }
            .padding(16)
        }
    }

    private var actions: some View {
        HStack(spacing: 16) {
            if let onDecline {
                CustomButton(
                    title: t("wallet__payment_request_dismiss"),
                    variant: .secondary,
                    size: .small,
                    icon: Image("x-mark").resizable().frame(width: 16, height: 16),
                    isLoading: isDeclining,
                    shouldExpand: true
                ) {
                    guard !isDeclining else { return }
                    isDeclining = true
                    await onDecline()
                    isDeclining = false
                }
                .accessibilityIdentifier("PaymentRequestDismiss-\(accessibilityId)")
            }

            if let onPay {
                CustomButton(
                    title: t("common__pay"),
                    size: .small,
                    icon: Image("coins").resizable().frame(width: 16, height: 16),
                    isDisabled: isDeclining,
                    shouldExpand: true
                ) {
                    onPay()
                }
                .accessibilityIdentifier("PaymentRequestPay-\(accessibilityId)")
            }
        }
        .padding(16)
        .background(Color.gray5)
    }
}

/// The payment requests screen: the list, and Request Payment pinned at the bottom.
struct PaymentRequestsScreen: View {
    @EnvironmentObject private var navigation: NavigationViewModel

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("wallet__payment_requests"))

            ScrollView(showsIndicators: false) {
                PaymentRequestsView()
            }

            // A request goes to a contact, so the user picks one and requests from its screen.
            CustomButton(title: t("wallet__payment_request_request_payment")) {
                navigation.navigate(.contacts)
            }
            .accessibilityIdentifier("PaymentRequestRequestPayment")
            .padding(.top, 16)
        }
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .navigationBarHidden(true)
    }
}

struct PaymentRequestsView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var sheets: SheetViewModel

    @State private var model = PaymentRequestsModel()
    @State private var isShown = false

    private var activeIncoming: [PaykitIncomingRequest] {
        model.incoming.filter { PaymentRequestDisplay.isActive($0.status) || needsCheck($0) }
    }

    private var activeSent: [PaykitSentRequest] {
        model.sent.filter { PaymentRequestDisplay.isActive($0.shownStatus()) }
    }

    private var pastIncoming: [PaykitIncomingRequest] {
        model.incoming.filter { !PaymentRequestDisplay.isActive($0.status) && !needsCheck($0) }
    }

    private func needsCheck(_ request: PaykitIncomingRequest) -> Bool {
        model.checked.contains(request.id.requestHash)
    }

    private var pastSent: [PaykitSentRequest] {
        model.sent.filter { !PaymentRequestDisplay.isActive($0.shownStatus()) }
    }

    var body: some View {
        Group {
            if model.hasLoaded, model.incoming.isEmpty, model.sent.isEmpty {
                emptyState
            } else {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if !activeIncoming.isEmpty || !activeSent.isEmpty {
                        CaptionMText(t("wallet__payment_requests").localizedUppercase, textColor: .white64)
                        ForEach(activeIncoming) { incomingCard($0) }
                        ForEach(activeSent) { sentCard($0) }
                    }

                    if !pastIncoming.isEmpty || !pastSent.isEmpty {
                        CaptionMText(t("other__earlier").localizedUppercase, textColor: .white64)
                            .padding(.top, 8)
                        ForEach(pastIncoming) { incomingCard($0) }
                        ForEach(pastSent) { sentCard($0) }
                    }
                }
                .padding(.top, 24)
                .padding(.bottom, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PaymentRequestsScreen")
        .task { await model.follow() }
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image("restore")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 256, height: 256)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .accessibilityHidden(true)

            DisplayText(t("wallet__payment_requests_empty_headline"), accentColor: .purpleAccent)
            Spacer().frame(height: 12)
            BodyMText(t("wallet__payment_requests_empty_description"), textColor: .white64)
        }
        .frame(maxWidth: .infinity)
    }

    private func incomingCard(_ request: PaykitIncomingRequest) -> some View {
        // A payment that may already have gone out is never offered again.
        let isPayable = request.isPayable && !needsCheck(request)
        let isDeclinable = request.isDeclinable && !needsCheck(request)
        // A build without USDT can only decline a USDT request.
        let canPay = isPayable && (!request.isUsdt || Env.isUsdtEnabled)
        return PaymentRequestCard(
            counterparty: request.payee,
            amount: request.amount,
            note: request.note,
            status: t(needsCheck(request) ? "wallet__payment_request_needs_check" : PaymentRequestDisplay.statusKey(request.status)),
            isHighlighted: isPayable,
            accessibilityId: request.id.requestHash.hex,
            onPay: canPay ? { sheets.showSheet(.paymentRequest, data: request) } : nil,
            onDecline: isDeclinable ? { await decline(request) } : nil,
            actionStatus: isPayable ? nil : t(PaymentRequestDisplay.statusKey(request.status))
        )
    }

    private func sentCard(_ request: PaykitSentRequest) -> some View {
        PaymentRequestCard(
            counterparty: request.payer,
            amount: request.usdtUnits.map(PaykitUsdt.amount(units:)) ?? PaykitBitcoin.amount(sats: request.sats),
            note: request.note,
            status: t(PaymentRequestDisplay.statusKey(request.shownStatus())),
            isHighlighted: false,
            accessibilityId: request.id.uuidString
        )
    }

    private func decline(_ request: PaykitIncomingRequest) async {
        do {
            try await model.decline(request)
        } catch {
            // A wipe or sign-out ended the decline, or the user left the list: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: isShown) else { return }
            app.toast(error)
        }
    }
}
