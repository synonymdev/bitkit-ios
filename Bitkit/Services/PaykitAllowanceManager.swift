import Foundation
import Observation
import Paykit
import UIKit
import UserNotifications

/// One grant as the user sees it. An SDK Allowance binds this wallet's identity to the contact's identity and covers
/// every Paykit app they use, so a grant is one SDK Allowance. The row keeps the USD limits picked when it was made.
struct PaykitAllowanceEntry: Identifiable, Hashable {
    let id: String
    let allowances: [PaykitAllowance]
    let limits: PaykitAllowanceLimits?

    var primary: PaykitAllowance {
        allowances[0]
    }

    var counterparty: String {
        primary.counterparty
    }

    var role: PaykitAllowance.Role {
        primary.role
    }

    var perPaymentMaxSats: UInt64? {
        primary.perPaymentMaxSats
    }

    var monthlyLimitSats: UInt64? {
        primary.monthlyLimitSats
    }

    var canEnd: Bool {
        allowances.contains(where: \.canEnd)
    }

    func status(at now: Date) -> PaykitAllowance.Status {
        primary.status(at: now)
    }
}

enum PaykitAllowanceError: LocalizedError {
    case contactNotLinked
    case unavailable
    case paymentListPending
    case ledgerBehind
    /// A payment of the request runs or is done.
    case paymentAlreadyRecorded

    var errorDescription: String? {
        switch self {
        case .contactNotLinked: t("subscriptions__allowance_error_not_linked")
        case .unavailable, .paymentListPending, .ledgerBehind, .paymentAlreadyRecorded: t("subscriptions__allowance_error_unavailable")
        }
    }
}

@Observable
@MainActor
final class PaykitAllowanceManager {
    private(set) var allowances: [PaykitAllowance] = []
    private(set) var localState = PaykitAllowanceLocalState()
    private(set) var isWorking = false
    /// Why automatic payments are paused until `resumeAutomaticPayments()`, or nil while they run.
    private(set) var automaticPaymentPause: AutomaticPaymentPause?
    private(set) var autoPaidRequestIds: Set<PaykitPaymentRequest.ID> = []
    /// Keyed by `PaykitAllowance.scopedId`, since another contact can reuse an allowance id.
    private(set) var autoPaidSatsByScopedId: [String: UInt64] = [:]

    @ObservationIgnored private let sdk: any PaykitAllowanceSdkHandling
    @ObservationIgnored private let executor: PaykitAllowanceExecutor
    @ObservationIgnored private let profileAdmission: ProfileOperationAdmission
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let payableNow: @MainActor ([PaykitPaymentRequest]) -> [PaykitPaymentRequest]
    @ObservationIgnored private var identity: String?
    /// The identity whose records stay loaded while allowances are off, so a payment settling then still updates them.
    @ObservationIgnored private var pausedIdentity: String?
    /// Changes on every activation and deactivation, so work started under an earlier one drops its results.
    @ObservationIgnored private var activation = 0
    @ObservationIgnored private var isProcessingRequests = false
    @ObservationIgnored private var isAcceptingOffers = false
    /// Offers already returned for announcement, so a mark whose clear failed to save is not announced again on every poll.
    @ObservationIgnored private var announcedOfferIds: Set<String> = []
    private var updateDepth = 0

    /// Whether allowances are being refreshed or a pass is deciding requests, so a covered request may still change hands.
    var isUpdating: Bool {
        updateDepth > 0
    }

    @ObservationIgnored private var manualRequestIds: [PaykitPaymentRequest.ID: Int] = [:]

    /// Requests an automatic payment pass is paying now, kept until the journal shows the payment, so the pending views
    /// never show a request while an allowance pays it.
    private var payingRequestIds: Set<PaykitPaymentRequest.ID> = []

    /// Covered requests the last pass deferred, kept hidden between passes so they don't blink on every poll.
    private var deferredRequestIds: Set<PaykitPaymentRequest.ID> = []

    enum AutomaticPaymentPause: Equatable {
        /// The allowance ledger is behind one this wallet has read.
        case ledgerBehind
        /// The wallet was restored from a backup and this wallet pays through an allowance.
        case walletRestored
    }

    var isAutomaticPaymentPaused: Bool {
        automaticPaymentPause != nil
    }

    init(
        sdk: any PaykitAllowanceSdkHandling = PaykitSdkService.shared,
        executor: PaykitAllowanceExecutor = .shared,
        profileAdmission: ProfileOperationAdmission = .shared,
        now: @escaping () -> Date = { Date() },
        payableNow: @escaping @MainActor ([PaykitPaymentRequest]) -> [PaykitPaymentRequest] = PaykitAllowanceManager.payableNow
    ) {
        self.sdk = sdk
        self.executor = executor
        self.profileAdmission = profileAdmission
        self.now = now
        self.payableNow = payableNow
    }

    /// The covered requests that can be paid right now.
    static func payableNow(_ covered: [PaykitPaymentRequest]) -> [PaykitPaymentRequest] {
        let rail = LightningService.shared.channelFreeRail
        return payable(covered, nodeCanPay: nodeCanPay(), sparkSendableSats: rail?.isReady == true ? rail?.sendableSats : nil)
    }

    /// A node that just started lists its channels before they reconnect, and a payment sent then finds no route.
    static func nodeCanPay() -> Bool {
        guard LightningService.shared.status?.isRunning == true,
              let channels = LightningService.shared.channels
        else { return false }
        return channels.isEmpty || channels.contains(where: \.isUsable)
    }

    /// Everything covered pays while the node can; otherwise Spark pays what it can cover, without the node, and the
    /// rest waits for the next refresh.
    static func payable(_ covered: [PaykitPaymentRequest], nodeCanPay: Bool, sparkSendableSats: UInt64?) -> [PaykitPaymentRequest] {
        if nodeCanPay {
            return covered
        }
        guard let sparkSendableSats else { return [] }
        return covered.filter { $0.allowanceAmountSats <= sparkSendableSats }
    }

    var entries: [PaykitAllowanceEntry] {
        var grouped: [String: [PaykitAllowance]] = [:]
        var order: [String] = []
        for allowance in allowances {
            let key = localState.group(containing: allowance.allowanceId, counterparty: allowance.counterparty)?.id
                ?? allowance.scopedId
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(allowance)
        }
        return order.compactMap { key in
            guard let allowances = grouped[key], !allowances.isEmpty else { return nil }
            let limits = localState.groups.first { $0.id == key }?.limits
            return PaykitAllowanceEntry(id: key, allowances: allowances, limits: limits)
        }
    }

    func entry(id: String) -> PaykitAllowanceEntry? {
        entries.first { $0.id == id }
    }

    func activate(identity: String?) async {
        guard let identity else {
            deactivate()
            return
        }
        let identityChanged = self.identity != identity
        self.identity = identity
        activation += 1
        deferredRequestIds = []
        await executor.activate(identity: identity)
        if identityChanged {
            manualRequestIds = [:]
            announcedOfferIds = []
            await executor.recover(identity: identity)
        }
        await refresh()
    }

    /// Settles open attempts again, for the ones the node could not answer for before it was running.
    func recoverOpenAttempts() async {
        do {
            try await profileAdmission.withOperation {
                guard let identity = await executor.activeIdentity else { return }
                await executor.recover(identity: identity)
            }
        } catch {
            Logger.debug("Allowance recovery stopped: \(error)", context: "PaykitAllowance")
        }
    }

    func deactivate() {
        executor.stopAdmitting()
        Task { await executor.activate(identity: nil) }
        clear()
    }

    /// Hides allowances and stops new automatic payments, while payments already sent still settle. `identity` lets the
    /// executor settle attempts left open before allowances were turned off; nil keeps its current one. This wallet's
    /// records stay loaded, so a request it already paid stays off the pending views.
    func pause(identity: String?) {
        executor.stopAdmitting()
        let recordsIdentity = identity ?? self.identity
        clear()
        let pauseActivation = activation

        // Recovery can suspend outside SDK calls, so removal must drain the whole task.
        let admission = profileAdmission
        let scope: ProfileOperationAdmission.Scope
        do { scope = try admission.capture() }
        catch {
            Logger.debug("Allowance recovery was not admitted: \(error)", context: "PaykitAllowance")
            return
        }
        Task {
            defer { admission.release(scope) }
            do {
                try await admission.withScope(scope, revokeOnCancellation: false) {
                    await executor.pause(identity: identity)
                    let fallbackIdentity = await executor.activeIdentity
                    guard let recordsIdentity = recordsIdentity ?? fallbackIdentity else { return }
                    let state = await executor.localState(identity: recordsIdentity)
                    guard activation == pauseActivation else { return }
                    pausedIdentity = recordsIdentity
                    localState = state
                }
            } catch {
                Logger.debug("Allowance recovery stopped: \(error)", context: "PaykitAllowance")
            }
        }
    }

    private func clear() {
        identity = nil
        pausedIdentity = nil
        activation += 1
        allowances = []
        localState = PaykitAllowanceLocalState()
        autoPaidRequestIds = []
        autoPaidSatsByScopedId = [:]
        automaticPaymentPause = nil
        manualRequestIds = [:]
        payingRequestIds = []
        deferredRequestIds = []
        announcedOfferIds = []
    }

    func refresh() async {
        guard let identity else {
            // While allowances are off only this wallet's records are shown; a payment settling then still updates them.
            await reloadLocalState()
            return
        }
        let refreshActivation = activation
        updateDepth += 1
        defer { updateDepth -= 1 }
        do {
            let records = try await sdk.listAllowances(
                filter: Paykit.AllowanceFilter(counterparty: nil, localRole: nil, states: [])
            )
            guard activation == refreshActivation else { return }
            allowances = records
                .filter { $0.historyStatus == .consistent || $0.historyStatus == .unresolvedReferences }
                .compactMap(PaykitAllowance.init(record:))
            await executor.rememberEndedAllowances(identity: identity, allowances: allowances)
        } catch {
            Logger.warn("Failed to list Paykit allowances: \(error)", context: "PaykitAllowance")
        }
        let state = await executor.localState(identity: identity)
        let isLedgerBehind = await executor.isLedgerBehind(identity: identity)
        let isPausedAfterRestore = await executor.isPausedAfterRestore()
        guard activation == refreshActivation else { return }
        localState = state
        automaticPaymentPause = if isLedgerBehind {
            .ledgerBehind
        } else if isPausedAfterRestore, allowances.contains(where: { $0.isAllower && [.proposed, .accepted].contains($0.lifecycleState) }) {
            .walletRestored
        } else {
            nil
        }
        guard let paid = await executor.succeededAutomaticPayments(identity: identity), activation == refreshActivation else { return }
        autoPaidRequestIds = Set(paid.map(\.requestId))
        autoPaidSatsByScopedId = paid.reduce(into: [:]) { totals, payment in
            totals[PaykitAllowance.scopedId(counterparty: payment.requestId.counterparty, allowanceId: payment.allowanceId), default: 0] +=
                payment.amountSats
        }
    }

    /// Reads this wallet's own allowance records again, without the SDK, so the views follow a payment as it leaves.
    func reloadLocalState() async {
        guard let identity = identity ?? pausedIdentity else { return }
        let reloadActivation = activation
        let state = await executor.localState(identity: identity)
        guard activation == reloadActivation else { return }
        localState = state
    }

    func autoPaidSats(for entry: PaykitAllowanceEntry) -> UInt64 {
        entry.allowances.reduce(0) { $0 + (autoPaidSatsByScopedId[$1.scopedId] ?? 0) }
    }

    /// Whether an incoming request is covered by an active Allowance this wallet granted. A request created before the
    /// Allowance was accepted stays manual: it may already have been shown to the user for a decision.
    func coversRequest(_ request: PaykitPaymentRequest) -> Bool {
        guard request.isAllowancePayable,
              request.acceptedPaymentEndpointIdentifiers.contains(where: Self.automaticPaymentEndpointIdentifiers.contains)
        else { return false }
        return allowances.contains { allowance in
            guard allowance.isAllower, allowance.status(at: now()) == .active,
                  PubkyPublicKeyFormat.matches(allowance.counterparty, request.counterparty), let acceptedAt = allowance.lastEventAt,
                  let createdAt = request.createdAt else { return false }
            return createdAt >= acceptedAt.addingTimeInterval(-Self.acceptanceClockTolerance)
        }
    }

    private var allowancesSignature: Int {
        var hasher = Hasher()
        for allowance in allowances {
            hasher.combine(allowance.allowanceId)
            hasher.combine(allowance.lifecycleState.rawDescription)
        }
        hasher.combine(autoPaidSatsByScopedId.values.reduce(0, +))
        return hasher.finalize()
    }

    // MARK: Lifecycle

    func propose(to contact: PubkyContact, limits: PaykitAllowanceLimits) async throws {
        guard let identity else { throw PaykitAllowanceError.unavailable }
        isWorking = true
        defer { isWorking = false }

        let isLinked = try await sdk.linkedPeers().contains {
            PubkyPublicKeyFormat.matches($0.counterparty, contact.publicKey) && $0.state == .linked
        }
        guard isLinked else { throw PaykitAllowanceError.contactNotLinked }

        let terms = try limits.terms(
            monthAnchor: PaykitAllowanceTime.monthStart(containing: now()),
            allowedPaymentEndpointIdentifiers: Self.allowedPaymentEndpointIdentifiers
        )
        let record = try await sdk.proposeAllowance(counterparty: contact.publicKey, localRole: .allower, terms: terms)
        _ = try? await sdk.processOutboundPrivateMessages(counterparty: contact.publicKey)

        let group = PaykitAllowanceLocalState.Group(
            id: UUID().uuidString.lowercased(),
            counterparty: contact.publicKey,
            limits: limits,
            allowanceIds: [record.allowanceId],
            createdAt: now()
        )
        await executor.updateLocalState(identity: identity) { $0.groups.append(group) }
        Logger.info("Proposed an allowance", context: "PaykitAllowance")
        await refresh()
    }

    func accept(
        _ entry: PaykitAllowanceEntry,
        showsProgress: Bool = true,
        canContinue: @MainActor @Sendable () -> Bool = { true }
    ) async throws {
        guard let identity else { throw PaykitAllowanceError.unavailable }
        let acceptingActivation = activation
        try await respond(to: entry, showsProgress: showsProgress) { allowance in
            guard let proposalStreamItemId = allowance.proposalStreamItemId else { throw PaykitAllowanceError.unavailable }
            return try await self.sdk.acceptAllowance(
                counterparty: allowance.counterparty,
                allowanceId: allowance.allowanceId,
                expectedProposalStreamItemId: proposalStreamItemId,
                admit: { @MainActor in
                    guard self.identity == identity, self.activation == acceptingActivation, canContinue() else {
                        throw PaykitAllowanceError.unavailable
                    }
                }
            )
        }
    }

    func reject(_ entry: PaykitAllowanceEntry) async throws {
        try await respond(to: entry) { allowance in
            try await self.sdk.rejectAllowance(counterparty: allowance.counterparty, allowanceId: allowance.allowanceId)
        }
    }

    /// Resumes automatic payments from the ledger read now, also after a wallet restore; see
    /// `PaykitAllowanceExecutor.acceptCurrentLedger(identity:)`. A Resume of the restore pause first reads the ledger again:
    /// one that has fallen behind since is not accepted, and the refresh shows its own notice instead.
    func resumeAutomaticPayments() async throws {
        isWorking = true
        defer { isWorking = false }
        guard let identity else { throw PaykitAllowanceError.unavailable }
        if automaticPaymentPause == .walletRestored, try await executor.checkedIsLedgerBehind(identity: identity) {
            await refresh()
            return
        }
        try await executor.acceptCurrentLedger(identity: identity)
        try await executor.resumeAfterRestore()
        await executor.recover(identity: identity)
        await refresh()
    }

    func end(_ entry: PaykitAllowanceEntry) async throws {
        isWorking = true
        defer { isWorking = false }
        guard let identity else { throw PaykitAllowanceError.unavailable }
        let endable = entry.allowances.filter(\.canEnd)
        guard !endable.isEmpty else { throw PaykitAllowanceError.unavailable }
        let sdk = sdk
        try await executor.rememberEnding(identity: identity, allowances: endable) {
            for allowance in endable {
                _ = try await sdk.endAllowance(counterparty: allowance.counterparty, allowanceId: allowance.allowanceId)
            }
        }
        for allowance in endable {
            _ = try? await sdk.processOutboundPrivateMessages(counterparty: allowance.counterparty)
        }
        await refresh()
    }

    /// Accepts the offers that make this wallet the allowee, and returns the ones now active so the caller can tell the
    /// user. A failed accept stays unanswered and is tried again on the next refresh. `canContinue` gates each further
    /// accept. Each offer is marked before its accept and unmarked only when returned, so an accept whose announcement a
    /// stop or a cancelled refresh cut short is returned by a later call, while this identity is active and `canAnnounce`
    /// holds: the offer is no longer answerable afterwards and nothing else would tell the user about it.
    func acceptOffersFromAllowers(
        canContinue: @MainActor @Sendable () -> Bool = { true },
        canAnnounce: @MainActor () -> Bool = { true }
    ) async -> [PaykitAllowanceEntry] {
        guard let identity, !isAcceptingOffers else { return [] }
        let acceptingActivation = activation
        isAcceptingOffers = true
        defer { isAcceptingOffers = false }

        let offers = entries.filter { entry in
            let answerable = entry.allowances.filter(\.isAnswerable)
            return !answerable.isEmpty && answerable.allSatisfy(\.isOfferFromAllower)
        }
        for offer in offers {
            guard self.identity == identity, canContinue() else { break }
            let ids = offer.allowances.map(\.scopedId)
            do {
                // An offer accepted without its mark would never be announced, so it waits unanswered for the next refresh.
                try await executor.checkedUpdateLocalState(identity: identity) { $0.unannouncedOfferIds.formUnion(ids) }
            } catch {
                Logger.warn("Failed to mark an allowance offer before accepting it: \(error)", context: "PaykitAllowance")
                continue
            }
            do {
                // A background accept must not clear the progress flag of a proposal the user has in flight.
                try await accept(offer, showsProgress: false) {
                    self.activation == acceptingActivation && canContinue()
                }
            } catch {
                Logger.warn("Failed to accept an allowance offer: \(error)", context: "PaykitAllowance")
            }
        }
        guard self.identity == identity, canAnnounce() else { return [] }
        return await takeUnannouncedOffers(identity: identity)
    }

    private func takeUnannouncedOffers(identity: String) async -> [PaykitAllowanceEntry] {
        let stored = await executor.localState(identity: identity).unannouncedOfferIds
        guard !stored.isEmpty else { return [] }
        // Marks already returned stay stored until a clear saves; each call retries that clear.
        let marked = stored.subtracting(announcedOfferIds)
        let accepted = entries.filter { entry in
            entry.allowances.contains { marked.contains($0.scopedId) && $0.role == .allowee && $0.lifecycleState == .accepted }
        }
        announcedOfferIds.formUnion(accepted.flatMap(\.allowances).map(\.scopedId).filter(marked.contains))
        // An offer still unanswered keeps its mark; one ended or withdrawn before the accept will never be announced.
        let settled = Set(allowances.filter { $0.lifecycleState != .proposed }.map(\.scopedId))
        await executor.updateLocalState(identity: identity) { $0.unannouncedOfferIds.subtract(settled) }
        localState.unannouncedOfferIds.subtract(settled)
        return accepted
    }

    private func respond(
        to entry: PaykitAllowanceEntry,
        showsProgress: Bool = true,
        _ response: (PaykitAllowance) async throws -> Paykit.AllowanceRecord
    ) async throws {
        let initiatingIdentity = identity
        if showsProgress {
            isWorking = true
        }
        defer {
            if showsProgress {
                isWorking = false
            }
        }
        var respondedAny = false
        for allowance in entry.allowances where allowance.isAnswerable {
            _ = try await response(allowance)
            respondedAny = true
            _ = try? await sdk.processOutboundPrivateMessages(counterparty: allowance.counterparty)
        }
        guard respondedAny else { throw PaykitAllowanceError.unavailable }
        if let identity, identity == initiatingIdentity {
            let ids = entry.allowances.map(\.scopedId)
            await executor.updateLocalState(identity: identity) { $0.presentedProposalIds.formUnion(ids) }
        }
        await refresh()
    }

    // MARK: Presentation

    func proposalForPresentation() -> PaykitAllowanceEntry? {
        entries.first { entry in
            entry.allowances.contains(where: { $0.isAnswerable && !$0.isOfferFromAllower }) &&
                !entry.allowances.contains { localState.presentedProposalIds.contains($0.scopedId) }
        }
    }

    func markProposalPresented(_ entry: PaykitAllowanceEntry) async {
        guard let identity else { return }
        let ids = entry.allowances.map(\.scopedId)
        await executor.updateLocalState(identity: identity) { $0.presentedProposalIds.formUnion(ids) }
        localState.presentedProposalIds.formUnion(ids)
    }

    // MARK: Automatic payments

    /// Pays incoming requests that an active Allowance covers. Returns whether any request was handled or handed back
    /// for manual payment, so the caller refreshes before presenting the rest.
    func processIncomingRequests(_ requests: [PaykitPaymentRequest]) async -> Bool {
        guard let identity, !isProcessingRequests else { return false }
        let passActivation = activation
        updateDepth += 1
        defer { updateDepth -= 1 }
        let signature = allowancesSignature
        let covered = requests.filter(isAwaitingAutomaticPayment)
        let payable = covered.isEmpty ? [] : payableNow(covered)
        let payableIds = Set(payable.map(\.id))
        // A deferral stays hidden only while the request is payable now; one waiting for the node or handed back shows.
        deferredRequestIds.formIntersection(payableIds)
        guard !covered.isEmpty else { return false }
        let waiting = covered.filter { !payableIds.contains($0.id) }
        // A request over the limits needs the user anyway, so it is handed back before waiting for a channel.
        var handedBack = false
        for request in waiting where await executor.exceedsLimits(request, allowances: allowances, identity: identity) {
            manualRequestIds[request.id] = signature
            handedBack = true
        }
        if !waiting.isEmpty {
            Logger.info("Holding '\(waiting.count)' covered requests until the node or Spark can pay them", context: "PaykitAllowance")
        }
        guard !payable.isEmpty else {
            return handedBack
        }

        isProcessingRequests = true
        var started: Set<PaykitPaymentRequest.ID> = []
        // The whole pass is hidden from its start, so a request waiting its turn never shows while an earlier one is paid.
        payingRequestIds.formUnion(payableIds)
        defer {
            isProcessingRequests = false
            payingRequestIds.subtract(payableIds)
        }
        for request in payable {
            guard activation == passActivation else { break }
            let result = await executor.autoPay(request, allowances: allowances, identity: identity)
            Logger.info("Automatic payment pass for a covered request ended as \(result)", context: "PaykitAllowance")
            switch result {
            case .started:
                started.insert(request.id)
                // Released only once the journal it left is loaded, which then keeps it hidden.
                await reloadLocalState()
            case .manual, .notCovered:
                manualRequestIds[request.id] = signature
            case .deferred:
                break
            }
            // A pass that outlived its activation, as when allowances were turned off, keeps no deferral.
            if result == .deferred, activation == passActivation {
                deferredRequestIds.insert(request.id)
            } else {
                deferredRequestIds.remove(request.id)
            }
            payingRequestIds.remove(request.id)
        }
        if !started.isEmpty {
            await refresh()
        }
        return !started.isEmpty || handedBack
    }

    /// Whether the allowance flow owns the request, so no sheet may open for it. A covered request belongs to the flow
    /// from the moment it arrives, even before the first pass over it, until that pass finds it manual.
    func isAutomaticallyHandling(_ request: PaykitPaymentRequest) async -> Bool {
        if isAwaitingAutomaticPayment(request) {
            return true
        }
        return await executor.isHandling(request.id)
    }

    /// Pending requests, without those an allowance is paying now or waiting to pay and those this wallet already paid.
    func payable(_ requests: [PaykitPaymentRequest]) -> [PaykitPaymentRequest] {
        requests.filter { !isKeptOffPending($0) }
    }

    /// Whether the pending views hide the request: an allowance is paying it, waits to pay it, or this wallet paid it.
    func isKeptOffPending(_ request: PaykitPaymentRequest) -> Bool {
        isPaying(request) || isDeferred(request) || hasSentPayment(request)
    }

    /// Whether the last pass deferred the request and an allowance still covers it.
    private func isDeferred(_ request: PaykitPaymentRequest) -> Bool {
        deferredRequestIds.contains(request.id) && isAwaitingAutomaticPayment(request)
    }

    /// Whether an automatic payment pass is paying the request now, before the journal shows the payment.
    func isPaying(_ request: PaykitPaymentRequest) -> Bool {
        payingRequestIds.contains(request.id)
    }

    /// Whether this wallet's records show it already paid the request, even while the ledger read back has no record of it.
    func hasSentPayment(_ request: PaykitPaymentRequest) -> Bool {
        request.direction == .incoming && request.billingPeriod == nil && localState.hasSentPayment(request.id)
    }

    /// Whether an automatic payment of the request has left the wallet and not settled yet.
    func isPayingAutomatically(_ request: PaykitPaymentRequest) -> Bool {
        localState.isPayingAutomatically(request.id)
    }

    /// Whether an allowance this wallet grants, or was asked to grant, could start covering the request's contact.
    func mayCover(_ request: PaykitPaymentRequest) -> Bool {
        allowances.contains {
            $0.isAllower && PubkyPublicKeyFormat.matches($0.counterparty, request.counterparty) &&
                ($0.lifecycleState == .proposed || $0.status(at: now()) == .active)
        }
    }

    private func isAwaitingAutomaticPayment(_ request: PaykitPaymentRequest) -> Bool {
        // A failed automatic payment hands the request to the user, as its acceptance did before it was deferred.
        request.requiresAcceptance && request.billingPeriod == nil && coversRequest(request) && manualRequestIds[request.id] != allowancesSignature
            && !localState.hasFailedAutomaticPayment(request.id)
    }

    static let acceptanceClockTolerance: TimeInterval = 30

    /// An on-chain miner fee falls outside an allowance's limits, so only a Lightning endpoint pays automatically.
    static let automaticPaymentEndpointIdentifiers: Set<String> = Set(allowedPaymentEndpointIdentifiers.filter {
        $0 == PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue || $0 == PublicPaykitService.MethodId.bitcoinLightningLnurl.rawValue
    })

    static let allowedPaymentEndpointIdentifiers: [String] = PaykitIssuerInterop.supportedEndpointIdentifiers(
        PublicPaykitService.MethodId.publishableMethodIds.filter { $0 != .usdtArbitrum }.map(\.rawValue),
        network: Env.network
    )
}

/// Allowance outcomes reach the user as a notification banner when notifications are allowed, or as a toast.
enum PaykitAllowanceNotifier {
    /// `skipsWhileActive` posts nothing while the app is in the foreground, for an outcome whose request the app
    /// already shows in-app.
    @MainActor
    static func post(
        title: String,
        body: String,
        skipsWhileActive: Bool = false,
        fallback: @escaping @MainActor () -> Void
    ) {
        guard shouldPost(skipsWhileActive: skipsWhileActive, isAppActive: UIApplication.shared.applicationState == .active) else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                fallback()
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["bitkit_action": "paykit_allowance"]
            do {
                try await center.add(UNNotificationRequest(identifier: "paykit-allowance-\(UUID().uuidString)", content: content, trigger: nil))
            } catch {
                fallback()
            }
        }
    }

    static func shouldPost(skipsWhileActive: Bool, isAppActive: Bool) -> Bool {
        !(skipsWhileActive && isAppActive)
    }
}
