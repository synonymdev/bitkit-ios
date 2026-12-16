import Paykit
import SwiftUI

enum PaymentRequestDisplay {
    static func statusKey(_ status: PaykitIncomingRequest.Status) -> String {
        switch status {
        case .payable: "wallet__payment_request_waiting"
        case .beingPaid, .handledElsewhere: "wallet__payment_request_status_pending"
        case .mayBePaid, .held, .blocked: "wallet__payment_request_status_action_required"
        case .paid: "wallet__payment_request_status_paid"
        case .declined: "wallet__payment_request_status_rejected"
        case .cancelled: "wallet__payment_request_status_canceled"
        case .expired: "wallet__payment_request_status_expired"
        case .unavailable: "wallet__payment_request_status_unavailable"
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
            // Sent subscriptions show only under Subscriptions.
            self.sent = sent.filter { $0.frequency == nil }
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

@MainActor
extension ContactsManager {
    /// The contact's name, or the shortened key; while the first contacts load runs, a saved contact's key doesn't stand
    /// in for its name. Offline no load runs, so the key shows.
    func shownName(_ counterparty: String) -> String {
        if let contact = contacts.first(where: { PubkyPublicKeyFormat.matches($0.publicKey, counterparty) }) {
            return contact.displayName
        }
        return isAwaitingFirstLoad && !hasLoaded ? "" : PubkyPublicKeyFormat.displayTruncated(counterparty)
    }

    /// The name inside a sentence, which can't be left blank while the contacts load.
    func nameInText(_ counterparty: String) -> String {
        let name = shownName(counterparty)
        return name.isEmpty ? PubkyPublicKeyFormat.displayTruncated(counterparty) : name
    }
}

struct PaymentRequestCard: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let counterparty: String
    let amount: Amount
    let note: String
    let status: String?
    /// A subscription's periods, so its card says it is one and how often it pays.
    var recurrence: Recurrence?
    var isHighlighted = true
    var accessibilityId: String
    /// Tapping the card opens what it shows.
    var onOpen: (() -> Void)?
    var onPay: (() -> Void)?
    var onDecline: (() async -> Void)?
    /// Shown above the buttons, for a request the user must look at before paying it.
    var actionStatus: String?

    @State private var isDeclining = false

    private var contact: PubkyContact? {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, counterparty) }
    }

    private var name: String {
        contactsManager.shownName(counterparty)
    }

    private var subtitle: String {
        if let recurrence {
            let title = SubscriptionFrequency.title(recurrence)
            return note.isEmpty ? title : "\(title) · \(note)"
        }
        return note.isEmpty ? t("wallet__payment_request") : note
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let onOpen {
                    Button(action: onOpen) { header.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                } else {
                    header
                }
            }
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
                BodyMSBText(name)
                    .lineLimit(1)
                CaptionText(subtitle, textColor: .white64)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                PaykitAmountText(amount: amount)
                    .fixedSize(horizontal: true, vertical: false)
                if let recurrence {
                    CaptionText(SubscriptionFrequency.cadence(recurrence), textColor: .white64)
                }
            }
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
        // On the screen, not the list Subscriptions embeds too, so one alert presents each credit question.
        .modifier(PaykitCreditAlert())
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
        // A stack, not a Group: a Group would give each branch its own alert and state.
        VStack(spacing: 0) {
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
        .task { await model.load() }
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        // Opened before the wallet, the screen loads again once it opens.
        .onReceive(PaykitWalletService.walletOpenedPublisher) {
            Task { await model.load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: PaykitWalletRequests.changedNotification).receive(on: DispatchQueue.main)) { _ in
            Task { await model.load() }
        }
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
        // A build without USDT can only decline a USDT request.
        let canPay = isPayable && (!request.isUsdt || Env.isUsdtEnabled)
        let needsAction = [PaykitIncomingRequest.Status.mayBePaid, .held, .blocked].contains(request.status)
        return PaymentRequestCard(
            counterparty: request.payee,
            amount: request.amount,
            note: request.note,
            status: t(needsCheck(request) ? "wallet__payment_request_needs_check" : PaymentRequestDisplay.statusKey(request.status)),
            recurrence: request.recurrence,
            isHighlighted: isPayable,
            accessibilityId: request.id.requestHash.hex,
            onPay: canPay ? { sheets.showSheet(.paymentRequest, data: request) } : nil,
            // Dismissing a subscription would cancel it; that has its own screen under Subscriptions.
            onDecline: isPayable && !request.isSubscribed ? { await decline(request) } : nil,
            actionStatus: needsAction ? t(PaymentRequestDisplay.statusKey(request.status)) : nil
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
