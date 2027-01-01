import Combine
import Foundation
import LDKNode
import os
import Paykit

protocol PaykitAllowanceSdkHandling: Sendable {
    func linkedPeers() async throws -> [LinkedPeerRecord]
    func listAllowances(filter: Paykit.AllowanceFilter) async throws -> [Paykit.AllowanceRecord]
    func proposeAllowance(
        counterparty: String,
        localRole: Paykit.AllowanceLocalRole,
        terms: Paykit.AllowanceTerms
    ) async throws -> Paykit.AllowanceRecord
    func acceptAllowance(
        counterparty: String,
        allowanceId: String,
        expectedProposalStreamItemId: UInt64,
        admit: @Sendable () async throws -> Void
    ) async throws -> Paykit.AllowanceRecord
    func rejectAllowance(counterparty: String, allowanceId: String) async throws -> Paykit.AllowanceRecord
    func endAllowance(counterparty: String, allowanceId: String) async throws -> Paykit.AllowanceRecord
    @discardableResult
    func receivePrivateMessages(counterparty: String) async throws -> Paykit.PrivateStreamIntakeReport
    @discardableResult
    func processOutboundPrivateMessages(counterparty: String) async throws -> Paykit.OutboundPrivateSendReport
    func allowanceAccountingState() async throws -> Paykit.AllowanceAccountingState?
    func reconcileAllowanceAccounting(_ reconciliation: Paykit.AllowanceAccountingReconciliation) async throws -> Paykit.AllowanceAccountingState
    func evaluateAllowanceCandidates(scope: Paykit.PaymentRequestScope, trustedTime: String) async throws -> [Paykit.AllowanceCandidate]
    /// `admit` runs under the SDK lock right before the acceptance, after any wait for the lock, and may refuse it.
    func acceptPaymentRequestAutomatically(
        scope: Paykit.PaymentRequestScope,
        selection: Paykit.AllowanceSelectionInput,
        checks: Paykit.PaymentExecutionChecks,
        admit: @Sendable () async throws -> Void
    ) async throws -> Paykit.AllowanceAssociationRecord
    func reserveAutomaticPayment(
        occurrence: Paykit.PaymentOccurrence,
        expectedAssociationRevision: UInt64,
        checks: Paykit.PaymentExecutionChecks
    ) async throws -> Paykit.PaymentAttemptDecision
    func reserveManualPayment(occurrence: Paykit.PaymentOccurrence, checks: Paykit.PaymentExecutionChecks) async throws -> Paykit
        .PaymentAttemptDecision
    func beginPaymentExecution(attemptId: String, checks: Paykit.PaymentExecutionChecks) async throws -> Paykit.PaymentAttemptDecision
    @discardableResult
    func recordPaymentOutcome(_ report: Paykit.PaymentOutcomeReport) async throws -> Paykit.PaymentAttemptRecord
    @discardableResult
    func markPaymentManualOnly(occurrence: Paykit.PaymentOccurrence) async throws -> Paykit.PaymentOccurrenceRecord
}

extension PaykitSdkService: PaykitAllowanceSdkHandling {}

/// Local Allowance state kept per identity: the USD labels of each grant, and the execution journal that restart
/// recovery reads. The SDK ledger stays authoritative for admission.
struct PaykitAllowanceLocalState: Codable, Equatable {
    struct Group: Codable, Equatable {
        let id: String
        let counterparty: String
        let limits: PaykitAllowanceLimits
        var allowanceIds: [String]
        let createdAt: Date
    }

    enum Stage: String, Codable {
        case prepared
        case submitted
        case sending
        case sent
        case succeeded
        case failed
        case unknown

        var isTerminal: Bool {
            self == .succeeded || self == .failed
        }
    }

    struct JournalEntry: Codable, Equatable {
        let attemptId: String
        let isAutomatic: Bool
        let requestId: PaykitPaymentRequest.ID
        let allowanceId: String?
        let amountSats: UInt64
        let paymentEndpointIdentifier: String
        var paymentHash: String?
        var onchainAddress: String?
        var transactionId: String?
        var stage: Stage
        let createdAt: Date
        /// The payee's payment list this attempt consumed and the one it replaced, so a failure releases it after a restart.
        var paymentListVersion: UInt64? = nil
        var previousPaymentListVersion: UInt64? = nil
    }

    var groups: [Group] = []
    var journal: [JournalEntry] = []
    var presentedProposalIds: Set<String> = []
    /// Offers this wallet accepts by itself, marked before the accept, until "Allowance Added" is shown for them.
    var unannouncedOfferIds: Set<String> = []
    var notifiedRequestIds: Set<String> = []
    var lastTrustedTime: Date?
    /// The highest ledger revision this wallet has read; automatic payments stop while the ledger is below it.
    var ledgerRevisionFloor: UInt64?
    /// Automatic payments admitted by this wallet, counted against each monthly limit next to the ledger's own.
    var automaticSpends: [AutomaticSpend] = []
    /// Scoped ids of allowances seen ended or declined, which never pay automatically again.
    var endedAllowanceIds: Set<String> = []

    struct AutomaticSpend: Codable, Equatable {
        let attemptId: String
        let counterparty: String
        let allowanceId: String
        let amountSats: UInt64
        let admittedAt: Date
    }

    /// Whether this wallet's journal shows a payment of the request that may have left the wallet.
    func hasSentPayment(_ requestId: PaykitPaymentRequest.ID) -> Bool {
        journal.contains {
            [.sending, .sent, .unknown, .succeeded].contains($0.stage) && $0.requestId.paymentRequestId == requestId.paymentRequestId &&
                PubkyPublicKeyFormat.matches($0.requestId.counterparty, requestId.counterparty)
        }
    }

    /// Whether the automatic payment of the request failed and nothing else was sent for it, so it is the user's to pay.
    func hasFailedAutomaticPayment(_ requestId: PaykitPaymentRequest.ID) -> Bool {
        let entries = journal.filter {
            $0.requestId.paymentRequestId == requestId.paymentRequestId && PubkyPublicKeyFormat.matches(
                $0.requestId.counterparty,
                requestId.counterparty
            )
        }
        return entries.contains { $0.isAutomatic && $0.stage == .failed } && entries.allSatisfy { $0.stage == .failed }
    }

    /// Whether an automatic payment of the request has left the wallet and not settled yet.
    func isPayingAutomatically(_ requestId: PaykitPaymentRequest.ID) -> Bool {
        journal.contains {
            $0.isAutomatic && [.sending, .sent, .unknown].contains($0.stage) && $0.requestId.paymentRequestId == requestId.paymentRequestId &&
                PubkyPublicKeyFormat.matches($0.requestId.counterparty, requestId.counterparty)
        }
    }

    /// Keeps the higher floor, every spend and every ended allowance of both states, so a restore never lowers them.
    func withChecks(from other: PaykitAllowanceLocalState) -> PaykitAllowanceLocalState {
        var merged = self
        merged.ledgerRevisionFloor = [ledgerRevisionFloor, other.ledgerRevisionFloor].compactMap { $0 }.max()
        let knownAttemptIds = Set(automaticSpends.map(\.attemptId))
        merged.automaticSpends += other.automaticSpends.filter { !knownAttemptIds.contains($0.attemptId) }
        merged.endedAllowanceIds.formUnion(other.endedAllowanceIds)
        return merged
    }

    /// Allowance ids are unique only within one link, so a group also matches its counterparty.
    func group(containing allowanceId: String, counterparty: String) -> Group? {
        groups.first { $0.allowanceIds.contains(allowanceId) && PubkyPublicKeyFormat.matches($0.counterparty, counterparty) }
    }
}

extension PaykitAllowanceLocalState {
    /// A record saved by an earlier build may lack newer keys; they start empty instead of discarding the record.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groups = try container.decodeIfPresent([Group].self, forKey: .groups) ?? []
        journal = try container.decodeIfPresent([JournalEntry].self, forKey: .journal) ?? []
        presentedProposalIds = try container.decodeIfPresent(Set<String>.self, forKey: .presentedProposalIds) ?? []
        unannouncedOfferIds = try container.decodeIfPresent(Set<String>.self, forKey: .unannouncedOfferIds) ?? []
        notifiedRequestIds = try container.decodeIfPresent(Set<String>.self, forKey: .notifiedRequestIds) ?? []
        lastTrustedTime = try container.decodeIfPresent(Date.self, forKey: .lastTrustedTime)
        ledgerRevisionFloor = try container.decodeIfPresent(UInt64.self, forKey: .ledgerRevisionFloor)
        automaticSpends = try container.decodeIfPresent([AutomaticSpend].self, forKey: .automaticSpends) ?? []
        endedAllowanceIds = try container.decodeIfPresent(Set<String>.self, forKey: .endedAllowanceIds) ?? []
    }
}

protocol PaykitAllowanceStoring: Sendable {
    func load(identity: String) throws -> PaykitAllowanceLocalState
    func save(_ state: PaykitAllowanceLocalState, identity: String) throws
    /// Whether automatic payments are paused since the wallet was restored from a backup, until the user resumes them.
    func isPausedAfterRestore() throws -> Bool
    func setPausedAfterRestore(_ isPaused: Bool) throws
}

struct PaykitAllowanceKeychainStore: PaykitAllowanceStoring {
    private typealias Stored = [String: PaykitAllowanceLocalState]

    private static let backupChanged = PassthroughSubject<Void, Never>()
    static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        backupChanged.eraseToAnyPublisher()
    }

    func load(identity: String) throws -> PaykitAllowanceLocalState {
        try loadAll()[identity] ?? PaykitAllowanceLocalState()
    }

    func save(_ state: PaykitAllowanceLocalState, identity: String) throws {
        var all = try loadAll()
        let previous = all[identity]
        all[identity] = state
        try Keychain.upsert(key: .paykitAllowanceState, data: JSONEncoder().encode(all))
        // The trusted-time watermark moves on every eligibility check; only a change to the rest needs a new backup.
        var unchanged = state
        unchanged.lastTrustedTime = previous?.lastTrustedTime
        if unchanged != previous {
            Self.backupChanged.send()
        }
    }

    /// Kept on this device only and never in a backup, so every restore pauses automatic payments again.
    func isPausedAfterRestore() throws -> Bool {
        try Keychain.load(key: .paykitAllowancesPausedAfterRestore) != nil
    }

    func setPausedAfterRestore(_ isPaused: Bool) throws {
        if isPaused {
            try Keychain.upsert(key: .paykitAllowancesPausedAfterRestore, data: Data([1]))
        } else {
            try Keychain.delete(key: .paykitAllowancesPausedAfterRestore)
        }
    }

    /// Nil when the state can't be read, so the rest of the wallet backup still goes out.
    func backupSnapshot() -> PaykitAllowanceStateBackups? {
        do {
            var byIdentity: [String: PaykitAllowanceStateBackup] = [:]
            for (identity, state) in try loadAll() {
                byIdentity[PubkyPublicKeyFormat.normalized(identity) ?? identity] = PaykitAllowanceStateBackup(state)
            }
            return PaykitAllowanceStateBackups(byIdentity)
        } catch {
            Logger.warn("Left allowance state out of the wallet backup: \(error)", context: "PaykitAllowance")
            return nil
        }
    }

    /// Restores each identity's state it can read over the local one; identities the backup lacks keep theirs. The automatic
    /// payment checks merge with the local ones, so a restore never weakens them. A failure here never stops the rest of the
    /// wallet restore. A ledger revision floor only holds next to the ledger it was read from, so a backup without one drops it.
    func restoreBackup(_ snapshot: PaykitAllowanceStateBackups, keepsLedgerFloors: Bool = true) {
        var all = (try? loadAll()) ?? [:]
        for (identity, backup) in snapshot.byIdentity {
            do {
                let key = PubkyPublicKeyFormat.normalized(identity) ?? identity
                var restored = try backup.restored()
                if !keepsLedgerFloors {
                    restored.ledgerRevisionFloor = nil
                }
                all[key] = all[key].map(restored.withChecks(from:)) ?? restored
            } catch {
                Logger.warn("Skipped an unreadable allowance state in a backup: \(error)", context: "PaykitAllowance")
            }
        }
        do {
            try Keychain.upsert(key: .paykitAllowanceState, data: JSONEncoder().encode(all))
        } catch {
            Logger.warn("Failed to restore allowance state: \(error)", context: "PaykitAllowance")
        }
    }

    private func loadAll() throws -> Stored {
        guard let data = try Keychain.load(key: .paykitAllowanceState) else { return [:] }
        do {
            return try JSONDecoder().decode(Stored.self, from: data)
        } catch {
            // Never replaced by a save: a record this build can't read keeps every identity's journal for a later one.
            Logger.warn("Failed to read Paykit allowance state: \(error)", context: "PaykitAllowance")
            throw error
        }
    }
}

/// The side effects of paying one request, behind a protocol so the admission logic is testable without a node.
protocol PaykitAllowancePaying: Sendable {
    func resolve(_ request: PaykitPaymentRequest, eligibleIdentifiers: [String]) async throws -> PrivatePaykitAllowancePayment?
    /// Consumes the list for the journaled attempt `owner`, only while the list consumed so far is `expectedPreviousVersion`.
    func consumePaymentList(
        publicKey: String,
        context: PrivatePaykitPaymentContext,
        attemptId: UUID,
        owner: String,
        expectedPreviousVersion: UInt64?
    ) async throws
    func resolvePaymentList(publicKey: String, context: PrivatePaykitPaymentContext, attemptId: UUID, outcome: PrivatePaymentListSendOutcome) async
    func claimForExecution(_ request: PaykitPaymentRequest) async throws
    /// The contact's list version consumed so far.
    func consumedPaymentListVersion(publicKey: String) async -> UInt64?
    /// Rolls back a list a failed automatic payment consumed, when `owner` consumed the contact's current version.
    /// Returns false only when the rollback could not be saved, so recovery tries it again.
    func releaseConsumedPaymentList(publicKey: String, version: UInt64, previousVersion: UInt64?, owner: String) async -> Bool
    /// Keeps this device the local owner of the request across the automatic Acceptance, as the manual flow does, so a
    /// request that was accepted but never paid comes back to the payer as an ordinary Payment Request.
    /// Returns whether this call added the intent, so a refused acceptance never drops one the manual flow saved.
    @discardableResult
    func recordAcceptanceIntent(_ request: PaykitPaymentRequest, identity: String) async throws -> Bool
    func discardAcceptanceIntent(_ request: PaykitPaymentRequest, identity: String) async
    func ensurePaymentAllowed(_ request: PaykitPaymentRequest) async throws
    func prepareProof(_ request: PaykitPaymentRequest, paymentAppId: String, paymentEndpointIdentifier: String, allowanceId: String?) async throws
    func associateLightningPayment(_ request: PaykitPaymentRequest, paymentHash: String) async throws
    func payLightning(_ request: PaykitPaymentRequest, bolt11: String, sats: UInt64?) async throws
    /// Removes the proof only when the submission error proves nothing reached the node; returns whether it did.
    func failLightningPayment(paymentHash: String, submissionError: Error) async -> Bool
    /// Whether the submission error proves nothing reached the node.
    func submissionSentNothing(_ submissionError: Error) async -> Bool
    /// Removes `requestId`'s Lightning proof for `paymentHash`, for an attempt recovery ends as failed; false when it could
    /// not be saved.
    func removeLightningProof(paymentHash: String, requestId: PaykitPaymentRequest.ID, identity: String) async -> Bool
    func cancelProofPreparation(_ request: PaykitPaymentRequest) async
}

struct PaykitAllowanceLivePayer: PaykitAllowancePaying {
    func resolve(_ request: PaykitPaymentRequest, eligibleIdentifiers: [String]) async throws -> PrivatePaykitAllowancePayment? {
        try await PrivatePaykitService.shared.resolveAllowancePayment(request, eligibleIdentifiers: eligibleIdentifiers)
    }

    func consumePaymentList(
        publicKey: String,
        context: PrivatePaykitPaymentContext,
        attemptId: UUID,
        owner: String,
        expectedPreviousVersion: UInt64?
    ) async throws {
        try await PrivatePaykitService.shared.consumePrivatePaymentList(
            publicKey: publicKey,
            context: context,
            attemptId: attemptId,
            owner: owner,
            expectedPreviousVersion: .some(expectedPreviousVersion)
        )
    }

    func resolvePaymentList(
        publicKey: String,
        context: PrivatePaykitPaymentContext,
        attemptId: UUID,
        outcome: PrivatePaymentListSendOutcome
    ) async {
        do {
            try await PrivatePaykitService.shared.resolvePrivatePaymentListConsumption(
                publicKey: publicKey,
                context: context,
                attemptId: attemptId,
                outcome: outcome
            )
        } catch {
            Logger.error("Failed to resolve private Paykit payment list consumption: \(error)", context: "PaykitAllowance")
        }
    }

    func claimForExecution(_ request: PaykitPaymentRequest) async throws {
        try await PaykitPaymentRequestService().claimForPayment(request)
    }

    func consumedPaymentListVersion(publicKey: String) async -> UInt64? {
        await PrivatePaykitService.shared.consumedPaymentListVersion(publicKey: publicKey)
    }

    func releaseConsumedPaymentList(publicKey: String, version: UInt64, previousVersion: UInt64?, owner: String) async -> Bool {
        do {
            try await PrivatePaykitService.shared.releaseConsumedPaymentList(
                publicKey: publicKey,
                version: version,
                previousVersion: previousVersion,
                owner: owner
            )
            return true
        } catch {
            Logger.warn("Failed to release a payment list a failed automatic payment consumed: \(error)", context: "PaykitAllowance")
            return false
        }
    }

    @discardableResult
    func recordAcceptanceIntent(_ request: PaykitPaymentRequest, identity: String) async throws -> Bool {
        let store = PaykitPaymentRequestIdStore(key: .paykitAcceptedPaymentRequests)
        var ids = try store.load(identity: identity)
        guard ids.insert(request.id).inserted else { return false }
        try store.save(ids, identity: identity)
        return true
    }

    func discardAcceptanceIntent(_ request: PaykitPaymentRequest, identity: String) async {
        let store = PaykitPaymentRequestIdStore(key: .paykitAcceptedPaymentRequests)
        do {
            try store.save(store.load(identity: identity).subtracting([request.id]), identity: identity)
        } catch {
            Logger.warn("Failed to discard an allowance acceptance intent: \(error)", context: "PaykitAllowance")
        }
    }

    func ensurePaymentAllowed(_ request: PaykitPaymentRequest) async throws {
        try await PaykitPaymentRequestService().ensurePaymentAllowed(request)
    }

    func prepareProof(_ request: PaykitPaymentRequest, paymentAppId: String, paymentEndpointIdentifier: String, allowanceId: String?) async throws {
        guard let kind = PaykitPaymentProofKind(paymentEndpointIdentifier: paymentEndpointIdentifier) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        try await PaykitPaymentProofService.shared.prepare(
            request: request,
            paymentAppId: paymentAppId,
            paymentEndpointIdentifier: paymentEndpointIdentifier,
            kind: kind,
            allowanceId: allowanceId
        )
    }

    func associateLightningPayment(_ request: PaykitPaymentRequest, paymentHash: String) async throws {
        try await PaykitPaymentProofService.shared.associateLightningPayment(request, paymentHash: paymentHash)
    }

    /// Routing fees fall outside the allowance's limits, so an automatic payment may spend at most 1% of its amount on them.
    static func routeParameters(amountSats: UInt64) -> RouteParametersConfig {
        RouteParametersConfig(
            maxTotalRoutingFeeMsat: amountSats * 10,
            maxTotalCltvExpiryDelta: 1008,
            maxPathCount: 10,
            maxChannelSaturationPowerOfHalf: 2
        )
    }

    func payLightning(_ request: PaykitPaymentRequest, bolt11: String, sats: UInt64?) async throws {
        _ = try await LightningService.shared.send(
            bolt11: bolt11,
            sats: sats,
            params: Self.routeParameters(amountSats: request.allowanceAmountSats),
            // Checked again after the send's last await, so a contact blocked since the executor's check isn't paid.
            // Any failure here sent nothing, so it ends as a refusal the proof service treats as unsent.
            recheckBeforeSubmission: { try await Self.recheckBeforeSubmission { try await ensurePaymentAllowed(request) } },
            beforeSubmission: { try PaykitPaymentRequest.checkPaymentDeadline(request.paymentDeadline) }
        )
    }

    /// Runs `check` as a refusal: an expired request stays expired and any other failure becomes `requestUnavailable`.
    static func recheckBeforeSubmission(_ check: () async throws -> Void) async throws {
        do {
            try await check()
        } catch PaykitPaymentRequestError.requestExpired {
            throw PaykitPaymentRequestError.requestExpired
        } catch {
            throw PaykitPaymentRequestError.requestUnavailable
        }
    }

    func failLightningPayment(paymentHash: String, submissionError: Error) async -> Bool {
        await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: paymentHash, submissionError: submissionError)
    }

    func submissionSentNothing(_ submissionError: Error) -> Bool {
        PaykitPaymentProofService.submissionSentNothing(submissionError)
    }

    func removeLightningProof(paymentHash: String, requestId: PaykitPaymentRequest.ID, identity: String) async -> Bool {
        await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: paymentHash, requestId: requestId, identity: identity)
    }

    func cancelProofPreparation(_ request: PaykitPaymentRequest) async {
        await PaykitPaymentProofService.shared.cancelPreparation(request)
    }
}

enum PaykitAllowanceEvent: Equatable {
    case paidAutomatically(counterparty: String, amountSats: UInt64, paymentId: String)
    case limitReached(counterparty: String, amountSats: UInt64)
    case ledgerChanged
    /// An automatic payment is about to leave the wallet; its spend is backed up at once.
    case paymentLeaving
}

enum PaykitAllowanceAutoPayResult: Equatable {
    /// No accepted Allowance covers the request's link.
    case notCovered
    /// An Allowance exists but this request stays on the manual flow (over a limit, ended, no payable endpoint).
    case manual
    /// The payment was handed to the node; the outcome arrives through the payment events.
    case started
    /// The payee has not published a payment list newer than the one last paid; the next refresh tries again.
    case deferred
}

enum PaykitAllowanceManualPaymentError: LocalizedError {
    case alreadyRecorded

    var errorDescription: String? {
        t("subscriptions__allowance_payment_in_progress")
    }
}

/// Runs Allowance admission for incoming requests through the SDK: evaluate, capacity preflight, automatic
/// Acceptance, reserve, begin, pay, record the outcome. The wallet journals every attempt before handoff so a
/// restart resolves it from the node instead of paying again.
actor PaykitAllowanceExecutor {
    static let shared = PaykitAllowanceExecutor()

    /// Spends kept for the monthly limit: two of the longest windows.
    private static let spendRetention: TimeInterval = 62 * 24 * 60 * 60
    private static let sentStages: Set<PaykitAllowanceLocalState.Stage> = [.submitted, .sending, .sent, .succeeded, .unknown]

    private static let eventSubject = PassthroughSubject<PaykitAllowanceEvent, Never>()

    nonisolated static var eventPublisher: AnyPublisher<PaykitAllowanceEvent, Never> {
        eventSubject.eraseToAnyPublisher()
    }

    private let sdk: any PaykitAllowanceSdkHandling
    private let store: any PaykitAllowanceStoring
    private let payer: any PaykitAllowancePaying
    private let lightningLookup: any PaykitLightningPaymentProofLookingUp
    private let sendHistory: PaykitSendHistory
    private var loggedOpenAttemptIds: Set<String> = []
    private let openPayments: OnchainOpenPayments
    private let now: @Sendable () -> Date
    /// Held from an automatic payment's ended check to its handoff, and from saving an End to the SDK's End.
    private let handoffLock = PaykitAllowanceHandoffLock()
    private var inFlightRequestIds = Set<PaykitPaymentRequest.ID>()
    /// Manual payments from the start of their attempt until they are marked as going out or have ended. Recovery would take
    /// one in between for never sent.
    private var manualRuns: [UUID: ManualRun] = [:]
    /// Requests whose payment in progress already sent its acceptance on failure, so autoPay does not send it again.
    private var acceptanceSentRequestIds = Set<PaykitPaymentRequest.ID>()
    private(set) var activeIdentity: String?

    init(
        sdk: any PaykitAllowanceSdkHandling = PaykitSdkService.shared,
        store: any PaykitAllowanceStoring = PaykitAllowanceKeychainStore(),
        payer: any PaykitAllowancePaying = PaykitAllowanceLivePayer(),
        lightningLookup: any PaykitLightningPaymentProofLookingUp = PaykitLightningPaymentProofLookup(),
        sendHistory: PaykitSendHistory = PaykitSendHistory(),
        openPayments: OnchainOpenPayments = .shared,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sdk = sdk
        self.store = store
        self.payer = payer
        self.lightningLookup = lightningLookup
        self.sendHistory = sendHistory
        self.openPayments = openPayments
        self.now = now
    }

    /// False while allowances are off: no new automatic payment starts, but sent ones still settle. Outside the actor, so
    /// turning allowances off takes effect before the caller returns, ahead of any acceptance queued on the actor.
    private nonisolated let isAdmitting = OSAllocatedUnfairLock(initialState: true)

    func activate(identity: String?) {
        activeIdentity = identity
        isAdmitting.withLock { $0 = true }
    }

    nonisolated func stopAdmitting() {
        isAdmitting.withLock { $0 = false }
    }

    /// Stops new automatic payments for `identity` and settles the ones already sent, or left open by a kill.
    func pause(identity: String?) async {
        stopAdmitting()
        guard let identity, identity != activeIdentity else { return }
        activeIdentity = identity
        await recover(identity: identity)
    }

    private func admits(_ activation: String?) -> Bool {
        isAdmitting.withLock { $0 } && activeIdentity == activation
    }

    // MARK: Local state

    func localState(identity: String) -> PaykitAllowanceLocalState {
        (try? store.load(identity: identity)) ?? PaykitAllowanceLocalState()
    }

    func updateLocalState(identity: String, _ change: (inout PaykitAllowanceLocalState) -> Void) {
        var state = localState(identity: identity)
        change(&state)
        do {
            try store.save(state, identity: identity)
        } catch {
            Logger.warn("Failed to save Paykit allowance state: \(error)", context: "PaykitAllowance")
        }
    }

    func checkedUpdateLocalState(identity: String, _ change: (inout PaykitAllowanceLocalState) throws -> Void) throws {
        var state = try store.load(identity: identity)
        try change(&state)
        try store.save(state, identity: identity)
    }

    /// Adds another device's automatic payment checks to each identity's state, the higher floor, every spend and every
    /// ended allowance, and takes nothing else of its state. On this actor, as every other write of the state, so none
    /// is lost between a read and a save. Saves only an identity whose checks changed.
    func mergeChecks(_ checks: [String: PaykitAllowanceLocalState]) throws {
        for (identity, other) in checks {
            let key = PubkyPublicKeyFormat.normalized(identity) ?? identity
            let current = try store.load(identity: key)
            let merged = current.withChecks(from: other)
            if merged != current {
                try store.save(merged, identity: key)
            }
        }
    }

    /// Remembers every ended or declined allowance in `allowances`, so it never pays automatically again.
    func rememberEndedAllowances(identity: String, allowances: [PaykitAllowance]) {
        let ended = Set(allowances.filter { [.ended, .rejected].contains($0.lifecycleState) }.map(\.scopedId))
        guard !ended.isSubset(of: localState(identity: identity).endedAllowanceIds) else { return }
        updateLocalState(identity: identity) { $0.endedAllowanceIds.formUnion(ended) }
    }

    /// Like `rememberEndedAllowances`, then `send` hands the End to the SDK, while no automatic payment sits between its
    /// ended check and its handoff. A failed save throws, so the End is not sent.
    func rememberEnding(identity: String, allowances: [PaykitAllowance], send: () async throws -> Void) async throws {
        try await handoffLock.withLock {
            try checkedUpdateLocalState(identity: identity) { $0.endedAllowanceIds.formUnion(allowances.map(\.scopedId)) }
            try await send()
        }
    }

    /// False when `ledger` is older than one this wallet has read, or missing after one was read; otherwise raises the floor to it.
    /// A floor that cannot be saved throws, so nothing acts on that ledger.
    private func acceptsLedger(_ ledger: Paykit.AllowanceAccountingState?, identity: String) throws -> Bool {
        let floor = try store.load(identity: identity).ledgerRevisionFloor
        guard let ledger else { return floor == nil }
        if let floor, ledger.revision <= floor {
            return ledger.revision == floor
        }
        try checkedUpdateLocalState(identity: identity) { $0.ledgerRevisionFloor = max($0.ledgerRevisionFloor ?? 0, ledger.revision) }
        return true
    }

    /// True while the ledger read is older than one this wallet has read, which keeps automatic payments paused.
    func isLedgerBehind(identity: String) async -> Bool {
        await (try? checkedIsLedgerBehind(identity: identity)) ?? false
    }

    /// Like `isLedgerBehind(identity:)`, but throws when the ledger can't be read.
    func checkedIsLedgerBehind(identity: String) async throws -> Bool {
        guard let floor = localState(identity: identity).ledgerRevisionFloor else { return false }
        guard let ledger = try await sdk.allowanceAccountingState() else { return true }
        return ledger.revision < floor
    }

    /// Takes the ledger read now as current, so automatic payments resume from it. This wallet's own spends, paid requests and
    /// ended allowances still apply, so the limits it already used stay used.
    func acceptCurrentLedger(identity: String) async throws {
        let ledger = try await sdk.allowanceAccountingState()
        try checkedUpdateLocalState(identity: identity) { $0.ledgerRevisionFloor = ledger?.revision }
    }

    /// True from a wallet restore until the user resumes automatic payments, also when no allowance this wallet pays through
    /// existed at the restore: the pause is kept per device, not per allowance. A pause that can't be read counts as paused.
    func isPausedAfterRestore() -> Bool {
        (try? store.isPausedAfterRestore()) ?? true
    }

    /// Ends the pause a wallet restore started; the restored spends, paid requests and ended allowances still apply.
    func resumeAfterRestore() throws {
        try store.setPausedAfterRestore(false)
    }

    func isHandling(_ requestId: PaykitPaymentRequest.ID) -> Bool {
        inFlightRequestIds.contains(requestId)
    }

    /// Trusted time for eligibility: the real clock, never earlier than the last value given to the SDK,
    /// because the SDK refuses a watermark that moves backwards.
    func trustedTime(identity: String) -> String {
        var date = now()
        updateLocalState(identity: identity) { state in
            if let last = state.lastTrustedTime, last > date {
                date = last
            }
            state.lastTrustedTime = date
        }
        return PaykitAllowanceTime.format(date)
    }

    // MARK: Ledger

    /// Brings the SDK ledger to a reconciled state. A wallet with no ledger attests an empty history: it has never
    /// paid through an Allowance. After a restore, outcomes come from the journal and the stored payments. Throws `ledgerBehind`, writing
    /// nothing, when the ledger is behind one this wallet has read.
    @discardableResult
    func ensureReconciled(identity: String) async throws -> Paykit.AllowanceAccountingState {
        let current = try await sdk.allowanceAccountingState()
        guard try acceptsLedger(current, identity: identity) else { throw PaykitAllowanceError.ledgerBehind }
        if let current, !current.requiresReconciliation {
            return current
        }

        let history = current?.history ?? Paykit.AllowanceAccountingHistory(associations: [], occurrences: [], watermarks: [])
        var outcomes: [Paykit.PaymentOutcomeReport] = []
        for attempt in history.occurrences.flatMap(\.attempts) {
            // Throws while a restore runs and until Spark lists its payments, so a restore reconciles only once both can answer.
            if let outcome = try await verifiedOutcome(for: attempt, identity: identity) {
                outcomes.append(Paykit.PaymentOutcomeReport(attemptId: attempt.attemptId, outcome: outcome))
            }
        }
        let reconciled = try await sdk.reconcileAllowanceAccounting(
            Paykit.AllowanceAccountingReconciliation(
                expectedRevision: current?.revision,
                history: history,
                outcomes: outcomes,
                trustedTime: trustedTime(identity: identity)
            )
        )
        Logger.info("Reconciled Paykit allowance accounting with \(outcomes.count) verified outcomes", context: "PaykitAllowance")
        guard try acceptsLedger(reconciled, identity: identity) else { throw PaykitAllowanceError.ledgerBehind }
        return reconciled
    }

    /// Resolves attempts a crash or kill left open. Prepared attempts never got a handoff and are released;
    /// submitted ones are settled from the stored payments and Spark. Nothing is paid again.
    func recover(identity: String) async {
        // What the backup brings can show a payment that nothing else knows. The wallet's start after it recovers them.
        guard await !sendHistory.isRestoring() else { return }
        do {
            // No ledger means nothing was ever admitted, so there is nothing to recover and no reason to create one at launch.
            guard try await sdk.allowanceAccountingState() != nil else { return }
            // Needs no payment history, so it runs before reconciliation, which waits for it.
            await retryPaymentListReleases(identity: identity)
            let state = try await ensureReconciled(identity: identity)
            // A failed attempt paid nothing, so it stops counting, also when the journal no longer holds it.
            let failedIds = Set(state.history.occurrences.flatMap(\.attempts).filter { $0.status == .failed }.map(\.attemptId))
            if localState(identity: identity).automaticSpends.contains(where: { failedIds.contains($0.attemptId) }) {
                updateLocalState(identity: identity) { $0.automaticSpends.removeAll { failedIds.contains($0.attemptId) } }
            }
            // One journal read for the whole pass: each attempt appears once, so a stage changed below is never read again.
            let journalStages = Dictionary(
                localState(identity: identity).journal.map { ($0.attemptId, $0.stage) },
                uniquingKeysWith: { first, _ in first }
            )
            for occurrence in state.history.occurrences {
                let requestId = PaykitPaymentRequest.ID(
                    paymentRequestId: occurrence.key.request.paymentRequestId,
                    counterparty: occurrence.key.request.counterparty
                )
                // A payment in progress owns its attempts; checked per occurrence, since one can start while this loop awaits.
                guard !isBeingPaid(requestId) else { continue }
                for attempt in occurrence.attempts {
                    switch attempt.status {
                    case .prepared:
                        // A ledger saved before the handoff still says prepared; the journal knows it was sent.
                        guard attempt.epoch == state.epoch else { continue }
                        // It may have been sent without a trace here. A payment that shows up settles it, else it stays open.
                        if mayHaveBeenSentUnrecorded(attemptId: attempt.attemptId, identity: identity) {
                            try await settleWhenKnown(attempt, identity: identity)
                            continue
                        }
                        // Read now: a payment of it can have run and gone out while this pass waited for the lookup of another one
                        let stage = localState(identity: identity).journal.first { $0.attemptId == attempt.attemptId }?.stage
                        guard !isBeingPaid(requestId), !(stage.map(Self.sentStages.contains) ?? false) else { continue }
                        try await record(attemptId: attempt.attemptId, outcome: .failed, identity: identity)
                    case .submitted, .unknown:
                        if try await settleWhenKnown(attempt, identity: identity) == .stillOpen, attempt.status == .submitted {
                            try await record(attemptId: attempt.attemptId, outcome: .unknown, identity: identity)
                        }
                    case .succeeded, .failed:
                        // Reconciliation can settle an attempt the journal still shows as open.
                        let outcome: Paykit.PaymentOutcome = attempt.status == .succeeded ? .succeeded : .failed
                        // The cached stage only skips settled attempts cheaply; a settlement while this loop awaited may have
                        // settled one since, so the move itself checks the current stage.
                        if let stage = journalStages[attempt.attemptId], !stage.isTerminal,
                           let entry = applyJournalOutcome(attemptId: attempt.attemptId, outcome: outcome, identity: identity, onlyIfOpen: true),
                           outcome == .failed
                        {
                            sendQueuedAcceptance(of: entry)
                            await releaseConsumedPaymentList(of: entry, identity: identity)
                        }
                    }
                }
            }
        } catch {
            Logger.warn("Paykit allowance recovery failed: \(error)", context: "PaykitAllowance")
        }
    }

    private enum Settling {
        case settled
        /// Nothing says yet what became of it.
        case stillOpen
        /// Spark cannot answer yet, or the proof could not be removed. The next recovery tries again.
        case notLookedUp
    }

    /// Records the outcome of an attempt that was or may have been sent, once a payment on record or Spark tells it.
    @discardableResult
    private func settleWhenKnown(_ attempt: Paykit.PaymentAttemptRecord, identity: String) async throws -> Settling {
        let verified: Paykit.PaymentOutcome?
        do {
            verified = try await verifiedOutcome(for: attempt, identity: identity)
        } catch {
            return .notLookedUp
        }
        guard let outcome = verified else { return .stillOpen }
        if outcome == .failed, await !removeUnsentLightningProof(attemptId: attempt.attemptId, identity: identity) {
            return .notLookedUp
        }
        if attempt.status == .prepared, outcome == .succeeded {
            // The SDK refuses to go from prepared to succeeded here. A reconciliation makes prepared attempts unknown itself
            _ = try await sdk.recordPaymentOutcome(Paykit.PaymentOutcomeReport(attemptId: attempt.attemptId, outcome: .unknown))
        }
        try await record(attemptId: attempt.attemptId, outcome: outcome, identity: identity)
        return .settled
    }

    /// The SDK's block codes for a request over an amount, count or period limit, as on Android.
    static let capacityBlockCodes: Set<String> = ["amount_outside_range", "period_amount_limit", "period_count_limit", "lifetime_amount_limit"]

    static func isCapacityBlock(_ reason: Paykit.AllowanceAccountingBlock) -> Bool {
        if case let .sharedRule(code) = reason {
            return capacityBlockCodes.contains(code)
        }
        return false
    }

    /// Whether a covered request goes back to the manual flow without waiting for the node, decided like an automatic payment:
    /// it waits only while an allowance with just the limits this wallet checks fits it. Limit Reached is raised only when no
    /// matching allowance fits at all. Allowances that all ended here hand the request back without it.
    func exceedsLimits(_ request: PaykitPaymentRequest, allowances: [PaykitAllowance], identity: String) async -> Bool {
        let covering = coveringAllowances(for: request, allowances: allowances)
        guard !covering.isEmpty else { return false }
        // Paused automatic payments keep the request manual, without waiting for the node.
        guard !isPausedAfterRestore() else { return true }
        let matching = unendedAllowances(covering, identity: identity)
        guard !matching.isEmpty else { return true }
        var attempts: [PaykitAllowanceCapacity.Attempt] = []
        do {
            let ledger = try await sdk.allowanceAccountingState()
            // A ledger behind this wallet keeps the request manual, without waiting for the node.
            guard (try? acceptsLedger(ledger, identity: identity)) == true else { return true }
            attempts = ledger.map { PaykitAllowanceCapacity.attempts(from: $0.history) } ?? []
        } catch {
            Logger.warn("Failed to read allowance accounting for the limit check: \(error)", context: "PaykitAllowance")
        }
        let localAttempts = PaykitAllowanceCapacity.attempts(from: localState(identity: identity).automaticSpends)
        switch PaykitAllowanceCapacity.fit(
            amountSats: request.allowanceAmountSats,
            allowances: matching,
            attempts: attempts,
            now: now(),
            localAttempts: localAttempts
        ) {
        case .automatic:
            return false
        case .uncheckedOnly:
            return true
        case .none:
            notifyLimitReached(request, identity: identity)
            return true
        }
    }

    private func coveringAllowances(for request: PaykitPaymentRequest, allowances: [PaykitAllowance]) -> [PaykitAllowance] {
        allowances.filter {
            $0.isAllower && $0.status(at: now()) == .active && PubkyPublicKeyFormat.matches($0.counterparty, request.counterparty)
        }
    }

    /// An End saved here stops an allowance even while the SDK still lists it as accepted.
    private func unendedAllowances(_ allowances: [PaykitAllowance], identity: String) -> [PaykitAllowance] {
        let ended = localState(identity: identity).endedAllowanceIds
        return allowances.filter { !ended.contains($0.scopedId) }
    }

    private struct PaymentHistoryUnavailable: Error {}

    /// Whether a Lightning attempt may have been paid without a trace here: from a backup taken before the send, or by the
    /// node of a version that kept no list of its sends.
    private func mayHaveBeenSentUnrecorded(attemptId: String, identity: String) -> Bool {
        guard let entry = localState(identity: identity).journal.first(where: { $0.attemptId == attemptId }) else { return false }
        return entry.paymentHash != nil && !sendHistory.recordsSends(entry.createdAt)
    }

    /// It stays open: it counts against its allowance until its period ends, its request stays hidden, and nothing pays it.
    private func logKeptOpen(attemptId: String) {
        guard loggedOpenAttemptIds.insert(attemptId).inserted else { return }
        Logger.info("Kept allowance attempt \(attemptId) open: an earlier payment may be missing here", context: "PaykitAllowance")
    }

    /// Throws `PaymentHistoryUnavailable` while a restore runs, and when the answer depends on Spark, which can't list its
    /// payments yet.
    private func verifiedOutcome(for attempt: Paykit.PaymentAttemptRecord, identity: String) async throws -> Paykit.PaymentOutcome? {
        guard await !sendHistory.isRestoring() else { throw PaymentHistoryUnavailable() }
        let mayBeUnrecorded = mayHaveBeenSentUnrecorded(attemptId: attempt.attemptId, identity: identity)
        guard attempt.status != .succeeded, attempt.status != .failed else { return nil }

        let journalEntry = localState(identity: identity).journal.first { $0.attemptId == attempt.attemptId }
        // A ledger from a backup can be older than the send, which the journal then tells. Only one that neither of them
        // saw go out was not paid
        if attempt.status == .prepared, journalEntry.map({ $0.stage == .prepared && $0.paymentHash == nil }) ?? true {
            return .failed
        }
        guard let entry = journalEntry else { return nil }
        switch entry.stage {
        case .prepared, .submitted:
            // The live journal is written before the send, but a restored snapshot may predate it, so a payment that
            // is on record decides, and without one only a record that would hold it.
            guard let paymentHash = entry.paymentHash else { return .failed }
            switch await lightningLookup.status(paymentHash: paymentHash) {
            case .succeeded:
                return .succeeded
            case .pending:
                return nil
            case .unknown where mayBeUnrecorded:
                logKeptOpen(attemptId: attempt.attemptId)
                return nil
            case .failed, .unknown:
                return .failed
            case .unavailable:
                throw PaymentHistoryUnavailable()
            }
        case .succeeded:
            return .succeeded
        case .failed:
            return .failed
        case .sending, .sent, .unknown:
            break
        }

        if let paymentHash = entry.paymentHash {
            switch await lightningLookup.status(paymentHash: paymentHash) {
            case .succeeded:
                return .succeeded
            case .failed:
                return .failed
            case .pending, .unknown:
                return nil
            case .unavailable:
                throw PaymentHistoryUnavailable()
            }
        }
        return entry.transactionId == nil ? nil : .succeeded
    }

    /// A failed payment has no proof to deliver, and a started proof left in place hides its request from the pending list.
    /// Removed before the outcome is saved, so a kill in between leaves the attempt open and recovery removes it again.
    private func removeUnsentLightningProof(attemptId: String, identity: String) async -> Bool {
        guard let entry = localState(identity: identity).journal.first(where: { $0.attemptId == attemptId }),
              !entry.stage.isTerminal, let paymentHash = entry.paymentHash
        else { return true }
        return await payer.removeLightningProof(paymentHash: paymentHash, requestId: entry.requestId, identity: identity)
    }

    private func record(attemptId: String, outcome: Paykit.PaymentOutcome, identity: String) async throws {
        try await sdk.recordPaymentOutcome(Paykit.PaymentOutcomeReport(attemptId: attemptId, outcome: outcome))
        // A settlement and recovery can both record one failure; only the call that ends the attempt releases its list.
        let entry = applyJournalOutcome(attemptId: attemptId, outcome: outcome, identity: identity, onlyIfOpen: outcome == .failed)
        if outcome == .failed {
            sendQueuedAcceptance(of: entry)
            await releaseConsumedPaymentList(of: entry, identity: identity)
        }
    }

    /// No proof follows a failed automatic payment, so the acceptance queued for it is sent now, whichever path recorded
    /// the failure. Sent on its own task, so a slow send never holds up settling other payments.
    private func sendQueuedAcceptance(of entry: PaykitAllowanceLocalState.JournalEntry?) {
        guard let entry, entry.isAutomatic else { return }
        if inFlightRequestIds.contains(entry.requestId) {
            acceptanceSentRequestIds.insert(entry.requestId)
        }
        let sdk = sdk
        let counterparty = entry.requestId.counterparty
        Task.detached {
            _ = try? await sdk.processOutboundPrivateMessages(counterparty: counterparty)
        }
    }

    /// A failed automatic payment leaves the payee's list usable for the manual payment that follows. The journal keeps
    /// the version until the release is saved, so recovery retries one that could not be.
    private func releaseConsumedPaymentList(of entry: PaykitAllowanceLocalState.JournalEntry?, identity: String) async {
        guard let entry, entry.isAutomatic, let version = entry.paymentListVersion else { return }
        let released = await payer.releaseConsumedPaymentList(
            publicKey: entry.requestId.counterparty,
            version: version,
            previousVersion: entry.previousPaymentListVersion,
            owner: entry.attemptId
        )
        guard released else { return }
        updateLocalState(identity: identity) { state in
            guard let index = state.journal.firstIndex(where: { $0.attemptId == entry.attemptId }) else { return }
            state.journal[index].paymentListVersion = nil
            state.journal[index].previousPaymentListVersion = nil
        }
    }

    private func retryPaymentListReleases(identity: String) async {
        for entry in localState(identity: identity).journal where entry.stage == .failed && entry.paymentListVersion != nil {
            await releaseConsumedPaymentList(of: entry, identity: identity)
        }
    }

    /// Moves the journal entry to the outcome, and announces an automatic payment only from the call that settles it,
    /// so a settlement event and recovery never both raise Payment Executed. Returns nil when the move can't be saved:
    /// the entry stays open, so a later settlement or recovery acts on it once instead of twice.
    @discardableResult
    private func applyJournalOutcome(
        attemptId: String,
        outcome: Paykit.PaymentOutcome,
        identity: String,
        onlyIfOpen: Bool = false
    ) -> PaykitAllowanceLocalState.JournalEntry? {
        var entry: PaykitAllowanceLocalState.JournalEntry?
        var settledEntry: PaykitAllowanceLocalState.JournalEntry?
        do {
            var state = try store.load(identity: identity)
            var isChanged = false
            // A failed attempt paid nothing, so it no longer counts against its limit.
            if outcome == .failed, state.automaticSpends.contains(where: { $0.attemptId == attemptId }) {
                state.automaticSpends.removeAll { $0.attemptId == attemptId }
                isChanged = true
            }
            if let index = state.journal.firstIndex(where: { $0.attemptId == attemptId }),
               !onlyIfOpen || !state.journal[index].stage.isTerminal
            {
                entry = state.journal[index]
                if outcome == .succeeded, state.journal[index].stage != .succeeded {
                    settledEntry = state.journal[index]
                }
                switch outcome {
                case .succeeded: state.journal[index].stage = .succeeded
                case .failed: state.journal[index].stage = .failed
                case .unknown: state.journal[index].stage = .unknown
                }
                isChanged = true
            }
            if isChanged {
                try store.save(state, identity: identity)
            }
        } catch {
            Logger.warn("Failed to save an allowance attempt's outcome: \(error)", context: "PaykitAllowance")
            entry = nil
            settledEntry = nil
        }
        Self.eventSubject.send(.ledgerChanged)
        if let entry = settledEntry, entry.isAutomatic, let paymentHash = entry.paymentHash {
            Self.eventSubject.send(
                .paidAutomatically(counterparty: entry.requestId.counterparty, amountSats: entry.amountSats, paymentId: paymentHash.lowercased())
            )
        }
        return entry
    }

    struct AutomaticPayment: Equatable {
        let requestId: PaykitPaymentRequest.ID
        let allowanceId: String
        let amountSats: UInt64
    }

    /// Read from the SDK ledger, which keeps every attempt, rather than the journal, which keeps only the newest ones.
    /// Nil when the ledger can't be read, so the caller keeps what it showed.
    func succeededAutomaticPayments(identity: String) async -> [AutomaticPayment]? {
        let state: Paykit.AllowanceAccountingState?
        do {
            state = try await sdk.allowanceAccountingState()
        } catch {
            Logger.warn("Failed to read allowance accounting for automatic payments: \(error)", context: "PaykitAllowance")
            return nil
        }
        guard let state else { return [] }
        return state.history.occurrences.filter {
            PubkyPublicKeyFormat.matches($0.key.request.localPublicKey, identity)
        }.flatMap { occurrence in
            occurrence.attempts.compactMap { attempt in
                guard attempt.mode == .automatic, attempt.status == .succeeded, let allowanceId = attempt.allowanceId,
                      let amountSats = PaykitAllowance.sats(fromBitcoinAmount: attempt.amount.value())
                else { return nil }
                let requestId = PaykitPaymentRequest.ID(
                    paymentRequestId: occurrence.key.request.paymentRequestId,
                    counterparty: occurrence.key.request.counterparty
                )
                return AutomaticPayment(requestId: requestId, allowanceId: allowanceId, amountSats: amountSats)
            }
        }
    }

    // MARK: Automatic payment

    func autoPay(
        _ request: PaykitPaymentRequest,
        allowances: [PaykitAllowance],
        identity: String
    ) async -> PaykitAllowanceAutoPayResult {
        guard request.direction == .incoming,
              request.billingPeriod == nil,
              request.isAllowancePayable,
              request.lifecycleState == .proposed,
              !inFlightRequestIds.contains(request.id),
              allowances.contains(where: {
                  $0.isAllower && $0.lifecycleState == .accepted &&
                      PubkyPublicKeyFormat.matches($0.counterparty, request.counterparty)
              })
        else { return .notCovered }
        guard !isPausedAfterRestore() else {
            Logger.info("Kept an incoming request manual: automatic payments are paused since the wallet was restored", context: "PaykitAllowance")
            return .manual
        }

        inFlightRequestIds.insert(request.id)
        defer { inFlightRequestIds.remove(request.id) }

        let activation = activeIdentity
        let ledger: Paykit.AllowanceAccountingState
        do {
            ledger = try await ensureReconciled(identity: identity)
        } catch PaykitAllowanceError.ledgerBehind {
            Logger.info("Kept an incoming request manual: the ledger is behind this wallet", context: "PaykitAllowance")
            return .manual
        } catch {
            // What cannot be read now is asked again in a later pass
            Logger.warn(
                "Deferred an incoming request: the ledger is not usable now: \(OnchainWalletService.redacted(error))",
                context: "PaykitAllowance"
            )
            return .deferred
        }
        do {
            // An unstructured task survives a cancelled caller: stopping after the acceptance would leave the request unpaid.
            let payment = Task {
                try await admitAndPay(request, allowances: allowances, identity: identity, activation: activation, ledger: ledger)
            }
            return try await payment.value
        } catch {
            Logger.warn("Automatic allowance payment stayed manual: \(OnchainWalletService.redacted(error))", context: "PaykitAllowance")
            Logger.debug("Automatic allowance payment stayed manual: \(error)", context: "PaykitAllowance")
            return .manual
        }
    }

    private func admitAndPay(
        _ request: PaykitPaymentRequest,
        allowances: [PaykitAllowance],
        identity: String,
        activation: String?,
        ledger reconciled: Paykit.AllowanceAccountingState
    ) async throws -> PaykitAllowanceAutoPayResult {
        if let held = await holdForOpenPayment(request, ledger: reconciled) {
            return held
        }
        if localState(identity: identity).journal.contains(where: {
            $0.stage != .failed && $0.requestId.paymentRequestId == request.paymentRequestId &&
                PubkyPublicKeyFormat.matches($0.requestId.counterparty, request.counterparty)
        }) {
            Logger.info("Kept an incoming request manual: this wallet already paid it", context: "PaykitAllowance")
            return .manual
        }
        let scope = Paykit.PaymentRequestScope(
            counterparty: request.counterparty,
            paymentRequestId: request.paymentRequestId
        )
        let selectionTime = trustedTime(identity: identity)
        let candidates = try await sdk.evaluateAllowanceCandidates(scope: scope, trustedTime: selectionTime)
        let local = localState(identity: identity)
        let covering = coveringAllowances(for: request, allowances: allowances)
        let matching = unendedAllowances(covering, identity: identity)
        guard !matching.isEmpty else {
            Logger.info(
                covering.isEmpty
                    ? "Kept an incoming request manual: no active allowance covers it"
                    : "Kept an incoming request manual: its allowance has ended",
                context: "PaykitAllowance"
            )
            return .manual
        }

        let ledger: Paykit.AllowanceAccountingState?
        do {
            ledger = try await sdk.allowanceAccountingState()
        } catch {
            Logger.warn(
                "Deferred an incoming request: the ledger cannot be read: \(OnchainWalletService.redacted(error))", context: "PaykitAllowance"
            )
            return .deferred
        }
        guard try acceptsLedger(ledger, identity: identity) else {
            Logger.info("Kept an incoming request manual: the ledger is behind this wallet", context: "PaykitAllowance")
            return .manual
        }
        // Bitkit checks the per-payment cap and one monthly amount itself, so only an allowance without other limits pays,
        // through the first candidate the SDK leaves unblocked.
        let fit = PaykitAllowanceCapacity.fit(
            amountSats: request.allowanceAmountSats,
            allowances: matching,
            attempts: ledger.map { PaykitAllowanceCapacity.attempts(from: $0.history) } ?? [],
            now: now(),
            localAttempts: PaykitAllowanceCapacity.attempts(from: local.automaticSpends)
        )
        let payable = if case let .automatic(allowances) = fit {
            allowances
        } else {
            [PaykitAllowance]()
        }
        guard let candidate = candidates.first(where: { candidate in
            candidate.blocked == nil && payable.contains { $0.allowanceId == candidate.allowanceId }
        }) else {
            let reasons = candidates.compactMap { $0.blocked.map { String(describing: $0) } }
            if fit == .none {
                Logger.info("No allowance fits an incoming request; it stays on the manual flow: \(reasons)", context: "PaykitAllowance")
                notifyLimitReached(request, identity: identity)
            } else {
                Logger.info(
                    "No allowance can pay an incoming request automatically; it stays on the manual flow: \(reasons)",
                    context: "PaykitAllowance"
                )
            }
            return .manual
        }

        let resolvedPayment: PrivatePaykitAllowancePayment?
        do {
            resolvedPayment = try await payer.resolve(request, eligibleIdentifiers: candidate.eligiblePaymentEndpointIdentifiers)
        } catch PaykitAllowanceError.paymentListPending {
            Logger.info("Deferred an incoming request until the payee publishes a new payment list", context: "PaykitAllowance")
            return .deferred
        }
        guard let payment = resolvedPayment else {
            Logger.info("No payable private endpoint for an allowance payment; leaving it manual", context: "PaykitAllowance")
            return .manual
        }
        // An on-chain miner fee falls outside the allowance's limits, so only Lightning pays automatically.
        guard let paymentHash = payment.lightningPaymentHash else {
            Logger.info("An on-chain allowance payment stays manual", context: "PaykitAllowance")
            return .manual
        }

        guard admits(activation) else {
            Logger.info("Allowances turned off before acceptance; the request stays on the manual flow", context: "PaykitAllowance")
            return .deferred
        }

        let endpointIdentifier = payment.endpoint.methodId.rawValue
        let paymentAppId = try payment.context.paymentAppId(for: endpointIdentifier)
        do {
            try PaykitPaymentProofSize.validate(
                paymentReference: request.paymentReference,
                paymentAppId: paymentAppId,
                paymentEndpointIdentifier: endpointIdentifier,
                billingPeriod: request.billingPeriod?.sdkValue,
                allowanceId: candidate.allowanceId,
                conversionQuoteId: try? request.payment(using: payment.endpoint.methodId, at: now()).quoteId,
                kind: .lightning
            )
        } catch {
            Logger.info("An incoming request's payment proof cannot be sent in one message; it stays on the manual flow", context: "PaykitAllowance")
            return .manual
        }
        // The SDK requires this app to hold the shared execution claim before it queues an automatic Acceptance.
        try await payer.claimForExecution(request)
        let recordedAcceptanceIntent = try await payer.recordAcceptanceIntent(request, identity: identity)
        let association: Paykit.AllowanceAssociationRecord
        do {
            association = try await sdk.acceptPaymentRequestAutomatically(
                scope: scope,
                selection: Paykit.AllowanceSelectionInput(allowanceId: candidate.allowanceId, expectedRevision: nil, trustedTime: selectionTime),
                checks: checks(request, endpointIdentifier: endpointIdentifier, trustedTime: selectionTime),
                // The claim, the intent and the acceptance can wait, so check again under the SDK lock.
                admit: { [self] in
                    guard await admits(activation) else { throw PaykitAllowanceError.unavailable }
                }
            )
        } catch {
            // An interrupted response may follow a committed acceptance, so only a definite refusal drops the intent.
            switch error {
            case is CancellationError, PaykitError.Transport, PaykitError.Storage, PaykitError.Identity:
                break
            default:
                if recordedAcceptanceIntent {
                    await payer.discardAcceptanceIntent(request, identity: identity)
                }
            }
            throw error
        }
        // A paid request's proof delivery sends the queued acceptance with it, so only a request left unpaid sends now.
        let result: PaykitAllowanceAutoPayResult
        do {
            result = try await reserveAndPay(
                request,
                scope: scope,
                candidate: candidate,
                association: association,
                payment: payment,
                paymentHash: paymentHash,
                paymentAppId: paymentAppId,
                identity: identity
            )
        } catch {
            if acceptanceSentRequestIds.remove(request.id) == nil {
                _ = try? await sdk.processOutboundPrivateMessages(counterparty: request.counterparty)
            }
            throw error
        }
        if acceptanceSentRequestIds.remove(request.id) == nil, result != .started {
            _ = try? await sdk.processOutboundPrivateMessages(counterparty: request.counterparty)
        }
        return result
    }

    /// Leaves the request to the user for good while a payment from Savings that may be for the same thing is open: nobody
    /// sees an automatic payment. Nil when nothing speaks against paying it. What cannot be read or marked now defers it,
    /// because a request that is only kept manual in memory would be paid after a restart.
    private func holdForOpenPayment(
        _ request: PaykitPaymentRequest, ledger: Paykit.AllowanceAccountingState
    ) async -> PaykitAllowanceAutoPayResult? {
        if Self.isLeftToUser(request, in: ledger) {
            Logger.info("Kept an incoming request manual: it is left to the user", context: "PaykitAllowance")
            return .manual
        }
        do {
            if try openPayments.isPaidByHand(request.id) {
                return await holdMarked(request, ledger: ledger)
            }
        } catch {
            Logger.warn(
                "Deferred an incoming request: the notes of requests paid by hand cannot be read: \(OnchainWalletService.redacted(error))",
                context: "PaykitAllowance"
            )
            return .deferred
        }
        let earlier: OnchainOpenPayment
        do {
            let payment = OnchainNewPayment(contact: request.counterparty, requestId: request.id)
            switch try await openPayments.unattendedConflict(with: payment) {
            case .none, .other: return nil
            case let .same(payment), let .unknown(payment): earlier = payment
            }
        } catch {
            Logger.warn(
                "Deferred an incoming request: the open payments cannot be read: \(OnchainWalletService.redacted(error))", context: "PaykitAllowance"
            )
            return .deferred
        }
        return await holdMarked(request, ledger: ledger, for: earlier)
    }

    /// Marks the request at Paykit instead of paying it, because `earlier` is open or the user took it over.
    private func holdMarked(
        _ request: PaykitPaymentRequest, ledger: Paykit.AllowanceAccountingState, for earlier: OnchainOpenPayment? = nil
    ) async -> PaykitAllowanceAutoPayResult {
        do {
            try await markManualOnly(request, ledger: ledger)
        } catch PaykitAllowanceError.paymentAlreadyRecorded {
            // A payment of it that runs or is done stops an automatic one too
            return .manual
        } catch {
            Logger.warn(
                "Deferred an incoming request: it could not be left to the user: \(OnchainWalletService.redacted(error))", context: "PaykitAllowance"
            )
            return .deferred
        }
        if let earlier {
            openPayments.noteHeldRequest(request.id, for: earlier)
            Logger.info("Kept an incoming request manual: an earlier payment may be for the same", context: "PaykitAllowance")
        } else {
            Logger.info("Kept an incoming request manual: the user took it over while it could not be marked", context: "PaykitAllowance")
        }
        return .manual
    }

    /// Leaves the request to the user for good, on every device: no allowance pays it afterwards. Paykit has no ledger to
    /// mark it in before the first use of allowances; the request is then noted on this phone, and `autoPay` marks it.
    /// Throws `paymentAlreadyRecorded` when a payment of it runs or is done.
    func markManualOnly(_ request: PaykitPaymentRequest) async throws {
        if let activeIdentity, localState(identity: activeIdentity).hasSentPayment(request.id) {
            throw PaykitAllowanceError.paymentAlreadyRecorded
        }
        do {
            guard let ledger = try await sdk.allowanceAccountingState() else {
                Logger.info("Noted a request as paid by hand: there is no ledger to mark it in", context: "PaykitAllowance")
                openPayments.notePaidByHand(request.id)
                return
            }
            try await markManualOnly(request, ledger: ledger)
        } catch PaykitAllowanceError.paymentAlreadyRecorded {
            throw PaykitAllowanceError.paymentAlreadyRecorded
        } catch {
            // The user took it over all the same
            openPayments.notePaidByHand(request.id)
            throw error
        }
    }

    private func markManualOnly(_ request: PaykitPaymentRequest, ledger: Paykit.AllowanceAccountingState) async throws {
        let known = Self.occurrence(of: request, in: ledger)
        guard known?.attempts.contains(where: { $0.status != .failed }) != true else { throw PaykitAllowanceError.paymentAlreadyRecorded }
        guard !Self.isLeftToUser(request, in: ledger) else { return }
        let scope = Paykit.PaymentRequestScope(counterparty: request.counterparty, paymentRequestId: request.paymentRequestId)
        _ = try await sdk.markPaymentManualOnly(
            occurrence: Paykit.PaymentOccurrence(request: scope, billingPeriod: request.billingPeriod?.sdkValue)
        )
    }

    /// A mark without a billing period is one for every period.
    private static func isLeftToUser(_ request: PaykitPaymentRequest, in ledger: Paykit.AllowanceAccountingState) -> Bool {
        let startsAt = request.billingPeriod?.sdkValue.startsAt
        return occurrences(of: request, in: ledger).contains {
            $0.disposition == .manualOnly && ($0.key.billingPeriod == nil || isSamePeriod($0.key.billingPeriod?.startsAt, startsAt))
        }
    }

    private static func occurrence(
        of request: PaykitPaymentRequest, in ledger: Paykit.AllowanceAccountingState
    ) -> Paykit.PaymentOccurrenceRecord? {
        occurrences(of: request, in: ledger).first { isSamePeriod($0.key.billingPeriod?.startsAt, request.billingPeriod?.sdkValue.startsAt) }
    }

    private static func occurrences(
        of request: PaykitPaymentRequest, in ledger: Paykit.AllowanceAccountingState
    ) -> [Paykit.PaymentOccurrenceRecord] {
        ledger.history.occurrences.filter {
            $0.key.request.paymentRequestId == request.paymentRequestId &&
                PubkyPublicKeyFormat.matches($0.key.request.counterparty, request.counterparty)
        }
    }

    /// Whether two periods start at the same time, because Paykit writes a timestamp in its own way.
    private static func isSamePeriod(_ startsAt: String?, _ otherStartsAt: String?) -> Bool {
        guard let startsAt, let otherStartsAt else { return startsAt == nil && otherStartsAt == nil }
        guard let start = PaykitPreciseInstant(timestamp: startsAt), let otherStart = PaykitPreciseInstant(timestamp: otherStartsAt)
        else { return startsAt == otherStartsAt }
        return start.seconds == otherStart.seconds && start.nanoseconds == otherStart.nanoseconds
    }

    private func reserveAndPay(
        _ request: PaykitPaymentRequest,
        scope: Paykit.PaymentRequestScope,
        candidate: Paykit.AllowanceCandidate,
        association: Paykit.AllowanceAssociationRecord,
        payment: PrivatePaykitAllowancePayment,
        paymentHash: String,
        paymentAppId: String,
        identity: String
    ) async throws -> PaykitAllowanceAutoPayResult {
        let endpointIdentifier = payment.endpoint.methodId.rawValue
        let occurrence = Paykit.PaymentOccurrence(request: scope, billingPeriod: nil)
        let reservation = try await sdk.reserveAutomaticPayment(
            occurrence: occurrence,
            expectedAssociationRevision: association.revisions.last?.revision ?? 1,
            checks: checks(request, endpointIdentifier: endpointIdentifier, trustedTime: trustedTime(identity: identity))
        )
        guard case let .ready(prepared) = reservation else {
            var isCapacityBlock = false
            if case let .blocked(reason) = reservation {
                Logger.info("Allowance reservation blocked: \(reason)", context: "PaykitAllowance")
                isCapacityBlock = Self.isCapacityBlock(reason)
            }
            _ = try? await sdk.markPaymentManualOnly(occurrence: occurrence)
            // Only a limit says Limit Reached; an ended allowance or a manual-only decision just asks.
            if isCapacityBlock {
                notifyLimitReached(request, identity: identity)
            }
            return .manual
        }

        do {
            try rememberSpend(
                PaykitAllowanceLocalState.AutomaticSpend(
                    attemptId: prepared.attemptId,
                    counterparty: request.counterparty,
                    allowanceId: prepared.allowanceId ?? candidate.allowanceId,
                    amountSats: request.allowanceAmountSats,
                    admittedAt: PaykitAllowanceTime.parse(prepared.admittedAt) ?? now()
                ),
                identity: identity
            )
        } catch {
            try? await record(attemptId: prepared.attemptId, outcome: .failed, identity: identity)
            throw error
        }

        journal(
            PaykitAllowanceLocalState.JournalEntry(
                attemptId: prepared.attemptId,
                isAutomatic: true,
                requestId: request.id,
                allowanceId: prepared.allowanceId,
                amountSats: request.allowanceAmountSats,
                paymentEndpointIdentifier: endpointIdentifier,
                paymentHash: payment.lightningPaymentHash,
                onchainAddress: nil,
                transactionId: nil,
                stage: .prepared,
                createdAt: now()
            ),
            identity: identity
        )

        // Begin fetches nothing, so pull the link first: an End or a cancellation must be seen before the handoff.
        _ = try? await sdk.receivePrivateMessages(counterparty: request.counterparty)
        // An End saved while this attempt was admitted stops it; one saved later reaches the SDK after this handoff.
        let scopedId = PaykitAllowance.scopedId(counterparty: request.counterparty, allowanceId: prepared.allowanceId ?? candidate.allowanceId)
        let decision: Paykit.PaymentAttemptDecision? = try await handoffLock.withLock {
            if localState(identity: identity).endedAllowanceIds.contains(scopedId) {
                return nil
            }
            do {
                return try await sdk.beginPaymentExecution(
                    attemptId: prepared.attemptId,
                    checks: checks(request, endpointIdentifier: endpointIdentifier, trustedTime: trustedTime(identity: identity))
                )
            } catch {
                // Nothing left the wallet, so release the reservation before the request goes back to manual payment.
                try? await record(attemptId: prepared.attemptId, outcome: .failed, identity: identity)
                throw error
            }
        }
        guard let handoff = decision else {
            Logger.info("Kept an incoming request manual: its allowance has ended", context: "PaykitAllowance")
            try await record(attemptId: prepared.attemptId, outcome: .failed, identity: identity)
            return .manual
        }
        guard case let .ready(submitted) = handoff else {
            try await record(attemptId: prepared.attemptId, outcome: .failed, identity: identity)
            return .manual
        }
        setStage(.submitted, attemptId: submitted.attemptId, identity: identity)

        let listAttemptId = UUID()
        do {
            let previousVersion = await payer.consumedPaymentListVersion(publicKey: request.counterparty)
            if let listVersion = payment.context.paymentListVersion {
                // Journaled before the list is consumed, so recovery gives it back after a restart at any point; the list
                // records this attempt as its owner, so recovery never gives back one this attempt did not consume.
                try checkedUpdateLocalState(identity: identity) { state in
                    // An attempt whose journal entry was never saved could not be recovered, so its list is not consumed.
                    guard let index = state.journal.firstIndex(where: { $0.attemptId == submitted.attemptId }) else {
                        throw JournalEntryMissing()
                    }
                    state.journal[index].paymentListVersion = listVersion
                    state.journal[index].previousPaymentListVersion = previousVersion
                }
            }
            try await payer.consumePaymentList(
                publicKey: request.counterparty,
                context: payment.context,
                attemptId: listAttemptId,
                owner: submitted.attemptId,
                expectedPreviousVersion: previousVersion
            )
            try await payer.ensurePaymentAllowed(request)
            try await payer.prepareProof(
                request,
                paymentAppId: paymentAppId,
                paymentEndpointIdentifier: endpointIdentifier,
                allowanceId: submitted.allowanceId
            )
        } catch {
            await payer.cancelProofPreparation(request)
            await releasePaymentList(request, payment: payment, attemptId: listAttemptId, outcome: .definitePreBroadcastFailure)
            try await record(attemptId: submitted.attemptId, outcome: .failed, identity: identity)
            throw error
        }

        return try await payLightning(
            request,
            payment: payment,
            paymentHash: paymentHash,
            attemptId: submitted.attemptId,
            listAttemptId: listAttemptId,
            identity: identity
        )
    }

    private func releasePaymentList(
        _ request: PaykitPaymentRequest,
        payment: PrivatePaykitAllowancePayment,
        attemptId: UUID,
        outcome: PrivatePaymentListSendOutcome
    ) async {
        await payer.resolvePaymentList(publicKey: request.counterparty, context: payment.context, attemptId: attemptId, outcome: outcome)
    }

    private func payLightning(
        _ request: PaykitPaymentRequest,
        payment: PrivatePaykitAllowancePayment,
        paymentHash: String,
        attemptId: String,
        listAttemptId: UUID,
        identity: String
    ) async throws -> PaykitAllowanceAutoPayResult {
        do {
            try setStageDurably(.sending, attemptId: attemptId, identity: identity)
            try await payer.associateLightningPayment(request, paymentHash: paymentHash)
            // Back up the spend now, with its proof already holding the hash, so a wallet restored later still counts the
            // spend and delivers the proof.
            Self.eventSubject.send(.paymentLeaving)
        } catch {
            await payer.cancelProofPreparation(request)
            await releasePaymentList(request, payment: payment, attemptId: listAttemptId, outcome: .definitePreBroadcastFailure)
            try await record(attemptId: attemptId, outcome: .failed, identity: identity)
            throw error
        }

        do {
            try await payer.payLightning(
                request,
                bolt11: payment.endpoint.value,
                sats: payment.lightningInvoiceHasAmount ? nil : request.allowanceAmountSats
            )
        } catch {
            if await payer.submissionSentNothing(error) {
                // Saved before the cleanup, so recovery after a kill in between ends the attempt as unsent.
                setStage(.submitted, attemptId: attemptId, identity: identity)
            }
            guard await payer.failLightningPayment(paymentHash: paymentHash, submissionError: error) else {
                // The node may have started the payment; its settlement event records the outcome.
                Logger.warn("Automatic Lightning allowance payment outcome is uncertain: \(error)", context: "PaykitAllowance")
                await releasePaymentList(request, payment: payment, attemptId: listAttemptId, outcome: .uncertain)
                if !hasTerminalStage(attemptId: attemptId, identity: identity) {
                    try await record(attemptId: attemptId, outcome: .unknown, identity: identity)
                }
                return .started
            }
            await releasePaymentList(request, payment: payment, attemptId: listAttemptId, outcome: .definitePreBroadcastFailure)
            try await record(attemptId: attemptId, outcome: .failed, identity: identity)
            throw error
        }
        await releasePaymentList(request, payment: payment, attemptId: listAttemptId, outcome: .uncertain)
        setStage(.sent, attemptId: attemptId, identity: identity)
        Logger.info("Handed an allowance payment to the node", context: "PaykitAllowance")
        return .started
    }

    /// Called from the node's payment events for every outbound Lightning payment; only journaled ones are Allowance work.
    func lightningPaymentSettled(paymentHash: String, succeeded: Bool) async {
        guard let identity = activeIdentity else { return }
        let entries = localState(identity: identity).journal.filter {
            $0.paymentHash?.caseInsensitiveCompare(paymentHash) == .orderedSame &&
                [.sending, .sent, .unknown, .submitted].contains($0.stage)
        }
        for entry in entries {
            do {
                // A failure sends the queued acceptance from `record`.
                try await record(attemptId: entry.attemptId, outcome: succeeded ? .succeeded : .failed, identity: identity)
            } catch {
                Logger.warn("Failed to record an allowance payment outcome: \(error)", context: "PaykitAllowance")
            }
        }
    }

    // MARK: Manual payments

    /// Reports a user-approved payment of an incoming request to the shared ledger before it leaves the wallet.
    /// Throws `alreadyRecorded` when another live attempt exists for the request, or this wallet's records show it already
    /// paid the request, so the same request is never paid twice.
    /// A Lightning payment passes its `paymentHash`, so a backup taken before the send still lets the node settle it.
    func beginManualPayment(
        _ request: PaykitPaymentRequest,
        paymentEndpointIdentifier: String,
        paymentHash: String? = nil
    ) async throws -> String? {
        // The ledger counts bitcoin only, so a payment made over another rail stays out of it.
        guard let identity = activeIdentity, request.billingPeriod == nil, request.direction == .incoming,
              request.isAllowancePayable, PublicPaykitService.MethodId(rawValue: paymentEndpointIdentifier).map({ $0 != .usdtArbitrum }) == true
        else { return nil }
        let run = UUID()
        manualRuns[run] = ManualRun(requestId: request.id)
        defer {
            if manualRuns[run]?.attemptId == nil {
                manualRuns[run] = nil
            }
        }
        // A ledger read back older than this wallet's records may offer the request again; it is never paid twice.
        if localState(identity: identity).hasSentPayment(request.id) {
            Logger.info("Stopped a manual payment: this wallet already paid the request", context: "PaykitAllowance")
            throw PaykitAllowanceManualPaymentError.alreadyRecorded
        }
        do {
            try await ensureReconciled(identity: identity)
            let scope = Paykit.PaymentRequestScope(
                counterparty: request.counterparty,
                paymentRequestId: request.paymentRequestId
            )
            let occurrence = Paykit.PaymentOccurrence(request: scope, billingPeriod: nil)
            let decision = try await sdk.reserveManualPayment(
                occurrence: occurrence,
                checks: checks(request, endpointIdentifier: paymentEndpointIdentifier, trustedTime: trustedTime(identity: identity))
            )
            guard case let .ready(prepared) = decision else {
                if case .blocked(.paymentAlreadyRecorded) = decision {
                    throw PaykitAllowanceManualPaymentError.alreadyRecorded
                }
                Logger.info("Manual payment not reported to the allowance ledger: \(decision)", context: "PaykitAllowance")
                return nil
            }
            journal(
                PaykitAllowanceLocalState.JournalEntry(
                    attemptId: prepared.attemptId,
                    isAutomatic: false,
                    requestId: request.id,
                    allowanceId: nil,
                    amountSats: request.allowanceAmountSats,
                    paymentEndpointIdentifier: paymentEndpointIdentifier,
                    paymentHash: paymentHash?.lowercased(),
                    onchainAddress: nil,
                    transactionId: nil,
                    stage: .prepared,
                    createdAt: now()
                ),
                identity: identity
            )
            let handoff = try await sdk.beginPaymentExecution(
                attemptId: prepared.attemptId,
                checks: checks(request, endpointIdentifier: paymentEndpointIdentifier, trustedTime: trustedTime(identity: identity))
            )
            guard case .ready = handoff else {
                try await record(attemptId: prepared.attemptId, outcome: .failed, identity: identity)
                return nil
            }
            setStage(.submitted, attemptId: prepared.attemptId, identity: identity)
            manualRuns[run]?.attemptId = prepared.attemptId
            Logger.info("Reported a manual payment to the allowance ledger", context: "PaykitAllowance")
            return prepared.attemptId
        } catch let error as PaykitAllowanceManualPaymentError {
            throw error
        } catch {
            Logger.warn("Manual payment not reported to the allowance ledger: \(error)", context: "PaykitAllowance")
            return nil
        }
    }

    /// Called right before a manual Lightning payment is sent. Nothing may be sent when this throws, as for an on-chain one.
    func manualLightningPaymentSent(attemptId: String, paymentHash: String) throws {
        guard let identity = activeIdentity, !hasTerminalStage(attemptId: attemptId, identity: identity) else {
            throw PaykitAllowanceError.unavailable
        }
        defer { endManualRun(attemptId: attemptId) }
        updateLocalState(identity: identity) { state in
            guard let index = state.journal.firstIndex(where: { $0.attemptId == attemptId }) else { return }
            state.journal[index].paymentHash = paymentHash.lowercased()
            state.journal[index].stage = .sent
        }
    }

    /// Called when the recheck before submission refuses a manual Lightning payment, before its proof is cleared, so
    /// recovery after a kill reads the attempt as unsent once the node has no payment for it.
    func manualLightningPaymentRefused(attemptId: String) {
        guard let identity = activeIdentity else { return }
        setStage(.submitted, attemptId: attemptId, identity: identity)
    }

    /// Called right before a manual on-chain broadcast, so recovery after a kill reads the attempt as unknown, not failed.
    /// Nothing may be broadcast when this throws: recovery would release the request for a second payment, or did so already,
    /// when it ran since the payment began and took it for one that was never sent.
    func manualOnchainPaymentSending(attemptId: String) throws {
        guard let identity = activeIdentity, !hasTerminalStage(attemptId: attemptId, identity: identity) else {
            throw PaykitAllowanceError.unavailable
        }
        try setStageDurably(.sending, attemptId: attemptId, identity: identity)
        endManualRun(attemptId: attemptId)
    }

    /// From here on recovery tells by the stage or by the outcome what became of the payment.
    private func endManualRun(attemptId: String) {
        manualRuns = manualRuns.filter { $0.value.attemptId != attemptId }
    }

    /// Whether a payment of the request runs here, so its attempts are not recovery's to settle.
    private func isBeingPaid(_ requestId: PaykitPaymentRequest.ID) -> Bool {
        inFlightRequestIds.contains(requestId) || manualRuns.values.contains { $0.requestId == requestId }
    }

    /// Returns whether the outcome was recorded.
    @discardableResult
    func finishManualPayment(attemptId: String, outcome: Paykit.PaymentOutcome, transactionId: String? = nil) async -> Bool {
        defer { endManualRun(attemptId: attemptId) }
        guard let identity = activeIdentity else { return false }
        if let transactionId {
            updateLocalState(identity: identity) { state in
                guard let index = state.journal.firstIndex(where: { $0.attemptId == attemptId }) else { return }
                state.journal[index].transactionId = transactionId
            }
        }
        do {
            try await record(attemptId: attemptId, outcome: outcome, identity: identity)
            return true
        } catch {
            Logger.warn("Failed to record a manual payment outcome: \(error)", context: "PaykitAllowance")
            return false
        }
    }

    /// Settles the manual attempt still open for a request once its outcome is learned later, as a Spark withdrawal's
    /// journal learns it, so an unsent send no longer blocks the request on the ledger.
    /// Returns whether no attempt is left open for the request.
    @discardableResult
    func settleManualPayment(requestId: PaykitPaymentRequest.ID, outcome: Paykit.PaymentOutcome, transactionId: String? = nil) async -> Bool {
        guard let identity = activeIdentity else { return false }
        guard let entry = localState(identity: identity).journal.last(where: {
            !$0.isAutomatic && $0.requestId == requestId && !$0.stage.isTerminal
        })
        else { return true }
        return await finishManualPayment(attemptId: entry.attemptId, outcome: outcome, transactionId: transactionId)
    }

    // MARK: Helpers

    private func checks(_ request: PaykitPaymentRequest, endpointIdentifier: String, trustedTime: String) throws -> Paykit.PaymentExecutionChecks {
        // The ledger counts bitcoin only; a USD or USDT amount must never reach it as sats.
        guard request.isAllowancePayable else { throw PaykitAllowanceError.unavailable }
        return try Paykit.PaymentExecutionChecks(
            trustedTime: trustedTime,
            paymentEndpointIdentifier: endpointIdentifier,
            actualAmount: Paykit.AccountingAmount(value: request.amountValue, asset: PaykitIssuerInterop.bitcoinAsset),
            endpointCurrent: true,
            localEnabled: true,
            recurrenceEligible: true
        )
    }

    private struct JournalEntryMissing: Error {}

    private struct ManualRun {
        let requestId: PaykitPaymentRequest.ID
        /// Nil until the ledger has admitted the attempt.
        var attemptId: String?
    }

    /// Saved before the handoff: a failed save throws, so no automatic payment leaves uncounted.
    private func rememberSpend(_ spend: PaykitAllowanceLocalState.AutomaticSpend, identity: String) throws {
        let retainedSince = now().addingTimeInterval(-Self.spendRetention)
        try checkedUpdateLocalState(identity: identity) { state in
            state.automaticSpends.removeAll { $0.admittedAt < retainedSince || $0.attemptId == spend.attemptId }
            state.automaticSpends.append(spend)
        }
    }

    private func journal(_ entry: PaykitAllowanceLocalState.JournalEntry, identity: String) {
        updateLocalState(identity: identity) { state in
            state.journal.removeAll { $0.attemptId == entry.attemptId }
            state.journal.append(entry)
            if state.journal.count > 200 {
                state.journal.removeFirst(state.journal.count - 200)
            }
        }
    }

    /// Recovery reads an entry still at `.submitted` as never sent, so the send must not start before `.sending` is saved.
    private func setStageDurably(_ stage: PaykitAllowanceLocalState.Stage, attemptId: String, identity: String) throws {
        var state = try store.load(identity: identity)
        guard let index = state.journal.firstIndex(where: { $0.attemptId == attemptId }) else {
            throw PaykitAllowanceError.unavailable
        }
        state.journal[index].stage = stage
        try store.save(state, identity: identity)
    }

    /// Settlement can record an outcome while a send is still cleaning up, so a later stage never replaces it.
    private func setStage(_ stage: PaykitAllowanceLocalState.Stage, attemptId: String, identity: String) {
        updateLocalState(identity: identity) { state in
            guard let index = state.journal.firstIndex(where: { $0.attemptId == attemptId }),
                  !state.journal[index].stage.isTerminal
            else { return }
            state.journal[index].stage = stage
        }
    }

    private func hasTerminalStage(attemptId: String, identity: String) -> Bool {
        localState(identity: identity).journal.first { $0.attemptId == attemptId }?.stage.isTerminal == true
    }

    private func notifyLimitReached(_ request: PaykitPaymentRequest, identity: String) {
        var isNew = false
        updateLocalState(identity: identity) { state in
            isNew = state.notifiedRequestIds.insert(request.paymentRequestId).inserted
        }
        if isNew {
            Self.eventSubject.send(.limitReached(counterparty: request.counterparty, amountSats: request.allowanceAmountSats))
        }
    }
}

/// A first-come lock an actor can hold across suspensions, which actor isolation alone does not give.
private actor PaykitAllowanceHandoffLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ operation: () async throws -> T) async rethrows -> T {
        if isLocked {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            isLocked = true
        }
        defer {
            if waiters.isEmpty {
                isLocked = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        return try await operation()
    }
}
