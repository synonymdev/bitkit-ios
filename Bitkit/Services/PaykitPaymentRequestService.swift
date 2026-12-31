import Combine
import Foundation
import ImageIO
import Paykit
import UIKit

struct PaykitPaymentRequest: Identifiable, Hashable {
    enum ParseFailure: String, Error, Equatable {
        case missingLocalRole = "missing_local_role"
        case outgoingRequest = "outgoing_request"
        case unsupportedLocalRole = "unsupported_local_role"
        case nonActionableState = "non_actionable_state"
        case missingTerms = "missing_terms"
        case recurringRequest = "recurring_request"
        case unsupportedAsset = "unsupported_asset"
        case unsupportedPricing = "unsupported_pricing"
        case unsupportedPaymentDeadline = "unsupported_payment_deadline"
        case invalidPaymentDeadline = "invalid_payment_deadline"
        case invalidAmount = "invalid_amount"
        case amountOutOfRange = "amount_out_of_range"
        case noSupportedEndpoint = "no_supported_endpoint"
        case invalidExpiration = "invalid_expiration"
        case expired

        var shouldLogIncomingRejection: Bool {
            self != .outgoingRequest && self != .nonActionableState
        }
    }

    enum Direction: Hashable {
        case incoming
        case outgoing
    }

    enum DeliveryStatus: Hashable {
        case queued
        case sent
    }

    struct ID: Codable, Hashable {
        let paymentRequestId: String
        let counterparty: String
        let billingPeriodStartsAt: Date?

        init(
            paymentRequestId: String,
            counterparty: String,
            billingPeriodStartsAt: Date? = nil
        ) {
            self.paymentRequestId = paymentRequestId
            self.counterparty = counterparty
            self.billingPeriodStartsAt = billingPeriodStartsAt
        }
    }

    let paymentRequestId: String
    let counterparty: String
    let proposalStreamItemId: UInt64?
    let amount: PaykitAmount
    let paymentReference: String
    let pricing: PaykitRequestPricing
    var amountValue: String {
        amount.value
    }

    let note: String?
    let createdAt: Date?
    let expiresAt: Date?
    let paymentDeadline: PaykitPreciseInstant?
    let acceptedPaymentEndpointIdentifiers: [String]
    let deliveryStatus: DeliveryStatus?
    let direction: Direction
    let lifecycleState: Paykit.PaymentRequestLifecycleState
    let billingPeriod: PaykitBillingPeriod?
    let paymentProofKind: PaykitPaymentProofKind?
    let paymentProofEventId: String?
    /// An incoming request a Paykit server created for a merchant, such as a Pubky Market order.
    private(set) var isMerchantRequest = false

    var requiresAcceptance: Bool {
        billingPeriod == nil && lifecycleState == .proposed
    }

    var id: ID {
        ID(
            paymentRequestId: paymentRequestId,
            counterparty: counterparty,
            billingPeriodStartsAt: billingPeriod?.startsAt
        )
    }

    init?(record: Paykit.PaymentRequestRecord, now: Date, network: Network = Env.network) {
        guard case let .success(request) = Self.parseIncoming(record: record, now: now, network: network) else { return nil }
        self = request
    }

    init?(historyRecord: Paykit.PaymentRequestRecord, now: Date, network: Network = Env.network) {
        guard let localRole = historyRecord.localRole else { return nil }
        switch localRole {
        case .payer, .payee:
            guard case let .success(request) = Self.parse(
                record: historyRecord,
                expectedRole: localRole,
                now: now,
                network: network,
                requiresActionableRequest: false
            ) else { return nil }
            self = request
        case .unknown:
            return nil
        }
    }

    static func parseIncoming(
        record: Paykit.PaymentRequestRecord,
        now: Date,
        network: Network = Env.network
    ) -> Result<PaykitPaymentRequest, ParseFailure> {
        parse(record: record, expectedRole: .payer, now: now, network: network, requiresActionableRequest: true)
    }

    private static func parse(
        record: Paykit.PaymentRequestRecord,
        expectedRole: Paykit.PaymentRequestLocalRole,
        now: Date,
        network: Network,
        requiresActionableRequest: Bool
    ) -> Result<PaykitPaymentRequest, ParseFailure> {
        guard let localRole = record.localRole else { return .failure(.missingLocalRole) }
        guard localRole == expectedRole else {
            if expectedRole == .payer, localRole == .payee {
                return .failure(.outgoingRequest)
            }
            return .failure(.unsupportedLocalRole)
        }

        let lifecycleState: Paykit.PaymentRequestLifecycleState
        if requiresActionableRequest {
            guard let actionableState = actionableLifecycleState(for: record) else {
                return .failure(.nonActionableState)
            }
            lifecycleState = actionableState
        } else if expectedRole == .payer, let actionableState = actionableLifecycleState(for: record) {
            lifecycleState = actionableState
        } else {
            lifecycleState = record.state
        }

        guard record.state != .activeRecurring else { return .failure(.recurringRequest) }
        guard let terms = record.terms else { return .failure(.missingTerms) }
        guard terms.recurrence == nil else { return .failure(.recurringRequest) }
        let paymentDeadline: PaykitPreciseInstant?
        if let deadline = terms.paymentDeadline {
            guard case .at = deadline else { return .failure(.unsupportedPaymentDeadline) }
            guard let timestamp = try? Paykit.paymentDeadlineAt(deadline: deadline, billingPeriod: nil),
                  let instant = PaykitPreciseInstant(timestamp: timestamp)
            else { return .failure(.invalidPaymentDeadline) }
            if requiresActionableRequest, instant < PaykitPreciseInstant(date: now) {
                return .failure(.expired)
            }
            paymentDeadline = instant
        } else {
            paymentDeadline = nil
        }
        var acceptedPaymentEndpointIdentifiers = PaykitIssuerInterop.supportedEndpointIdentifiers(
            terms.acceptedPaymentEndpointIdentifiers,
            network: network
        )
        let amount: PaykitAmount
        var pricing = PaykitRequestPricing(conversion: terms.conversion, deadline: terms.paymentDeadline, quotes: record.conversionQuotes)
        if let asset = PaykitAsset(rawValue: terms.amount.asset) {
            guard let parsed = try? PaykitAmount(asset: asset, value: terms.amount.value) else { return .failure(.invalidAmount) }
            guard asset != .btc || parsed.atomic <= UInt64.max / 1000 else { return .failure(.amountOutOfRange) }
            amount = parsed
        } else {
            let bitcoinEndpoints = acceptedPaymentEndpointIdentifiers.filter { $0.hasPrefix("btc-") }
            guard let payment = PaykitBitcoinRequestPricing.bitcoinPayment(terms: terms, endpoints: bitcoinEndpoints) else {
                return .failure(.unsupportedAsset)
            }
            amount = PaykitAmount(asset: .btc, atomic: payment.amountSats)
            acceptedPaymentEndpointIdentifiers = payment.endpointIdentifiers
            pricing.conversion = nil
        }
        if requiresActionableRequest, acceptedPaymentEndpointIdentifiers.isEmpty {
            return .failure(.noSupportedEndpoint)
        }

        let expiresAt: Date?
        if let proposalExpiresAt = terms.proposalExpiresAt {
            guard let parsedExpiration = Self.parseDate(proposalExpiresAt) else { return .failure(.invalidExpiration) }
            guard !requiresActionableRequest || lifecycleState != .proposed || parsedExpiration > now else {
                return .failure(.expired)
            }
            expiresAt = parsedExpiration
        } else {
            expiresAt = nil
        }

        var request = PaykitPaymentRequest(
            paymentRequestId: record.paymentRequestId,
            counterparty: record.counterparty,
            proposalStreamItemId: record.proposalStreamItemId,
            amount: amount,
            paymentReference: terms.paymentReference.exportText(),
            pricing: pricing,
            note: Self.note(from: terms.metadata),
            createdAt: record.lastEventAt.flatMap(Self.parseDate),
            expiresAt: expiresAt,
            paymentDeadline: paymentDeadline,
            acceptedPaymentEndpointIdentifiers: acceptedPaymentEndpointIdentifiers,
            deliveryStatus: expectedRole == .payee ? Self.deliveryStatus(from: record.proposalOutboundStatus) : nil,
            direction: expectedRole == .payer ? .incoming : .outgoing,
            lifecycleState: lifecycleState,
            billingPeriod: nil,
            paymentProofKind: record.paymentProofs.last.flatMap {
                PaykitPaymentProofKind(paymentEndpointIdentifier: $0.paymentEndpointIdentifier)
            },
            paymentProofEventId: record.paymentProofs.last?.eventId
        )
        request.isMerchantRequest = expectedRole == .payer && record.proposalAppId == paykitServerAppId
        return .success(request)
    }

    /// The app id a Paykit server stamps on requests it creates for merchants.
    private static let paykitServerAppId = "paykit-server"

    private static func actionableLifecycleState(
        for record: Paykit.PaymentRequestRecord
    ) -> Paykit.PaymentRequestLifecycleState? {
        switch record.state {
        case .proposed, .accepted:
            return record.state
        case .recoveryRequired:
            guard record.paymentProofs.isEmpty,
                  record.rejectedEventId == nil,
                  record.canceledEventId == nil
            else { return nil }
            return record.acceptedEventId == nil ? .proposed : .accepted
        case .proposalExpired, .rejected, .canceled, .proofSubmitted, .activeRecurring, .invalidConflict, .unknown:
            return nil
        }
    }

    init(
        createdRecord: Paykit.PaymentRequestRecord,
        draft: PaykitPaymentRequestDraft,
        target: PaykitPaymentRequestTarget,
        acceptedPaymentEndpointIdentifiers: [String],
        deliveryStatus: DeliveryStatus,
        createdAt fallbackCreatedAt: Date
    ) {
        paymentRequestId = createdRecord.paymentRequestId
        counterparty = target.publicKey
        proposalStreamItemId = createdRecord.proposalStreamItemId
        amount = draft.amount
        paymentReference = createdRecord.terms?.paymentReference.exportText() ?? ""
        pricing = PaykitRequestPricing(conversion: createdRecord.terms?.conversion, deadline: createdRecord.terms?.paymentDeadline)
        let trimmedNote = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        note = trimmedNote.isEmpty ? nil : trimmedNote
        createdAt = createdRecord.lastEventAt.flatMap(Self.parseDate) ?? fallbackCreatedAt
        expiresAt = draft.expiresAt
        paymentDeadline = pricing.precisePaymentDeadline(period: nil)
        self.acceptedPaymentEndpointIdentifiers = acceptedPaymentEndpointIdentifiers
        self.deliveryStatus = deliveryStatus
        direction = .outgoing
        lifecycleState = .proposed
        billingPeriod = nil
        paymentProofKind = nil
        paymentProofEventId = nil
    }

    func updatingLifecycleState(
        _ state: Paykit.PaymentRequestLifecycleState,
        paymentProofKind: PaykitPaymentProofKind? = nil
    ) -> PaykitPaymentRequest {
        var request = PaykitPaymentRequest(
            paymentRequestId: paymentRequestId,
            counterparty: counterparty,
            proposalStreamItemId: proposalStreamItemId,
            amount: amount,
            paymentReference: paymentReference,
            pricing: pricing,
            note: note,
            createdAt: createdAt,
            expiresAt: expiresAt,
            paymentDeadline: paymentDeadline,
            acceptedPaymentEndpointIdentifiers: acceptedPaymentEndpointIdentifiers,
            deliveryStatus: deliveryStatus,
            direction: direction,
            lifecycleState: state,
            billingPeriod: billingPeriod,
            paymentProofKind: paymentProofKind ?? self.paymentProofKind,
            paymentProofEventId: paymentProofEventId
        )
        request.isMerchantRequest = isMerchantRequest
        return request
    }

    init(
        subscription: PaykitSubscription,
        billingPeriod: PaykitBillingPeriod,
        lifecycleState: Paykit.PaymentRequestLifecycleState,
        paymentProofKind: PaykitPaymentProofKind? = nil,
        direction: Direction = .incoming
    ) {
        paymentRequestId = subscription.paymentRequestId
        counterparty = subscription.counterparty
        proposalStreamItemId = subscription.proposalStreamItemId
        amount = subscription.amount
        paymentReference = subscription.paymentReference
        pricing = subscription.pricing
        note = subscription.note
        createdAt = billingPeriod.startsAt
        expiresAt = nil
        paymentDeadline = pricing.precisePaymentDeadline(period: billingPeriod)
        acceptedPaymentEndpointIdentifiers = subscription.acceptedPaymentEndpointIdentifiers
        deliveryStatus = nil
        self.direction = direction
        self.lifecycleState = lifecycleState
        self.billingPeriod = billingPeriod
        self.paymentProofKind = paymentProofKind
        paymentProofEventId = subscription.payments.last { $0.billingPeriod == billingPeriod }?.proofEventId
    }

    private init(
        paymentRequestId: String,
        counterparty: String,
        proposalStreamItemId: UInt64?,
        amount: PaykitAmount,
        paymentReference: String,
        pricing: PaykitRequestPricing,
        note: String?,
        createdAt: Date?,
        expiresAt: Date?,
        paymentDeadline: PaykitPreciseInstant?,
        acceptedPaymentEndpointIdentifiers: [String],
        deliveryStatus: DeliveryStatus?,
        direction: Direction,
        lifecycleState: Paykit.PaymentRequestLifecycleState,
        billingPeriod: PaykitBillingPeriod?,
        paymentProofKind: PaykitPaymentProofKind?,
        paymentProofEventId: String?
    ) {
        self.paymentRequestId = paymentRequestId
        self.counterparty = counterparty
        self.proposalStreamItemId = proposalStreamItemId
        self.amount = amount
        self.paymentReference = paymentReference
        self.pricing = pricing
        self.note = note
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.paymentDeadline = paymentDeadline
        self.acceptedPaymentEndpointIdentifiers = acceptedPaymentEndpointIdentifiers
        self.deliveryStatus = deliveryStatus
        self.direction = direction
        self.lifecycleState = lifecycleState
        self.billingPeriod = billingPeriod
        self.paymentProofKind = paymentProofKind
        self.paymentProofEventId = paymentProofEventId
    }

    func isExpired(at date: Date) -> Bool {
        (lifecycleState == .proposed && (expiresAt.map { $0 <= date } ?? false)) || isPaymentDeadlineExpired(at: date)
    }

    func isPaymentDeadlineExpired(at date: Date) -> Bool {
        paymentDeadline.map { $0 < PaykitPreciseInstant(date: date) } ?? false
    }

    static func checkPaymentDeadline(_ deadline: PaykitPreciseInstant?, at date: Date = Date()) throws {
        if let deadline, deadline < PaykitPreciseInstant(date: date) {
            throw PaykitPaymentRequestError.requestExpired
        }
    }

    func payment(using method: PublicPaykitService.MethodId, at date: Date = Date(), quoteId: String? = nil) throws -> PaykitRequestPricing.Payment {
        try pricing.payment(requested: amount, endpoint: method.rawValue, period: billingPeriod, at: date, quoteId: quoteId)
    }

    func submissionDeadline(quoteId: String?) throws -> PaykitPreciseInstant? {
        guard let quoteId else { return paymentDeadline }
        guard let quote = pricing.quotes.first(where: { $0.eventId == quoteId }),
              let period = PaykitBillingPeriod(sdkPeriod: quote.billingPeriod), period == billingPeriod,
              let quoteExpiry = PaykitPreciseInstant(timestamp: quote.expiresAt)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        return min(paymentDeadline ?? quoteExpiry, quoteExpiry)
    }

    func matchesOnchainPayment(_ proof: PendingPaykitPaymentProof, amountSats: UInt64? = nil) -> Bool {
        guard let method = PublicPaykitService.MethodId(rawValue: proof.paymentEndpointIdentifier),
              let amount = amountSats ?? proof.onchainAmountSats
        else { return false }
        return matchesOnchainPayment(amountSats: amount, method: method, quoteId: proof.conversionQuoteId)
    }

    func matchesOnchainPayment(amountSats: UInt64, method: PublicPaykitService.MethodId, quoteId: String?) -> Bool {
        guard let payment = try? payment(using: method, quoteId: quoteId), payment.amount.asset == .btc, payment.isValid(at: Date())
        else { return false }
        return payment.amount.atomic == amountSats
    }

    func acceptsLightningInvoiceAmount(milliSatoshis: UInt64?, paymentTerms: PaykitRequestPricing.Payment? = nil, at date: Date = Date()) -> Bool {
        guard let milliSatoshis else { return true }
        guard let payment = try? payment(using: .bitcoinLightningBolt11, at: date, quoteId: paymentTerms?.quoteId),
              paymentTerms == nil || paymentTerms == payment, payment.isValid(at: date) else { return false }
        let (required, overflow) = payment.amount.atomic.multipliedReportingOverflow(by: 1000)
        return !overflow && milliSatoshis == required
    }

    func acceptsLightningInvoiceAmount(satoshis: UInt64) -> Bool {
        satoshis == 0 || acceptsPaymentAmount(satoshis, method: .bitcoinLightningBolt11)
    }

    func acceptsPaymentAmount(
        _ amountSats: UInt64,
        method: PublicPaykitService.MethodId,
        paymentTerms: PaykitRequestPricing.Payment? = nil,
        at date: Date = Date()
    ) -> Bool {
        guard let payment = try? payment(using: method, at: date, quoteId: paymentTerms?.quoteId),
              paymentTerms == nil || paymentTerms == payment, payment.isValid(at: date) else { return false }
        return payment.amount.atomic == amountSats
    }

    func acceptsPayment(
        _ amount: PaykitAmount,
        method: PublicPaykitService.MethodId,
        paymentTerms: PaykitRequestPricing.Payment?,
        at date: Date = Date()
    ) -> Bool {
        guard let paymentTerms, paymentTerms.amount == amount, paymentTerms.isValid(at: date),
              let current = try? payment(using: method, at: date, quoteId: paymentTerms.quoteId)
        else { return false }
        return current == paymentTerms
    }

    func belongs(to subscription: PaykitSubscription) -> Bool {
        billingPeriod != nil &&
            paymentRequestId == subscription.paymentRequestId &&
            counterparty == subscription.counterparty
    }

    static func sats(fromBitcoinAmount amount: String) -> UInt64? {
        let components = amount.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let digits = components.joined()
        guard digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              !digits.isEmpty
        else { return nil }

        let wholeBtc = components[0].isEmpty ? 0 : UInt64(components[0])
        guard let wholeBtc else { return nil }

        var fraction = components.count == 2 ? String(components[1]) : ""
        while fraction.last == "0" {
            fraction.removeLast()
        }
        guard fraction.count <= 8 else { return nil }

        let fractionSats = UInt64(fraction.padding(toLength: 8, withPad: "0", startingAt: 0)) ?? 0
        let (wholeSats, wholeOverflow) = wholeBtc.multipliedReportingOverflow(by: 100_000_000)
        let (amountSats, totalOverflow) = wholeSats.addingReportingOverflow(fractionSats)
        guard !wholeOverflow, !totalOverflow, amountSats > 0 else { return nil }
        return amountSats
    }

    static func parseDate(_ timestamp: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: timestamp) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: timestamp)
    }

    static func note(from metadata: Paykit.PrivateJsonObject) -> String? {
        guard let data = metadata.exportText().data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let note = object["note"] as? String
        else { return nil }

        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedNote.isEmpty ? nil : trimmedNote
    }

    private static func deliveryStatus(from status: Paykit.OutboundPrivateMessageStatus?) -> DeliveryStatus {
        if case .sent? = status {
            return .sent
        }
        return .queued
    }
}

struct PaykitPaymentRequestTarget: Identifiable, Equatable, Hashable {
    let publicKey: String

    var id: String {
        publicKey
    }
}

/// Whether the saved contacts' payment request eligibility is known.
enum PaykitPaymentRequestTargetsStatus: Equatable {
    case loading
    case loaded
    case failed
}

struct PaykitPaymentRequestTargetDiscovery: Equatable {
    let targets: [PaykitPaymentRequestTarget]
    let isComplete: Bool
    let capabilityCheckedPublicKeys: Set<String>
}

struct PaykitPaymentRequestDraft: Hashable {
    let amount: PaykitAmount
    var acceptedPaymentEndpointIdentifiers: [String]?
    let note: String
    let expiresAt: Date

    init(amount: PaykitAmount, acceptedPaymentEndpointIdentifiers: [String]? = nil, note: String, expiresAt: Date) {
        self.amount = amount
        self.acceptedPaymentEndpointIdentifiers = acceptedPaymentEndpointIdentifiers
        self.note = note
        self.expiresAt = expiresAt
    }
}

struct PaykitSubscriptionDraft: Hashable {
    var amount: PaykitAmount
    var acceptedPaymentEndpointIdentifiers: [String]?
    var name: String
    var description: String
    var frequency: PaykitSubscriptionRecurrence.Unit
    var expiresAt: Date
    var iconData: Data?

    static var empty: PaykitSubscriptionDraft {
        PaykitSubscriptionDraft(amount: PaykitAmount(asset: .btc, atomic: 0), name: "", description: "", frequency: .month,
                                expiresAt: Date().addingTimeInterval(7 * 24 * 60 * 60), iconData: nil)
    }
}

struct PaykitPaymentRequestSnapshot: Equatable {
    let incoming: [PaykitPaymentRequest]
    let history: [PaykitPaymentRequest]
    let subscriptions: [PaykitSubscription]
    let receivedPaymentContacts: PaykitReceivedPaymentContacts

    init(
        incoming: [PaykitPaymentRequest],
        history: [PaykitPaymentRequest],
        subscriptions: [PaykitSubscription] = [],
        receivedPaymentContacts: PaykitReceivedPaymentContacts = PaykitReceivedPaymentContacts()
    ) {
        self.incoming = incoming
        self.history = history
        self.subscriptions = subscriptions
        self.receivedPaymentContacts = receivedPaymentContacts
    }
}

private struct IncomingPaykitPaymentRequestRejection {
    struct ID: Hashable {
        let paymentRequestId: String
        let reason: PaykitPaymentRequest.ParseFailure
        let redactedCounterparty: String
    }

    let id: ID
    let message: String
}

private actor IncomingPaykitPaymentRequestRejectionLog {
    private var loggedIds: Set<IncomingPaykitPaymentRequestRejection.ID> = []

    func newlySeen(
        _ rejections: [IncomingPaykitPaymentRequestRejection]
    ) -> [IncomingPaykitPaymentRequestRejection] {
        var currentIds: Set<IncomingPaykitPaymentRequestRejection.ID> = []
        var newRejections: [IncomingPaykitPaymentRequestRejection] = []

        for rejection in rejections where currentIds.insert(rejection.id).inserted {
            if !loggedIds.contains(rejection.id) {
                newRejections.append(rejection)
            }
        }

        loggedIds = currentIds
        return newRejections
    }
}

enum PaykitPaymentRequestDiagnostics {
    static func redactedCounterparty(_ input: String) -> String {
        guard let publicKey = PubkyPublicKeyFormat.normalized(input) else { return "<invalid>" }
        return PubkyPublicKeyFormat.redacted(publicKey)
    }
}

enum PaykitPaymentRequestError: LocalizedError, Equatable {
    case requestUnavailable
    case requestExpired
    case operationInProgress
    case amountMismatch
    case subscriptionTooLong
    case noteTooLong

    var errorDescription: String? {
        switch self {
        case .requestUnavailable:
            t("wallet__payment_request_unavailable")
        case .requestExpired:
            t("wallet__payment_request_expired")
        case .operationInProgress:
            t("wallet__payment_request_in_progress")
        case .amountMismatch:
            t("wallet__payment_request_mismatch")
        case .subscriptionTooLong:
            t("subscriptions__content_too_long")
        case .noteTooLong:
            t("wallet__payment_request_note_too_long")
        }
    }
}

protocol PaykitPaymentRequestSdkHandling: Sendable {
    func observeState(priority: PaykitSdkOperationLock.Priority, expectedIdentity: String?) async throws -> Paykit.PaykitStateObservation
    func receiveAndObserveState(
        expectedIdentity: String,
        onReceive: @Sendable ([Paykit.PrivateStreamCounterpartyIntakeReport]) -> Date
    ) async throws -> (observation: Paykit.PaykitStateObservation, synchronizationDate: Date)
    func processOutboundPrivateMessages(counterparty: String) async throws -> Paykit.OutboundPrivateSendReport
    func processOutboundPrivateMessages(counterparty: String, priority: PaykitSdkOperationLock.Priority) async throws -> Paykit
        .OutboundPrivateSendReport
    func processPendingPrivateMessages(priority: PaykitSdkOperationLock.Priority) async throws -> [Paykit.OutboundPrivateCounterpartySendReport]
    func receivePrivateMessagesFromLinkedPeers(priority: PaykitSdkOperationLock.Priority) async throws
        -> [Paykit.PrivateStreamCounterpartyIntakeReport]
    func paymentRequests() async throws -> [Paykit.PaymentRequestRecord]
    func sharedPaymentRequests() async throws -> [Paykit.PaymentRequestRecord]
    func sharedPaymentRequests(priority: PaykitSdkOperationLock.Priority) async throws -> [Paykit.PaymentRequestRecord]
    func sharedPaymentRequests(expectedIdentity: String) async throws -> [Paykit.PaymentRequestRecord]
    func identityStatus() async throws -> Paykit.IdentityStatus?
    func identityStatus(priority: PaykitSdkOperationLock.Priority) async throws -> Paykit.IdentityStatus?
    func linkedPeers() async throws -> [Paykit.LinkedPeerRecord]
    func linkedPeers(priority: PaykitSdkOperationLock.Priority) async throws -> [Paykit.LinkedPeerRecord]
    func canReceivePaymentRequests(publicKey: String, priority: PaykitPublicReadPriority) async throws -> Bool
    func proposePaymentRequest(
        counterparty: String,
        terms: Paykit.PaymentRequestTerms,
        expectedIdentity: String
    ) async throws -> Paykit.PaymentRequestRecord
    func uploadProfileAvatar(bytes: Data, contentType: String, expectedIdentity: String?) async throws -> String
    func acceptPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        expectedProposalStreamItemId: UInt64
    ) async throws -> Paykit.PaymentRequestRecord
    func claimPaymentRequestForExecution(counterparty: String, paymentRequestId: String) async throws -> Paykit.PaymentRequestRecord
    func rejectPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        reason: String?
    ) async throws -> Paykit.PaymentRequestRecord
    func cancelPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        reason: String?
    ) async throws -> Paykit.PaymentRequestRecord
}

extension PaykitSdkService: PaykitPaymentRequestSdkHandling {}

enum PaykitPaymentRequestRefreshMode: Comparable {
    case stored
    case inbox
    case full
}

struct PaykitPaymentRequestService {
    private let sdk: any PaykitPaymentRequestSdkHandling
    private let now: @Sendable () -> Date
    private let subscriptionNow: @Sendable () -> Date
    private let isPrivatePaymentPublishingEnabled: @Sendable () -> Bool
    private let canReceiveLightning: @MainActor @Sendable () -> Bool
    private let marketRate: @MainActor @Sendable () -> PaykitExchangeRate?
    private let logWarning: @Sendable (String) -> Void
    private let incomingRejectionLog = IncomingPaykitPaymentRequestRejectionLog()

    init(
        sdk: any PaykitPaymentRequestSdkHandling = PaykitSdkService.shared,
        now: @escaping @Sendable () -> Date = { Date() },
        subscriptionNow: (@Sendable () -> Date)? = nil,
        isPrivatePaymentPublishingEnabled: @escaping @Sendable () -> Bool = {
            UserDefaults.standard.bool(forKey: PrivatePaykitService.publishingEnabledKey)
        },
        canReceiveLightning: @escaping @MainActor @Sendable () -> Bool = {
            LightningService.shared.channels?.contains(where: \.isUsable) ?? false || SparkManager.shared.isReady
        },
        marketRate: @escaping @MainActor @Sendable ()
            -> PaykitExchangeRate? = { CurrencyService.shared.loadCachedRates()?.first { $0.quote == "USD" }.map { PaykitExchangeRate(
                price: $0.lastPrice,
                timestamp: $0.timestamp
            ) } },
        logWarning: @escaping @Sendable (String) -> Void = {
            Logger.warn($0, context: "PaykitPaymentRequest")
        }
    ) {
        self.sdk = sdk
        self.canReceiveLightning = canReceiveLightning
        self.marketRate = marketRate
        self.now = now
        self.subscriptionNow = subscriptionNow ?? { SubscriptionClock.subscriptionDate(from: now()) }
        self.isPrivatePaymentPublishingEnabled = isPrivatePaymentPublishingEnabled
        self.logWarning = logWarning
    }

    func synchronize(
        mode: PaykitPaymentRequestRefreshMode = .full,
        priority: PaykitSdkOperationLock.Priority = .ordered,
        messagePriority: PaykitSdkOperationLock.Priority = .ordered,
        expectedIdentity: String? = nil,
        combineReceiveObservation: Bool = false
    ) async throws -> PaykitPaymentRequestSnapshot {
        if mode == .full {
            try await processPendingMessages(priority: messagePriority)
        }
        let observation: Paykit.PaykitStateObservation
        let synchronizationDate: Date
        if combineReceiveObservation, mode >= .inbox, priority == .background, messagePriority == .background, let expectedIdentity {
            let received = try await sdk.receiveAndObserveState(expectedIdentity: expectedIdentity) { reports in
                logIntakeFailures(reports)
                return now()
            }
            observation = received.observation
            synchronizationDate = received.synchronizationDate
        } else {
            if mode >= .inbox {
                let intakeReports = try await sdk.receivePrivateMessagesFromLinkedPeers(priority: messagePriority)
                logIntakeFailures(intakeReports)
            }
            synchronizationDate = now()
            observation = try await sdk.observeState(priority: priority, expectedIdentity: expectedIdentity)
        }
        let sharedRecords = observation.paymentRequests
        let records = sharedRecords.filter(PaykitSdkService.isBitkitPaymentRequest)
        let blockedPeers = observation.linkedPeers.filter { $0.state == .blocked }
        let availableRecords = records.filter { record in
            !blockedPeers.contains {
                PubkyPublicKeyFormat.matches($0.counterparty, record.counterparty)
            }
        }
        var rejections: [IncomingPaykitPaymentRequestRejection] = []
        let incoming = availableRecords.compactMap { record in
            switch PaykitPaymentRequest.parseIncoming(record: record, now: synchronizationDate) {
            case let .success(request):
                return request
            case let .failure(reason):
                if reason.shouldLogIncomingRejection {
                    let redactedCounterparty = PaykitPaymentRequestDiagnostics.redactedCounterparty(record.counterparty)
                    rejections.append(IncomingPaykitPaymentRequestRejection(
                        id: IncomingPaykitPaymentRequestRejection.ID(
                            paymentRequestId: record.paymentRequestId,
                            reason: reason,
                            redactedCounterparty: redactedCounterparty
                        ),
                        message: "Rejected incoming Paykit payment request: category=parse reason=\(reason.rawValue) " +
                            "counterparty=\(redactedCounterparty)"
                    ))
                }
                return nil
            }
        }
        for rejection in await incomingRejectionLog.newlySeen(rejections) {
            logWarning(rejection.message)
        }
        let history = records.compactMap {
            PaykitPaymentRequest(historyRecord: $0, now: synchronizationDate)
        }
        let subscriptions = availableRecords.compactMap { PaykitSubscription(record: $0) }
        return PaykitPaymentRequestSnapshot(
            incoming: incoming,
            history: history,
            subscriptions: subscriptions,
            receivedPaymentContacts: PaykitReceivedPaymentContacts(records: sharedRecords)
        )
    }

    func lifecycleState(of request: PaykitPaymentRequest) async throws -> Paykit.PaymentRequestLifecycleState? {
        try await sdk.paymentRequests().first {
            $0.paymentRequestId == request.paymentRequestId &&
                $0.counterparty == request.counterparty &&
                $0.localRole == .payer
        }?.state
    }

    func eligibleTargets(savedPublicKeys: [String], expectedIdentity: String) async throws -> [PaykitPaymentRequestTarget] {
        try await discoverEligibleTargets(savedPublicKeys: savedPublicKeys, expectedIdentity: expectedIdentity).targets
    }

    /// Keeps a previously eligible target when its capability lookup fails, so a transient transport error does not hide it.
    /// Foreground lookups use the interactive read lane; background refreshes pass `.bulk`.
    func discoverEligibleTargets(
        savedPublicKeys: [String],
        expectedIdentity: String,
        previousTargets: [PaykitPaymentRequestTarget] = [],
        priority: PaykitPublicReadPriority = .interactive
    ) async throws -> PaykitPaymentRequestTargetDiscovery {
        let unavailable = PaykitPaymentRequestTargetDiscovery(targets: [], isComplete: true, capabilityCheckedPublicKeys: [])
        guard isPrivatePaymentPublishingEnabled(),
              await !Self.acceptedPaymentEndpointIdentifiers(canReceiveLightning: canReceiveLightning()).isEmpty else { return unavailable }
        let sdkPriority: PaykitSdkOperationLock.Priority = priority == .bulk ? .background : .interactive
        guard let identityStatus = try await sdk.identityStatus(priority: sdkPriority),
              identityStatus.capability == .privateLinkCapable,
              PubkyPublicKeyFormat.matches(identityStatus.publicKey, expectedIdentity)
        else { return unavailable }
        var seenSavedKeys = Set<String>()
        let savedKeys = savedPublicKeys.compactMap(PubkyPublicKeyFormat.normalized).filter {
            seenSavedKeys.insert($0).inserted
        }
        let linkedPeers = try await sdk.linkedPeers(priority: sdkPriority).filter { $0.state == .linked }
        let linkedKeys = Set(linkedPeers.compactMap { PubkyPublicKeyFormat.normalized($0.counterparty) })
        let candidates = savedKeys.filter { linkedKeys.contains($0) }
        let lookup: @Sendable (String) async throws -> (String, Result<Bool, Error>) = { [sdk] publicKey in
            do {
                try Task.checkCancellation()
                let canReceive = try await sdk.canReceivePaymentRequests(publicKey: publicKey, priority: priority)
                try Task.checkCancellation()
                return (publicKey, .success(canReceive))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                return (publicKey, .failure(error))
            }
        }
        let capabilities = try await withThrowingTaskGroup(of: (String, Result<Bool, Error>).self) { group in
            var remaining = candidates.makeIterator()
            for _ in 0 ..< 8 {
                guard let publicKey = remaining.next() else { break }
                group.addTask { try await lookup(publicKey) }
            }
            var results: [String: Result<Bool, Error>] = [:]
            while let (publicKey, result) = try await group.next() {
                try Task.checkCancellation()
                results[publicKey] = result
                if let nextKey = remaining.next() {
                    group.addTask { try await lookup(nextKey) }
                }
            }
            return results
        }
        try Task.checkCancellation()

        var targets: [PaykitPaymentRequestTarget] = []
        var isComplete = true
        var capabilityCheckedPublicKeys = Set<String>()
        for publicKey in candidates {
            guard let result = capabilities[publicKey] else { continue }
            switch result {
            case let .success(canReceive):
                capabilityCheckedPublicKeys.insert(publicKey)
                if canReceive {
                    targets.append(PaykitPaymentRequestTarget(publicKey: publicKey))
                }
            case let .failure(error):
                isComplete = false
                logWarning("Failed to inspect Paykit payment request support for \(PubkyPublicKeyFormat.redacted(publicKey)): \(error)")
                if let previousTarget = previousTargets.first(where: {
                    PubkyPublicKeyFormat.matches($0.publicKey, publicKey)
                }) {
                    targets.append(previousTarget)
                }
            }
        }
        return PaykitPaymentRequestTargetDiscovery(
            targets: targets, isComplete: isComplete, capabilityCheckedPublicKeys: capabilityCheckedPublicKeys
        )
    }

    func propose(
        _ draft: PaykitPaymentRequestDraft,
        to target: PaykitPaymentRequestTarget,
        savedPublicKeys: [String],
        expectedIdentity: String
    ) async throws -> PaykitPaymentRequest {
        let enabled = await Self.acceptedPaymentEndpointIdentifiers(canReceiveLightning: canReceiveLightning())
        let acceptedPaymentEndpointIdentifiers = draft.acceptedPaymentEndpointIdentifiers.map { selected in
            enabled.filter { selected.contains($0) }
        } ?? enabled
        let proposalDate = now()
        guard draft.amount.atomic > 0, !acceptedPaymentEndpointIdentifiers.isEmpty else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        guard draft.expiresAt > proposalDate else {
            throw PaykitPaymentRequestError.requestExpired
        }
        guard let selectedSavedKey = savedPublicKeys.first(where: { PubkyPublicKeyFormat.matches($0, target.publicKey) }),
              try await eligibleTargets(savedPublicKeys: [selectedSavedKey], expectedIdentity: expectedIdentity).contains(target)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        let metadataData = try JSONSerialization.data(withJSONObject: ["note": draft.note])
        let metadataText = String(decoding: metadataData, as: UTF8.self)
        let rates = try await PaykitRequestPricing.rates(requested: draft.amount.asset,
                                                         endpoints: acceptedPaymentEndpointIdentifiers, market: marketRate(), at: proposalDate)
        let terms = try Paykit.PaymentRequestTerms(
            amount: Paykit.PaymentRequestAmount(
                value: draft.amount.value,
                asset: draft.amount.asset.rawValue
            ),
            paymentReference: Paykit.PaymentReference(text: "bitkit-\(UUID().uuidString)"),
            proposalExpiresAt: Self.timestamp(draft.expiresAt),
            recurrence: nil,
            acceptedPaymentEndpointIdentifiers: acceptedPaymentEndpointIdentifiers,
            paymentEndpoints: nil,
            requiredAppId: "bitkit",
            conversion: rates.isEmpty ? nil : .fixed(rates: rates),
            paymentDeadline: .at(timestamp: Self.timestamp(draft.expiresAt)),
            metadata: Paykit.PrivateJsonObject(text: metadataText)
        )
        let record = try await proposePaymentRequest(
            to: target,
            terms: terms,
            expectedIdentity: expectedIdentity,
            tooLarge: .noteTooLong
        )
        let wasSent = await proposalWasSent(record, to: target.publicKey, expectedIdentity: expectedIdentity)
        let deliveryStatus = wasSent ? PaykitPaymentRequest.DeliveryStatus.sent : .queued
        return PaykitPaymentRequest(
            createdRecord: record,
            draft: draft,
            target: target,
            acceptedPaymentEndpointIdentifiers: acceptedPaymentEndpointIdentifiers,
            deliveryStatus: deliveryStatus,
            createdAt: proposalDate
        )
    }

    func proposeSubscription(
        _ draft: PaykitSubscriptionDraft,
        to target: PaykitPaymentRequestTarget,
        savedPublicKeys: [String],
        expectedIdentity: String,
        validateBeforeProposing: @MainActor () throws -> Void
    ) async throws -> PaykitSubscription {
        let acceptedPaymentEndpointIdentifiers = await PaykitRequestPricing.subscriptionEndpoints(
            requested: draft.amount.asset,
            available: Self.acceptedPaymentEndpointIdentifiers(canReceiveLightning: canReceiveLightning()),
            selected: draft.acceptedPaymentEndpointIdentifiers
        )
        let validationDate = now()
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft.amount.atomic > 0,
              !name.isEmpty,
              draft.frequency.isSupported,
              !acceptedPaymentEndpointIdentifiers.isEmpty
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        guard draft.expiresAt > validationDate else {
            throw PaykitPaymentRequestError.requestExpired
        }
        guard let selectedSavedKey = savedPublicKeys.first(where: { PubkyPublicKeyFormat.matches($0, target.publicKey) }),
              try await eligibleTargets(savedPublicKeys: [selectedSavedKey], expectedIdentity: expectedIdentity).contains(target)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }

        try PaykitSubscriptionProposal.validate(subscriptionTerms(
            draft,
            iconURI: draft.iconData == nil ? nil : PaykitSubscriptionProposal.reservedIconURI,
            endpoints: acceptedPaymentEndpointIdentifiers,
            proposalDate: validationDate
        ))
        let iconURI: String? = if let iconData = draft.iconData {
            try await sdk.uploadProfileAvatar(
                bytes: Self.compressedSubscriptionIcon(iconData),
                contentType: "image/jpeg",
                expectedIdentity: expectedIdentity
            )
        } else {
            nil
        }
        guard try await eligibleTargets(savedPublicKeys: [selectedSavedKey], expectedIdentity: expectedIdentity).contains(target) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        try await validateBeforeProposing()
        guard await PaykitRequestPricing.subscriptionEndpoints(
            requested: draft.amount.asset,
            available: Self.acceptedPaymentEndpointIdentifiers(canReceiveLightning: canReceiveLightning()),
            selected: draft.acceptedPaymentEndpointIdentifiers
        ) == acceptedPaymentEndpointIdentifiers else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        let proposalDate = now()
        guard draft.expiresAt > proposalDate else {
            throw PaykitPaymentRequestError.requestExpired
        }
        let terms = try subscriptionTerms(
            draft,
            iconURI: iconURI,
            endpoints: acceptedPaymentEndpointIdentifiers,
            proposalDate: proposalDate
        )
        try PaykitSubscriptionProposal.validate(terms)
        let record = try await proposePaymentRequest(
            to: target,
            terms: terms,
            expectedIdentity: expectedIdentity,
            tooLarge: .subscriptionTooLong
        )
        let deliveryStatus = await proposalWasSent(record, to: target.publicKey, expectedIdentity: expectedIdentity)
            ? PaykitPaymentRequest.DeliveryStatus.sent
            : .queued
        guard let subscription = PaykitSubscription(record: record, deliveryStatusOverride: deliveryStatus) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        return subscription
    }

    /// The SDK refuses a proposal that does not fit one Paykit message before queueing anything.
    private func proposePaymentRequest(
        to target: PaykitPaymentRequestTarget,
        terms: Paykit.PaymentRequestTerms,
        expectedIdentity: String,
        tooLarge: PaykitPaymentRequestError
    ) async throws -> Paykit.PaymentRequestRecord {
        do {
            return try await sdk.proposePaymentRequest(counterparty: target.publicKey, terms: terms, expectedIdentity: expectedIdentity)
        } catch let PaykitError.Protocol(code, _) where code == Self.messageTooLargeCode {
            throw tooLarge
        }
    }

    static let messageTooLargeCode = "message_too_large"

    private func subscriptionTerms(
        _ draft: PaykitSubscriptionDraft,
        iconURI: String?,
        endpoints: [String],
        proposalDate: Date
    ) throws -> Paykit.PaymentRequestTerms {
        var subscriptionMetadata: [String: Any] = [
            "version": 1,
            "description": draft.description.trimmingCharacters(in: .whitespacesAndNewlines),
            "benefits": [],
        ]
        if let iconURI {
            subscriptionMetadata["icon_uri"] = iconURI
        }
        let metadataData = try JSONSerialization.data(withJSONObject: [
            "note": draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "subscription": subscriptionMetadata,
        ])
        let metadataText = String(decoding: metadataData, as: UTF8.self)
        let rates = try PaykitRequestPricing.rates(requested: draft.amount.asset, endpoints: endpoints, market: nil, at: proposalDate)
        let timestamp = Self.timestamp(proposalDate)
        let recurrence = Paykit.PaymentRequestRecurrence(
            every: 1,
            unit: draft.frequency.rawValue,
            startsAt: timestamp,
            anchor: timestamp,
            endsAt: nil
        )
        return try Paykit.PaymentRequestTerms(
            amount: Paykit.PaymentRequestAmount(
                value: draft.amount.value,
                asset: draft.amount.asset.rawValue
            ),
            paymentReference: Paykit.PaymentReference(text: "bitkit-\(UUID().uuidString)"),
            proposalExpiresAt: Self.timestamp(draft.expiresAt),
            recurrence: recurrence,
            acceptedPaymentEndpointIdentifiers: endpoints,
            paymentEndpoints: nil,
            requiredAppId: "bitkit",
            conversion: rates.isEmpty ? nil : .fixed(rates: rates),
            paymentDeadline: nil,
            metadata: Paykit.PrivateJsonObject(text: metadataText)
        )
    }

    func ensurePaymentAllowed(_ request: PaykitPaymentRequest) async throws {
        guard !request.isPaymentDeadlineExpired(at: now()) else {
            throw PaykitPaymentRequestError.requestExpired
        }
        guard try await !sdk.linkedPeers().contains(where: {
            $0.state == .blocked && PubkyPublicKeyFormat.matches($0.counterparty, request.counterparty)
        }) else { throw PaykitPaymentRequestError.requestUnavailable }
        guard !request.isPaymentDeadlineExpired(at: now()) else {
            throw PaykitPaymentRequestError.requestExpired
        }
    }

    func accept(_ request: PaykitPaymentRequest) async throws {
        guard !request.isExpired(at: now()) else {
            throw PaykitPaymentRequestError.requestExpired
        }

        guard let proposalStreamItemId = request.proposalStreamItemId else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        _ = try await sdk.acceptPaymentRequest(
            counterparty: request.counterparty,
            paymentRequestId: request.paymentRequestId,
            expectedProposalStreamItemId: proposalStreamItemId
        )
    }

    func claimForPayment(_ request: PaykitPaymentRequest) async throws {
        let record = try await sdk.claimPaymentRequestForExecution(counterparty: request.counterparty, paymentRequestId: request.paymentRequestId)
        if let period = request.billingPeriod {
            guard let subscription = PaykitSubscription(record: record), !subscription.paidPeriods.contains(period) else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
        }
    }

    func reject(_ request: PaykitPaymentRequest) async throws {
        guard !request.isExpired(at: now()) else {
            throw PaykitPaymentRequestError.requestExpired
        }

        _ = try await sdk.rejectPaymentRequest(
            counterparty: request.counterparty,
            paymentRequestId: request.paymentRequestId,
            reason: nil
        )
        _ = try? await processPendingMessages()
    }

    func cancel(_ request: PaykitPaymentRequest) async throws {
        _ = try await sdk.cancelPaymentRequest(
            counterparty: request.counterparty,
            paymentRequestId: request.paymentRequestId,
            reason: nil
        )
        _ = try? await processPendingMessages()
    }

    func accept(_ subscription: PaykitSubscription) async throws -> PaykitSubscription {
        guard subscription.isProposalActionable(at: subscriptionNow()) else {
            throw PaykitPaymentRequestError.requestExpired
        }

        guard let proposalStreamItemId = subscription.proposalStreamItemId else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        let record = try await sdk.acceptPaymentRequest(
            counterparty: subscription.counterparty,
            paymentRequestId: subscription.paymentRequestId,
            expectedProposalStreamItemId: proposalStreamItemId
        )
        guard let subscription = PaykitSubscription(record: record) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        return subscription
    }

    func cancel(_ subscription: PaykitSubscription) async throws -> PaykitSubscription {
        guard subscription.canCancel(at: subscriptionNow()) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }

        let record = try await sdk.cancelPaymentRequest(
            counterparty: subscription.counterparty,
            paymentRequestId: subscription.paymentRequestId,
            reason: nil
        )
        _ = try? await processPendingMessages()
        guard let subscription = PaykitSubscription(record: record) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        return subscription
    }

    static func acceptedPaymentEndpointIdentifiers(canReceiveLightning: Bool) -> [String] {
        PublicPaykitService.MethodId.publishableMethodIds.compactMap { methodId in
            if methodId == .usdtArbitrum {
                return PublicPaykitService.isUsdtPaymentOptionEnabled() ? methodId.rawValue : nil
            }
            if methodId == .bitcoinLightningBolt11 {
                return canReceiveLightning && PublicPaykitService.isLightningPaymentOptionEnabled() ? methodId.rawValue : nil
            }
            guard methodId.onchainNetwork == Env.network,
                  PublicPaykitService.isOnchainPaymentOptionEnabled()
            else { return nil }
            return methodId.rawValue
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func compressedSubscriptionIcon(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 400,
              ] as CFDictionary), let compressed = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.8)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        return compressed
    }

    @discardableResult
    private func processPendingMessages(
        to counterparty: String? = nil,
        priority: PaykitSdkOperationLock.Priority = .ordered
    ) async throws -> [Paykit.OutboundPrivateCounterpartySendReport] {
        do {
            let reports: [Paykit.OutboundPrivateCounterpartySendReport]
            if let counterparty {
                let report = try await sdk.processOutboundPrivateMessages(counterparty: counterparty, priority: .interactive)
                reports = [Paykit.OutboundPrivateCounterpartySendReport(
                    counterparty: counterparty,
                    report: report,
                    error: nil
                )]
            } else {
                reports = try await sdk.processPendingPrivateMessages(priority: priority)
            }
            for report in reports {
                if let error = report.error {
                    logWarning(
                        "Failed to deliver Paykit private messages to \(PubkyPublicKeyFormat.redacted(report.counterparty)): \(error.redactedContext())"
                    )
                }
                for failure in report.report?.failed ?? [] {
                    logWarning(
                        "Failed to deliver Paykit private message \(failure.outboundMessageId) to " +
                            "\(PubkyPublicKeyFormat.redacted(report.counterparty)): \(failure.error.redactedContext())"
                    )
                }
            }
            return reports
        } catch is CancellationError {
            throw CancellationError()
        } catch PaykitPaymentRequestError.operationInProgress {
            throw PaykitPaymentRequestError.operationInProgress
        } catch {
            logWarning("Failed to deliver pending Paykit private messages: \(error)")
            return []
        }
    }

    private func proposalWasSent(
        _ record: Paykit.PaymentRequestRecord,
        to counterparty: String,
        expectedIdentity: String
    ) async -> Bool {
        let reports: [Paykit.OutboundPrivateCounterpartySendReport]
        do {
            reports = try await processPendingMessages(to: counterparty)
        } catch {
            return record.proposalOutboundStatus == .sent
        }
        if case .sent? = record.proposalOutboundStatus {
            return true
        }
        guard let messageId = record.proposalOutboundMessageId else { return false }
        if reports.contains(where: { report in
            PubkyPublicKeyFormat.matches(report.counterparty, record.counterparty) &&
                report.report?.sent.contains(messageId) == true
        }) {
            return true
        }
        if reports.contains(where: { report in
            PubkyPublicKeyFormat.matches(report.counterparty, record.counterparty) &&
                report.report?.failed.contains(where: { $0.outboundMessageId == messageId }) == true
        }) {
            return false
        }
        guard !Task.isCancelled else { return false }
        do {
            let records = try await sdk.sharedPaymentRequests(expectedIdentity: expectedIdentity)
            guard !Task.isCancelled else { return false }
            return records.contains {
                PubkyPublicKeyFormat.matches($0.counterparty, record.counterparty) &&
                    $0.paymentRequestId == record.paymentRequestId &&
                    $0.localRole == .payee &&
                    $0.proposalOutboundMessageId == messageId &&
                    $0.proposalOutboundStatus == .sent
            }
        } catch is CancellationError {
            return false
        } catch {
            logWarning("Failed to read Paykit proposal delivery status: \(error)")
            return false
        }
    }

    private func logIntakeFailures(_ reports: [Paykit.PrivateStreamCounterpartyIntakeReport]) {
        for report in reports {
            guard let error = report.error else { continue }
            logWarning(
                "Failed to receive Paykit private messages from \(PubkyPublicKeyFormat.redacted(report.counterparty)): \(error.redactedContext())"
            )
        }
    }
}

protocol PaykitPaymentRequestIdStoring {
    func load(identity: String) throws -> Set<PaykitPaymentRequest.ID>
    func save(_ ids: Set<PaykitPaymentRequest.ID>, identity: String) throws
}

enum PaykitPaymentRequestPresentationDeferral: Equatable {
    case retryScheduled
    case requestedPresentationEnded
    case requestExpired(wasRequested: Bool)
    case ignored
}

enum PaykitPaymentRequestPresentationCoordinator {
    @MainActor
    static func canPresentPreparedRequest(
        isSceneActive: Bool,
        isUnlocked: Bool,
        context: ContactPaymentContext,
        app: AppViewModel,
        resetWalletSendState: () -> Void
    ) -> Bool {
        guard app.ownsContactPaymentContext(context) else { return false }
        guard isSceneActive, isUnlocked else {
            app.resetSendState()
            resetWalletSendState()
            return false
        }
        return true
    }

    @MainActor
    static func handleAmountMismatch(
        _ error: Error,
        request: PaykitPaymentRequest,
        manager: PaykitPaymentRequestManager,
        showError: (Error) -> Void
    ) -> Bool {
        guard error as? PaykitPaymentRequestError == .amountMismatch else { return false }
        showError(error)
        _ = manager.markPresentedIfPending(request)
        return true
    }

    @MainActor
    static func handleUnavailablePaymentRoute(
        _ request: PaykitPaymentRequest,
        app: AppViewModel,
        manager: PaykitPaymentRequestManager,
        resetWalletSendState: () -> Void
    ) {
        let paymentRejected = app.didRejectScannedPayment
        app.resetSendState()
        resetWalletSendState()
        manager.handleUnavailablePaymentRoute(request, paymentRejected: paymentRejected)
    }
}

struct PaykitPaymentRequestIdStore: PaykitPaymentRequestIdStoring {
    private static let backupChanged = PassthroughSubject<Void, Never>()
    static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        backupChanged.eraseToAnyPublisher()
    }

    var key: KeychainEntryType = .paykitPresentedPaymentRequests

    private struct State: Codable {
        var idsByIdentity: [String: [PaykitPaymentRequest.ID]]
    }

    func load(identity: String) throws -> Set<PaykitPaymentRequest.ID> {
        guard let data = try Keychain.load(key: key) else { return [] }
        let state = try JSONDecoder().decode(State.self, from: data)
        guard let normalizedIdentity = PubkyPublicKeyFormat.normalized(identity) else { return [] }
        return Set(state.idsByIdentity[normalizedIdentity] ?? [])
    }

    func save(_ ids: Set<PaykitPaymentRequest.ID>, identity: String) throws {
        guard let normalizedIdentity = PubkyPublicKeyFormat.normalized(identity) else { return }
        var state: State = if let data = try Keychain.load(key: key) {
            try JSONDecoder().decode(State.self, from: data)
        } else {
            State(idsByIdentity: [:])
        }
        state.idsByIdentity[normalizedIdentity] = Array(ids)
        try Keychain.upsert(key: key, data: JSONEncoder().encode(state))
        if case .paykitAcceptedPaymentRequests = key {
            Self.backupChanged.send()
        }
    }

    func backupSnapshot() throws -> [String: [PaykitPaymentStateBackup.RequestID]] {
        guard let data = try Keychain.load(key: key) else { return [:] }
        return try JSONDecoder().decode(State.self, from: data).idsByIdentity.mapValues {
            $0.map { PaykitPaymentStateBackup.RequestID($0, billingPeriod: nil) }
        }
    }

    func restoreBackup(_ snapshot: [String: [PaykitPaymentStateBackup.RequestID]]) throws {
        let state = State(idsByIdentity: snapshot.mapValues { $0.map { $0.restored(billingPeriod: nil) } })
        try Keychain.upsert(key: key, data: JSONEncoder().encode(state))
    }
}

@Observable
@MainActor
final class PaykitPaymentRequestManager {
    private static let presentationRetryDelays = Array(repeating: TimeInterval(2), count: 14)
    private static let automaticPresentationRetryDelay = TimeInterval(120)
    private static let recentEligibilityCheckInterval = TimeInterval(30)

    private(set) var pendingRequests: [PaykitPaymentRequest] = []

    /// Incoming one-time requests that expired before the user accepted or paid them, without being opened.
    private(set) var silentlyExpiredRequests: [PaykitPaymentRequest] = []
    /// A refresh that started before an expiry can put the request back, so report each one once.
    private var reportedSilentExpirationIds: Set<PaykitPaymentRequest.ID> = []
    private(set) var silentExpirationTrigger = 0
    private(set) var retainedHardwareRetries: [PaykitPaymentRequest.ID: PendingPaykitPaymentProof] = [:]
    private(set) var historyRequests: [PaykitPaymentRequest] = []
    /// Requests of the last refresh that Paykit has as paid, expired, rejected or canceled, and that nothing here is paying.
    private(set) var endedRequestIds: Set<PaykitPaymentRequest.ID> = []
    private(set) var subscriptions: [PaykitSubscription] = []
    private(set) var receivedPaymentContacts = PaykitReceivedPaymentContacts()
    private(set) var eligibleTargets: [PaykitPaymentRequestTarget] = []
    /// Loading until a discovery for the current identity finishes; failed when it could not check every contact.
    private(set) var eligibleTargetsStatus: PaykitPaymentRequestTargetsStatus = .loading
    private var eligibilityRefreshCount = 0
    private(set) var requestedPresentationId: PaykitPaymentRequest.ID?
    private(set) var requestedSubscriptionProposalId: PaykitSubscription.ID?
    private(set) var isCreatingRequest = false
    private(set) var isProcessingSubscription = false
    private(set) var presentationRetryTrigger = 0
    private(set) var requestedPresentationExpirationTrigger = 0
    private(set) var requestedPresentationUnavailableTrigger = 0

    private let service: PaykitPaymentRequestService
    private let presentationStore: any PaykitPaymentRequestIdStoring
    private let acceptanceStore: any PaykitPaymentRequestIdStoring
    private let subscriptionStateStore: any PaykitSubscriptionStateStoring
    private let subscriptionNotificationScheduler: PaykitSubscriptionNotificationScheduler
    private let completedPaymentProofKinds: @Sendable (String) async -> [PaykitPaymentRequest.ID: PaykitPaymentProofKind]
    private let retainedHardwarePaymentsForRetry: @Sendable (String) async -> [PaykitPaymentRequest.ID: PendingPaykitPaymentProof]
    private let inFlightPaymentRequestIds: @Sendable (String) async -> Set<PaykitPaymentRequest.ID>
    private let protectedRequestIdsForSubscriptionCancellation: @Sendable (
        String,
        PaykitSubscription.ID
    ) async throws -> Set<PaykitPaymentRequest.ID>
    private let retryNow: @Sendable () -> ContinuousClock.Instant
    private let now: @Sendable () -> Date
    private let subscriptionNow: @Sendable () -> Date
    private let logWarning: @Sendable (String) -> Void
    private let isAvailable: @MainActor () -> Bool
    private let paymentActivity: PaykitPaymentActivity
    private let scheduleAcceptedRequestDelivery: @MainActor (String) async -> Void
    private var processingRequestIds: Set<PaykitPaymentRequest.ID> = []
    private var approvedPaymentRequestIds: Set<PaykitPaymentRequest.ID> = []
    private var acceptedRequestIds: Set<PaykitPaymentRequest.ID> = []
    private var presentedRequestIds: Set<PaykitPaymentRequest.ID> = []
    private var dismissedPreparingRequestIds: Set<PaykitPaymentRequest.ID> = []
    private var presentationRetryAttempts: [PaykitPaymentRequest.ID: Int] = [:]
    private var presentationRetryDeadlines: [PaykitPaymentRequest.ID: ContinuousClock.Instant] = [:]
    private var automaticPresentationDiagnosticReasons:
        [PaykitPaymentRequest.ID: Set<IncomingPaykitPaymentRequestFailureReason>] = [:]
    private var expiredRequestedPresentations: [PaykitPaymentRequest] = []
    private var unavailableRequestedPresentations: [PaykitPaymentRequest] = []
    private var isPresentingRequests = false
    private var refreshTask: (mode: PaykitPaymentRequestRefreshMode, task: Task<Bool, Never>)?
    private var expirationTask: Task<Void, Never>?
    private var presentationRetryTask: Task<Void, Never>?
    private var refreshGeneration = 0
    private var eligibilityGeneration = 0
    private var lastFullEligibilityWriteGeneration = 0
    /// The generation each single-contact refresh started at, so a full refresh that started earlier leaves that contact alone.
    private var singleEligibilityWriteGenerations: [String: Int] = [:]
    private var eligibilityCheckDates: [String: Date] = [:]
    private var eligibleTargetRefreshTasks: [String: Task<PaykitPaymentRequestTarget?, Never>] = [:]
    private var stateGeneration = 0
    private var presentationGeneration = 0
    private var activePresentationGeneration: Int?
    private var activeIdentity: String?
    private var savedPublicKeys: [String] = []
    private var persistedPresentedRequestIds: Set<PaykitPaymentRequest.ID> = []
    private var subscriptionAcceptedAt: [PaykitSubscription.ID: PaykitPreciseInstant] = [:]
    private var subscriptionClockOffset: TimeInterval {
        subscriptionNow().timeIntervalSince(now())
    }

    private var presentedSubscriptionProposalIds: Set<PaykitSubscription.ID> = []
    private var dismissedSubscriptionPaymentIds: Set<PaykitPaymentRequest.ID> = []
    private var persistedSubscriptionState = PaykitSubscriptionState()

    var outgoingRequests: [PaykitPaymentRequest] {
        historyRequests.filter { $0.direction == .outgoing }
    }

    func hasDismissedSubscriptionPayment(matching target: PaykitSubscriptionNotificationTarget) -> Bool {
        dismissedSubscriptionPaymentIds.contains(where: target.matches)
    }

    init(
        scheduleAcceptedRequestDelivery: (@MainActor (String) async -> Void)? = nil,
        paymentActivity: PaykitPaymentActivity? = nil,
        service: PaykitPaymentRequestService? = nil,
        presentationStore: any PaykitPaymentRequestIdStoring = PaykitPaymentRequestIdStore(),
        acceptanceStore: any PaykitPaymentRequestIdStoring = PaykitPaymentRequestIdStore(key: .paykitAcceptedPaymentRequests),
        subscriptionStateStore: any PaykitSubscriptionStateStoring = PaykitSubscriptionStateStore(),
        subscriptionNotificationScheduler: PaykitSubscriptionNotificationScheduler = PaykitSubscriptionNotificationScheduler(),
        completedPaymentProofKinds: @escaping @Sendable (String) async -> [PaykitPaymentRequest.ID: PaykitPaymentProofKind] = { identity in
            let bitcoin = await PaykitPaymentProofService.shared.completedRequestProofKindsAwaitingSubmission(identity: identity)
            let usdt = (try? PaykitUsdtPaymentService.shared.paymentProtection(identity: identity).completed) ?? [:]
            return bitcoin.merging(usdt) { existing, _ in existing }
        },
        inFlightPaymentRequestIds: @escaping @Sendable (String) async -> Set<PaykitPaymentRequest.ID> = { identity in
            let bitcoin = await PaykitPaymentProofService.shared.inFlightRequestIds(identity: identity)
            let usdt = (try? PaykitUsdtPaymentService.shared.paymentProtection(identity: identity).inFlight) ?? []
            return bitcoin.union(usdt)
        },
        retainedHardwarePaymentsForRetry: @escaping @Sendable (String) async -> [PaykitPaymentRequest.ID: PendingPaykitPaymentProof] = { identity in
            await PaykitPaymentProofService.shared.retainedHardwarePaymentsForRetry(identity: identity)
        },
        protectedRequestIdsForSubscriptionCancellation: @escaping @Sendable (
            String,
            PaykitSubscription.ID
        ) async throws -> Set<PaykitPaymentRequest.ID> = { identity, subscriptionId in
            let bitcoin = try await PaykitPaymentProofService.shared.protectedRequestIdsForSubscriptionCancellation(
                identity: identity,
                subscriptionId: subscriptionId
            )
            let usdt = try PaykitUsdtPaymentService.shared.paymentProtection(identity: identity).inFlight.filter {
                $0.billingPeriodStartsAt != nil && $0.paymentRequestId == subscriptionId.paymentRequestId &&
                    $0.counterparty == subscriptionId.counterparty
            }
            return bitcoin.union(usdt)
        },
        now: @escaping @Sendable () -> Date = { Date() },
        subscriptionNow: (@Sendable () -> Date)? = nil,
        retryNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        isAvailable: @escaping @MainActor () -> Bool = { PaykitFeatureFlags.isUIEnabled },
        logWarning: @escaping @Sendable (String) -> Void = {
            Logger.warn($0, context: "PaykitPaymentRequest")
        }
    ) {
        let subscriptionNow = subscriptionNow ?? { SubscriptionClock.subscriptionDate(from: now()) }
        self.service = service ?? PaykitPaymentRequestService(now: now, subscriptionNow: subscriptionNow, logWarning: logWarning)
        self.presentationStore = presentationStore
        self.acceptanceStore = acceptanceStore
        self.subscriptionStateStore = subscriptionStateStore
        self.subscriptionNotificationScheduler = subscriptionNotificationScheduler
        self.completedPaymentProofKinds = completedPaymentProofKinds
        self.inFlightPaymentRequestIds = inFlightPaymentRequestIds
        self.retainedHardwarePaymentsForRetry = retainedHardwarePaymentsForRetry
        self.protectedRequestIdsForSubscriptionCancellation = protectedRequestIdsForSubscriptionCancellation
        self.now = now
        self.subscriptionNow = subscriptionNow
        self.retryNow = retryNow
        self.isAvailable = isAvailable
        self.paymentActivity = paymentActivity ?? .shared
        self.scheduleAcceptedRequestDelivery = scheduleAcceptedRequestDelivery ?? {
            await PrivatePaykitService.shared.schedulePrivatePaymentRecovery(for: $0)
        }
        self.logWarning = logWarning
    }

    func activate(identity: String) {
        guard let normalizedIdentity = PubkyPublicKeyFormat.normalized(identity),
              !PubkyPublicKeyFormat.matches(activeIdentity, normalizedIdentity) else { return }
        if activeIdentity != nil {
            clear()
        } else {
            clearEligibleTargets()
        }
        do {
            acceptedRequestIds = try acceptanceStore.load(identity: normalizedIdentity)
        } catch {
            acceptedRequestIds = []
            eligibleTargetsStatus = .failed
            logWarning("Failed to restore locally accepted Paykit payment requests: \(error)")
            return
        }
        do {
            presentedRequestIds = try presentationStore.load(identity: normalizedIdentity)
            persistedPresentedRequestIds = presentedRequestIds
        } catch {
            presentedRequestIds = []
            persistedPresentedRequestIds = []
            logWarning("Failed to restore surfaced Paykit payment requests: \(error)")
        }
        do {
            let subscriptionState = try subscriptionStateStore.load(identity: normalizedIdentity)
            subscriptionAcceptedAt = subscriptionState.acceptedAt
            presentedSubscriptionProposalIds = subscriptionState.presentedProposalIds
            dismissedSubscriptionPaymentIds = subscriptionState.dismissedPaymentIds
            persistedSubscriptionState = subscriptionState
        } catch {
            subscriptionAcceptedAt = [:]
            presentedSubscriptionProposalIds = []
            dismissedSubscriptionPaymentIds = []
            persistedSubscriptionState = PaykitSubscriptionState()
            logWarning("Failed to restore Paykit subscription state: \(error)")
            activeIdentity = nil
            eligibleTargetsStatus = .failed
            return
        }
        activeIdentity = normalizedIdentity
    }

    func updateSavedPublicKeys(_ publicKeys: [String]) {
        let changed = Set(publicKeys.map(Self.eligibilityKey)) != Set(savedPublicKeys.map(Self.eligibilityKey))
        savedPublicKeys = publicKeys
        guard changed else { return }
        eligibilityGeneration += 1
        eligibleTargets.removeAll { target in
            !publicKeys.contains { PubkyPublicKeyFormat.matches($0, target.publicKey) }
        }
    }

    /// Checks the saved contacts once they have loaded, so an empty list read before the load is not taken as final.
    /// Without a profile there are no saved contacts; a profile still signing in cannot be checked yet. When no
    /// contacts load is running, the picker starts one, which also retries a failed load; it waits at most `timeout`
    /// for a load another caller started.
    func refreshEligibleTargets(
        contactsManager: ContactsManager,
        profilePublicKey: String?,
        isProfileSignInPending: Bool = false,
        waitingAtMost timeout: Duration = .seconds(30)
    ) async {
        guard let profilePublicKey else {
            if isProfileSignInPending {
                markEligibleTargetsUnknown()
            } else {
                markNoEligibleTargets()
            }
            return
        }
        if !contactsManager.hasLoaded {
            if eligibleTargetsStatus == .failed {
                eligibleTargetsStatus = .loading
            }
            if contactsManager.isLoading {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { @MainActor in
                        for await isLoading in contactsManager.$isLoading.values where !isLoading {
                            return
                        }
                    }
                    group.addTask { try? await Task.sleep(for: timeout) }
                    await group.next()
                    group.cancelAll()
                }
            } else {
                // Not tied to the picker's task, so closing or reopening the picker does not cancel the load.
                await Task { try? await contactsManager.loadContacts(for: profilePublicKey) }.value
            }
            guard !Task.isCancelled else { return }
            guard contactsManager.hasLoaded else {
                markEligibleTargetsUnknown()
                return
            }
        }
        await refreshEligibleTargets(savedPublicKeys: contactsManager.contacts.map(\.publicKey))
    }

    /// Without a profile no saved contact can receive a request, which is a final answer rather than a failure.
    func markNoEligibleTargets() {
        guard activeIdentity == nil else { return }
        eligibleTargets = []
        eligibleTargetsStatus = .loaded
    }

    /// Saved contacts could not be loaded, so a first load cannot tell whether any of them can receive a request.
    func markEligibleTargetsUnknown() {
        if eligibleTargetsStatus == .loading {
            eligibleTargetsStatus = .failed
        }
    }

    func refreshEligibleTargets(savedPublicKeys: [String]) async {
        updateSavedPublicKeys(savedPublicKeys)
        eligibilityGeneration += 1
        eligibilityRefreshCount += 1
        let generation = eligibilityGeneration
        let refreshNumber = eligibilityRefreshCount
        let currentStateGeneration = stateGeneration
        guard isAvailable(), let activeIdentity else {
            eligibleTargets = []
            if eligibleTargetsStatus == .loading {
                eligibleTargetsStatus = .failed
            }
            return
        }
        // A saved-contacts change drops this result without starting a refresh of its own.
        let retryIfSuperseded = { [self] in
            guard refreshNumber == eligibilityRefreshCount,
                  currentStateGeneration == stateGeneration,
                  eligibleTargetsStatus != .loaded,
                  !Task.isCancelled
            else { return }
            await refreshEligibleTargets(savedPublicKeys: self.savedPublicKeys)
        }
        let statusBeforeRefresh = eligibleTargetsStatus
        if eligibleTargetsStatus != .loaded {
            eligibleTargetsStatus = .loading
        }

        do {
            let discovery = try await service.discoverEligibleTargets(
                savedPublicKeys: savedPublicKeys,
                expectedIdentity: activeIdentity,
                previousTargets: eligibleTargets,
                priority: .bulk
            )
            guard generation == eligibilityGeneration,
                  currentStateGeneration == stateGeneration,
                  Set(savedPublicKeys.map(Self.eligibilityKey)) == Set(self.savedPublicKeys.map(Self.eligibilityKey)),
                  isAvailable(),
                  PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity)
            else {
                await retryIfSuperseded()
                return
            }
            let newerSingleRefreshKeys = Set(singleEligibilityWriteGenerations.filter { $0.value >= generation }.keys)
            let isNewerSingleRefresh: (PaykitPaymentRequestTarget) -> Bool = {
                newerSingleRefreshKeys.contains(Self.eligibilityKey($0.publicKey))
            }
            eligibleTargets = discovery.targets.filter { !isNewerSingleRefresh($0) } + eligibleTargets.filter(isNewerSingleRefresh)
            eligibleTargetsStatus = discovery.isComplete ? .loaded : .failed
            lastFullEligibilityWriteGeneration = generation
            if discovery.isComplete {
                let checkedAt = now()
                for publicKey in savedPublicKeys {
                    let key = Self.eligibilityKey(publicKey)
                    eligibilityCheckDates[key] = discovery.capabilityCheckedPublicKeys.contains(key) ? checkedAt : nil
                }
            }
        } catch is CancellationError {
            if generation == eligibilityGeneration, currentStateGeneration == stateGeneration {
                eligibleTargetsStatus = statusBeforeRefresh
            }
            return
        } catch {
            guard generation == eligibilityGeneration,
                  currentStateGeneration == stateGeneration
            else {
                await retryIfSuperseded()
                return
            }
            if case PaykitPaymentRequestError.operationInProgress = error {
                eligibleTargetsStatus = statusBeforeRefresh == .loading ? .failed : statusBeforeRefresh
                return
            }
            eligibleTargetsStatus = .failed
            eligibleTargets = eligibleTargets.filter { target in
                savedPublicKeys.contains { PubkyPublicKeyFormat.matches($0, target.publicKey) }
            }
            logWarning("Failed to refresh Paykit payment request recipients: \(error)")
        }
    }

    func refreshEligibleTarget(publicKey: String) async -> PaykitPaymentRequestTarget? {
        let generation = eligibilityGeneration
        let currentStateGeneration = stateGeneration
        guard isAvailable(),
              let activeIdentity,
              let savedPublicKey = savedPublicKeys.first(where: { PubkyPublicKeyFormat.matches($0, publicKey) })
        else { return nil }

        do {
            let discovery = try await service.discoverEligibleTargets(
                savedPublicKeys: [savedPublicKey],
                expectedIdentity: activeIdentity
            )
            guard currentStateGeneration == stateGeneration,
                  isAvailable(),
                  PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity),
                  savedPublicKeys.contains(where: { PubkyPublicKeyFormat.matches($0, publicKey) })
            else { return nil }
            guard discovery.isComplete,
                  lastFullEligibilityWriteGeneration <= generation
            else { return eligibleTarget(publicKey: publicKey) }
            singleEligibilityWriteGenerations[Self.eligibilityKey(publicKey)] = generation
            let key = Self.eligibilityKey(publicKey)
            eligibilityCheckDates[key] = discovery.capabilityCheckedPublicKeys.contains(key) ? now() : nil
            var targets = eligibleTargets.filter { !PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }
            if let target = discovery.targets.first {
                targets.append(target)
            }
            eligibleTargets = targets
        } catch is CancellationError {
            return nil
        } catch {
            logWarning("Failed to refresh Paykit payment request recipient: \(error)")
        }
        return eligibleTarget(publicKey: publicKey)
    }

    func eligibleTarget(publicKey: String) -> PaykitPaymentRequestTarget? {
        eligibleTargets.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }
    }

    private static func eligibilityKey(_ publicKey: String) -> String {
        PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
    }

    @discardableResult
    func startEligibleTargetRefresh(publicKey: String) -> Task<PaykitPaymentRequestTarget?, Never> {
        let key = Self.eligibilityKey(publicKey)
        if let task = eligibleTargetRefreshTasks[key] {
            return task
        }
        let task = Task { [weak self] () -> PaykitPaymentRequestTarget? in
            guard let self else { return nil }
            defer { eligibleTargetRefreshTasks[key] = nil }
            return await refreshEligibleTarget(publicKey: publicKey)
        }
        eligibleTargetRefreshTasks[key] = task
        return task
    }

    /// Returns the known target at once, otherwise waits at most `timeout` for a refresh without blocking on a slow SDK call.
    /// A contact checked in the last 30 seconds is not looked up again, and a lookup that outlives the timeout is cancelled.
    func eligibleTarget(publicKey: String, waitingAtMost timeout: Duration) async -> PaykitPaymentRequestTarget? {
        if let target = eligibleTarget(publicKey: publicKey) {
            return target
        }
        let key = Self.eligibilityKey(publicKey)
        if eligibleTargetRefreshTasks[key] == nil,
           let checkedAt = eligibilityCheckDates[key],
           now().timeIntervalSince(checkedAt) < Self.recentEligibilityCheckInterval
        {
            return nil
        }

        let refresh = startEligibleTargetRefresh(publicKey: publicKey)
        let (stream, continuation) = AsyncStream<PaykitPaymentRequestTarget?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let refreshWaiter = Task {
            await continuation.yield(refresh.value)
        }
        let timeoutWaiter = Task {
            try? await Task.sleep(for: timeout)
            continuation.yield(nil)
        }
        defer {
            refreshWaiter.cancel()
            timeoutWaiter.cancel()
            continuation.finish()
        }
        for await target in stream {
            if target == nil {
                refresh.cancel()
            }
            return target ?? eligibleTarget(publicKey: publicKey)
        }
        refresh.cancel()
        return nil
    }

    func clearEligibleTargets() {
        eligibilityGeneration += 1
        eligibilityRefreshCount += 1
        singleEligibilityWriteGenerations = [:]
        eligibilityCheckDates = [:]
        savedPublicKeys = []
        eligibleTargets = []
        eligibleTargetsStatus = .loading
    }

    func propose(_ draft: PaykitPaymentRequestDraft, to target: PaykitPaymentRequestTarget) async throws -> PaykitPaymentRequest {
        guard draft.amount.atomic > 0,
              isAvailable(),
              let activeIdentity,
              eligibleTargets.contains(target)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        guard !isCreatingRequest else {
            throw PaykitPaymentRequestError.operationInProgress
        }

        let actionGeneration = stateGeneration
        let savedPublicKeysSnapshot = savedPublicKeys
        isCreatingRequest = true
        let review = paymentActivity.beginReview()
        defer {
            paymentActivity.endReview(review)
            if actionGeneration == stateGeneration {
                isCreatingRequest = false
            }
        }
        let request = try await service.propose(
            draft,
            to: target,
            savedPublicKeys: savedPublicKeysSnapshot,
            expectedIdentity: activeIdentity
        )
        if actionGeneration == stateGeneration,
           isAvailable(),
           PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity),
           Set(savedPublicKeysSnapshot.map(Self.eligibilityKey)) == Set(savedPublicKeys.map(Self.eligibilityKey))
        {
            invalidateRefresh()
            historyRequests.removeAll { $0.id == request.id }
            historyRequests.insert(request, at: 0)
            discardExpiredRequests()
        }
        return request
    }

    func proposeSubscription(
        _ draft: PaykitSubscriptionDraft,
        to target: PaykitPaymentRequestTarget
    ) async throws -> PaykitSubscription {
        guard draft.amount.atomic > 0,
              isAvailable(),
              let activeIdentity,
              eligibleTargets.contains(target)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        guard !isCreatingRequest else {
            throw PaykitPaymentRequestError.operationInProgress
        }

        let actionGeneration = stateGeneration
        let savedPublicKeysSnapshot = savedPublicKeys
        isCreatingRequest = true
        defer {
            if actionGeneration == stateGeneration {
                isCreatingRequest = false
            }
        }
        let subscription = try await service.proposeSubscription(
            draft,
            to: target,
            savedPublicKeys: savedPublicKeysSnapshot,
            expectedIdentity: activeIdentity,
            validateBeforeProposing: {
                guard actionGeneration == self.stateGeneration,
                      self.isAvailable(),
                      PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity),
                      self.savedPublicKeys.contains(where: { PubkyPublicKeyFormat.matches($0, target.publicKey) })
                else {
                    throw PaykitPaymentRequestError.requestUnavailable
                }
            }
        )
        if actionGeneration == stateGeneration,
           isAvailable(),
           PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity)
        {
            invalidateRefresh()
            subscriptions.removeAll { $0.id == subscription.id }
            subscriptions.append(subscription)
            discardExpiredRequests()
        }
        return subscription
    }

    @discardableResult
    func refresh(
        mode: PaykitPaymentRequestRefreshMode = .full,
        forceFresh: Bool = false,
        messagePriority: PaykitSdkOperationLock.Priority = .background,
        refreshPriority: PaykitSdkOperationLock.Priority? = nil,
        canRefresh: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        await refresh(
            excludingProtectedRequestId: nil,
            mode: mode,
            forceFresh: forceFresh,
            messagePriority: refreshPriority ?? (forceFresh ? .ordered : messagePriority),
            combineReceiveObservation: !forceFresh,
            canRefresh: canRefresh
        )
    }

    /// Applies a changed subscription clock offset: waits for a refresh already reading the old clock, then refreshes again.
    func refreshAfterSubscriptionClockChange() async {
        await refresh(forceFresh: true)
    }

    func synchronizeSubscriptionNotifications(enabled: Bool) async {
        guard let activeIdentity else { return }
        await subscriptionNotificationScheduler.synchronize(
            subscriptions,
            acceptedAt: subscriptionAcceptedAt,
            pendingRequestIds: Set(pendingRequests.map(\.id)),
            payerIdentity: activeIdentity,
            notificationsEnabled: enabled,
            now: subscriptionNow(),
            clockOffset: subscriptionClockOffset
        )
    }

    @discardableResult
    private func refresh(
        excludingProtectedRequestId: PaykitPaymentRequest.ID?,
        mode: PaykitPaymentRequestRefreshMode = .full,
        forceFresh: Bool = false,
        messagePriority: PaykitSdkOperationLock.Priority = .ordered,
        combineReceiveObservation: Bool = false,
        canRefresh: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard canRefresh() else { return false }
        if let refreshTask {
            let generation = stateGeneration
            let refreshed = await refreshTask.task.value
            guard generation == stateGeneration, !Task.isCancelled, canRefresh() else { return false }
            if forceFresh || mode > refreshTask.mode {
                return await refresh(
                    excludingProtectedRequestId: excludingProtectedRequestId, mode: mode,
                    messagePriority: messagePriority, combineReceiveObservation: combineReceiveObservation, canRefresh: canRefresh
                )
            }
            return refreshed
        }

        refreshGeneration += 1
        let generation = refreshGeneration
        let task = Task { [weak self] in
            guard let self else { return false }
            defer {
                if generation == refreshGeneration {
                    refreshTask = nil
                }
            }
            guard canRefresh() else { return false }
            let refreshed = await performRefresh(
                generation: generation,
                excludingProtectedRequestId: excludingProtectedRequestId,
                mode: mode,
                messagePriority: messagePriority,
                combineReceiveObservation: combineReceiveObservation
            )
            guard generation == refreshGeneration else { return false }
            return refreshed
        }
        refreshTask = (mode, task)
        let refreshed = await task.value
        return refreshed && !Task.isCancelled
    }

    func ensurePaymentAllowed(_ request: PaykitPaymentRequest) async throws {
        let generation = stateGeneration
        do {
            guard !request.isPaymentDeadlineExpired(at: now()) else {
                throw PaykitPaymentRequestError.requestExpired
            }
            guard let identity = activeIdentity, isApprovedForPayment(request),
                  request.billingPeriod == nil || !isProcessingSubscription
            else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            try await service.ensurePaymentAllowed(request)
            guard generation == stateGeneration,
                  PubkyPublicKeyFormat.matches(activeIdentity, identity),
                  isApprovedForPayment(request), request.billingPeriod == nil || !isProcessingSubscription
            else { throw PaykitPaymentRequestError.requestUnavailable }
        } catch {
            if error as? PaykitPaymentRequestError == .requestUnavailable || error as? PaykitPaymentRequestError == .requestExpired {
                approvedPaymentRequestIds.remove(request.id)
            }
            throw error
        }
    }

    /// Re-reads the locally accepted request ids after another component saved one, such as the allowance executor.
    /// Returns whether the set changed, so the caller refreshes before presenting.
    @discardableResult
    func reloadAcceptedRequestIds() -> Bool {
        guard let identity = activeIdentity, let ids = try? acceptanceStore.load(identity: identity), ids != acceptedRequestIds else {
            return false
        }
        acceptedRequestIds = ids
        return true
    }

    func ensureOnchainRecoveryAllowed(
        _ attempt: OnchainSendAttempt, isClosed: Bool = false, restoreStartedProof: Bool = true, proofService: PaykitPaymentProofService
    ) async throws -> (request: PaykitPaymentRequest, paymentDeadline: PaykitPreciseInstant?) {
        let generation = stateGeneration
        guard let identity = activeIdentity,
              PubkyPublicKeyFormat.matches(identity, attempt.recoveryContext?.paymentIdentity)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        // Durable original-payment authorization replaces only the lost process-local approval.
        let authorization = isClosed
            ? try await proofService.authorizeClosedOnchainPayment(attempt)
            : try await proofService.authorizeOnchainRecovery(attempt, restoreStartedProof: restoreStartedProof)
        let request = authorization.request
        try await service.ensurePaymentAllowed(request)
        guard generation == stateGeneration, PubkyPublicKeyFormat.matches(activeIdentity, identity),
              !request.isPaymentDeadlineExpired(at: now())
        else { throw PaykitPaymentRequestError.requestUnavailable }
        try await proofService.requireRecoveryPayer(identity)
        try PaykitPaymentRequest.checkPaymentDeadline(authorization.paymentDeadline, at: now())
        return authorization
    }

    func prepareForPayment(
        _ request: PaykitPaymentRequest,
        consumePrivatePaymentList: (() async throws -> Void)? = nil
    ) async throws {
        guard let identity = activeIdentity else { throw PaykitPaymentRequestError.requestUnavailable }
        let actionGeneration = stateGeneration
        do {
            if isApprovedForPayment(request) {
                try await ensurePaymentAllowed(request)
                return
            }
            try await perform(
                request,
                resultingState: .accepted,
                markApprovedForPayment: true,
                preservePending: !request.requiresAcceptance,
                failureRefreshMode: .stored
            ) {
                guard $0.billingPeriod != nil || $0.requiresAcceptance || acceptedRequestIds.contains($0.id) else {
                    throw PaykitPaymentRequestError.requestUnavailable
                }
                // Acceptance checks the peer and claims ownership atomically; preflight earlier only before consumption or a retry.
                if consumePrivatePaymentList != nil || !$0.requiresAcceptance {
                    try await service.ensurePaymentAllowed($0)
                    try await service.claimForPayment($0)
                }
                guard !$0.isExpired(at: now()) else { throw PaykitPaymentRequestError.requestExpired }
                try await consumePrivatePaymentList?()
                if $0.requiresAcceptance {
                    guard actionGeneration == stateGeneration, PubkyPublicKeyFormat.matches(activeIdentity, identity) else {
                        throw PaykitPaymentRequestError.requestUnavailable
                    }
                    var ids = try acceptanceStore.load(identity: identity)
                    let alreadySaved = ids.contains($0.id)
                    ids.insert($0.id)
                    try acceptanceStore.save(ids, identity: identity)
                    acceptedRequestIds = ids
                    do {
                        try await service.accept($0)
                        deferAcceptedRequestDelivery(counterparty: $0.counterparty, identity: identity, generation: actionGeneration)
                    } catch {
                        // An interrupted response may follow a committed acceptance. Keep its local owner for reconciliation.
                        switch error {
                        case is CancellationError, PaykitError.Transport, PaykitError.Storage,
                             PaykitError.Identity, PaykitError.ConcurrentUpdate, PaykitError.SharedStateBusy:
                            break
                        default:
                            if !alreadySaved, actionGeneration == stateGeneration, PubkyPublicKeyFormat.matches(activeIdentity, identity) {
                                let remaining = try acceptanceStore.load(identity: identity).subtracting([$0.id])
                                try acceptanceStore.save(remaining, identity: identity)
                                acceptedRequestIds = remaining
                            }
                        }
                        throw error
                    }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            deferPresentation(request)
            throw error
        }
    }

    func reject(_ request: PaykitPaymentRequest) async throws {
        guard requestedPresentationId != request.id else {
            throw PaykitPaymentRequestError.operationInProgress
        }
        try await perform(request, resultingState: .rejected) {
            try await service.reject($0)
        }
    }

    private func deferAcceptedRequestDelivery(counterparty: String, identity: String, generation: Int) {
        paymentActivity.runWhenIdle(.acceptance(identity: identity, counterparty: counterparty)) { [weak self] in
            guard let self,
                  generation == stateGeneration,
                  PubkyPublicKeyFormat.matches(activeIdentity, identity)
            else { return }
            await scheduleAcceptedRequestDelivery(counterparty)
        }
    }

    private static let declinedLifecycleStates: [Paykit.PaymentRequestLifecycleState] = [.rejected, .canceled]
    private static let endedLifecycleStates = declinedLifecycleStates + [.proofSubmitted, .proposalExpired]

    /// Requests the user declined stay marked as presented while the SDK still lists them, so one never pops up again
    /// if a later read reports it as proposed.
    private var declinedRequestIds: Set<PaykitPaymentRequest.ID> {
        Set(historyRequests.filter {
            $0.direction == .incoming && Self.declinedLifecycleStates.contains($0.lifecycleState)
        }.map(\.id))
    }

    func canDismiss(_ request: PaykitPaymentRequest) -> Bool {
        retainedHardwareRetries[request.id] == nil
    }

    func dismiss(_ request: PaykitPaymentRequest) async throws {
        guard canDismiss(request) else { throw PaykitPaymentRequestError.operationInProgress }
        guard let identity = activeIdentity else { throw PaykitPaymentRequestError.requestUnavailable }
        let generation = stateGeneration
        let inFlightIds = await inFlightPaymentRequestIds(identity)
        guard generation == stateGeneration, PubkyPublicKeyFormat.matches(activeIdentity, identity) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        guard !inFlightIds.contains(request.id), canDismiss(request) else {
            throw PaykitPaymentRequestError.operationInProgress
        }
        if request.billingPeriod != nil {
            guard dismissSubscriptionPayment(request) else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            await synchronizeSubscriptionNotifications(enabled: SettingsViewModel.shared.enableNotifications)
            clearNotificationTarget(matching: request)
            return
        }

        if request.requiresAcceptance {
            try await reject(request)
            return
        }

        guard request.lifecycleState == .accepted else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        try await perform(request, resultingState: .canceled) {
            try await service.cancel($0)
        }
        clearNotificationTarget(matching: request)
    }

    private func clearNotificationTarget(matching request: PaykitPaymentRequest) {
        if let identity = activeIdentity, let target = PaykitSubscriptionNotificationTargetStore.load(),
           target.matches(identity: identity), target.matches(request)
        {
            PaykitSubscriptionNotificationTargetStore.clear()
        }
    }

    func requestSubscriptionPresentation(_ subscription: PaykitSubscription) {
        guard subscriptions.contains(where: { $0.id == subscription.id }),
              subscription.isPayer,
              subscription.isProposalVisible(at: subscriptionNow()),
              !isProcessingSubscription
        else { return }
        requestedSubscriptionProposalId = subscription.id
    }

    func subscriptionProposalForPresentation() -> PaykitSubscription? {
        let date = subscriptionNow()
        if let requestedSubscriptionProposalId {
            return subscriptions.first {
                $0.id == requestedSubscriptionProposalId && $0.isPayer && $0.isProposalVisible(at: date)
            }
        }
        return subscriptions.first {
            $0.isPayer && $0.isProposalVisible(at: date) && !presentedSubscriptionProposalIds.contains($0.id)
        }
    }

    func markSubscriptionProposalPresented(_ subscription: PaykitSubscription) {
        presentedSubscriptionProposalIds.insert(subscription.id)
        if requestedSubscriptionProposalId == subscription.id {
            requestedSubscriptionProposalId = nil
        }
        persistSubscriptionState()
    }

    @discardableResult
    func dismissSubscriptionPayment(_ request: PaykitPaymentRequest) -> Bool {
        guard request.billingPeriod != nil, canDismiss(request),
              pendingRequests.contains(where: { $0.id == request.id })
        else { return false }

        dismissedSubscriptionPaymentIds.insert(request.id)
        guard persistSubscriptionState() else {
            dismissedSubscriptionPaymentIds.remove(request.id)
            return false
        }
        pendingRequests.removeAll { $0.id == request.id }
        presentedRequestIds.remove(request.id)
        presentationRetryAttempts.removeValue(forKey: request.id)
        presentationRetryDeadlines.removeValue(forKey: request.id)
        if requestedPresentationId == request.id {
            presentationGeneration += 1
            requestedPresentationId = nil
        }
        persistPresentedRequestIds()
        schedulePresentationRetry()
        return true
    }

    @discardableResult
    func accept(_ subscription: PaykitSubscription) async throws -> PaykitPaymentRequest? {
        guard !isProcessingSubscription else { throw PaykitPaymentRequestError.operationInProgress }
        guard let current = subscriptions.first(where: { $0.id == subscription.id }),
              current == subscription,
              current.isPayer,
              current.isProposalActionable(at: subscriptionNow()),
              let activeIdentity
        else { throw PaykitPaymentRequestError.requestUnavailable }

        let actionGeneration = stateGeneration
        isProcessingSubscription = true
        defer {
            if actionGeneration == stateGeneration {
                isProcessingSubscription = false
            }
        }
        let acceptedSubscription = try await service.accept(current)
        let acceptanceInstant = PaykitPreciseInstant(date: now())
        guard actionGeneration == stateGeneration,
              PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity)
        else { return nil }
        deferAcceptedRequestDelivery(counterparty: current.counterparty, identity: activeIdentity, generation: actionGeneration)
        subscriptionAcceptedAt[current.id] = acceptanceInstant
        presentedSubscriptionProposalIds.insert(current.id)
        requestedSubscriptionProposalId = nil
        persistSubscriptionState(identity: activeIdentity)
        await applyCommittedSubscription(acceptedSubscription, at: subscriptionNow())
        invalidateRefresh()
        await refresh(mode: .stored, forceFresh: true)
        return pendingRequests
            .filter { $0.belongs(to: current) }
            .min { ($0.billingPeriod?.startsAt ?? .distantFuture) < ($1.billingPeriod?.startsAt ?? .distantFuture) }
    }

    func cancel(_ subscription: PaykitSubscription) async throws {
        guard !isProcessingSubscription else { throw PaykitPaymentRequestError.operationInProgress }
        guard let current = subscriptions.first(where: { $0.id == subscription.id }),
              current.canCancel(at: subscriptionNow()),
              let activeIdentity
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }

        let actionGeneration = stateGeneration
        isProcessingSubscription = true
        defer {
            if actionGeneration == stateGeneration {
                isProcessingSubscription = false
            }
        }

        if current.isPayer {
            let protectedRequestIds = try await protectedRequestIdsForSubscriptionCancellation(activeIdentity, current.id)
            guard actionGeneration == stateGeneration,
                  PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity)
            else { return }
            guard protectedRequestIds.isEmpty else {
                throw PaykitPaymentRequestError.operationInProgress
            }
        }

        let canceledSubscription = try await service.cancel(current)
        guard actionGeneration == stateGeneration,
              PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity)
        else { return }
        await applyCommittedSubscription(canceledSubscription, at: subscriptionNow())
        invalidateRefresh()
        await refresh(forceFresh: true)
    }

    @discardableResult
    func requestPresentation(_ request: PaykitPaymentRequest) -> Bool {
        discardExpiredRequests(openedRequestId: request.id)
        guard pendingRequests.contains(where: { $0.id == request.id }),
              !processingRequestIds.contains(request.id),
              requestedPresentationId == nil
        else { return false }
        presentationGeneration += 1
        dismissedPreparingRequestIds.remove(request.id)
        presentationRetryAttempts.removeValue(forKey: request.id)
        presentationRetryDeadlines.removeValue(forKey: request.id)
        requestedPresentationId = request.id
        clearNotificationTarget(matching: request)
        schedulePresentationRetry()
        return true
    }

    /// Ends a requested presentation the allowance flow owns, so it does not hold every other Paykit sheet back.
    func releaseRequestedPresentation(_ request: PaykitPaymentRequest) {
        guard requestedPresentationId == request.id else { return }
        requestedPresentationId = nil
        presentationRetryAttempts.removeValue(forKey: request.id)
        presentationRetryDeadlines.removeValue(forKey: request.id)
        presentationGeneration += 1
    }

    func dismissPreparingRequest(_ request: PaykitPaymentRequest) {
        guard pendingRequests.contains(where: { $0.id == request.id }),
              requestedPresentationId == nil || requestedPresentationId == request.id,
              !presentedRequestIds.contains(request.id) || requestedPresentationId == request.id
        else { return }
        dismissedPreparingRequestIds.insert(request.id)
        clearNotificationTarget(matching: request)
        presentationGeneration += 1
        if requestedPresentationId == request.id {
            requestedPresentationId = nil
        }
        presentationRetryAttempts.removeValue(forKey: request.id)
        presentationRetryDeadlines.removeValue(forKey: request.id)
        schedulePresentationRetry()
    }

    func clear() {
        stateGeneration += 1
        let clearedStateGeneration = stateGeneration
        presentationGeneration += 1
        invalidateRefresh()
        eligibilityGeneration += 1
        eligibilityRefreshCount += 1
        singleEligibilityWriteGenerations = [:]
        eligibilityCheckDates = [:]
        expirationTask?.cancel()
        expirationTask = nil
        presentationRetryTask?.cancel()
        presentationRetryTask = nil
        pendingRequests = []
        retainedHardwareRetries = [:]
        historyRequests = []
        endedRequestIds = []
        subscriptions = []
        receivedPaymentContacts = PaykitReceivedPaymentContacts()
        eligibleTargets = []
        eligibleTargetsStatus = .loading
        processingRequestIds = []
        approvedPaymentRequestIds = []
        acceptedRequestIds = []
        activeIdentity = nil
        savedPublicKeys = []
        presentedRequestIds = []
        persistedPresentedRequestIds = []
        dismissedPreparingRequestIds = []
        presentationRetryAttempts = [:]
        presentationRetryDeadlines = [:]
        automaticPresentationDiagnosticReasons = [:]
        expiredRequestedPresentations = []
        reportedSilentExpirationIds = []
        silentlyExpiredRequests = []
        unavailableRequestedPresentations = []
        requestedPresentationId = nil
        requestedSubscriptionProposalId = nil
        isCreatingRequest = false
        isProcessingSubscription = false
        subscriptionAcceptedAt = [:]
        presentedSubscriptionProposalIds = []
        dismissedSubscriptionPaymentIds = []
        persistedSubscriptionState = PaykitSubscriptionState()
        Task { @MainActor [weak self] in
            guard let self,
                  stateGeneration == clearedStateGeneration,
                  activeIdentity == nil
            else { return }
            await subscriptionNotificationScheduler.cancel()
        }
    }

    func requestsForPresentation() -> [PaykitPaymentRequest] {
        let date = retryNow()
        if let requestedPresentationId {
            guard !processingRequestIds.contains(requestedPresentationId),
                  let requestedRequest = pendingRequests.first(where: { $0.id == requestedPresentationId }),
                  presentationRetryAttempts[requestedPresentationId, default: 0] <= Self.presentationRetryDelays.count,
                  presentationRetryDeadlines[requestedPresentationId].map({ $0 <= date }) ?? true
            else { return [] }
            return [requestedRequest]
        }

        return pendingRequests.filter {
            retainedHardwareRetries[$0.id] == nil &&
                !presentedRequestIds.contains($0.id) &&
                !dismissedPreparingRequestIds.contains($0.id) &&
                !processingRequestIds.contains($0.id) &&
                (presentationRetryDeadlines[$0.id].map { $0 <= date } ?? true)
        }
    }

    @discardableResult
    func presentRequests(_ operation: ([PaykitPaymentRequest]) async -> Void) async -> Bool {
        guard !isPresentingRequests else { return false }
        let requests = requestsForPresentation()
        guard !requests.isEmpty else { return false }

        isPresentingRequests = true
        activePresentationGeneration = presentationGeneration
        defer {
            isPresentingRequests = false
            activePresentationGeneration = nil
        }
        await operation(requests)
        return true
    }

    func isCurrentPresentation(_ request: PaykitPaymentRequest) -> Bool {
        guard isPresentingRequests,
              activePresentationGeneration == presentationGeneration,
              pendingRequests.contains(where: { $0.id == request.id }),
              !processingRequestIds.contains(request.id)
        else { return false }

        return requestedPresentationId.map { $0 == request.id } ?? true
    }

    func isWaitingForPresentationRetry(_ request: PaykitPaymentRequest) -> Bool {
        pendingRequests.contains(where: { $0.id == request.id }) &&
            !processingRequestIds.contains(request.id) &&
            !dismissedPreparingRequestIds.contains(request.id) &&
            presentationRetryDeadlines[request.id] != nil &&
            (requestedPresentationId.map { $0 == request.id } ?? !presentedRequestIds.contains(request.id))
    }

    func isApprovedForPayment(_ request: PaykitPaymentRequest) -> Bool {
        let date = now()
        guard approvedPaymentRequestIds.contains(request.id), !request.isPaymentDeadlineExpired(at: date) else { return false }
        guard let billingPeriod = request.billingPeriod else {
            return historyRequests.contains {
                $0.id == request.id && $0.direction == .incoming && $0.lifecycleState == .accepted && !$0.isPaymentDeadlineExpired(at: date)
            }
        }
        return subscriptions.contains {
            request.belongs(to: $0) && $0.lifecycleState == .activeRecurring && !$0.paidPeriods.contains(billingPeriod)
        }
    }

    func finishPayment(_ request: PaykitPaymentRequest) async {
        approvedPaymentRequestIds.remove(request.id)
        guard request.billingPeriod == nil,
              acceptedRequestIds.contains(request.id),
              let activeIdentity,
              let acceptedRequest = historyRequests.first(where: {
                  $0.id == request.id && $0.direction == .incoming && $0.lifecycleState == .accepted
              })
        else { return }

        let actionGeneration = stateGeneration
        async let completed = completedPaymentProofKinds(activeIdentity)
        async let inFlight = inFlightPaymentRequestIds(activeIdentity)
        let (completedProofKinds, inFlightRequestIds) = await (completed, inFlight)
        let protectedRequestIds = Set(completedProofKinds.keys).union(inFlightRequestIds)
        guard !protectedRequestIds.contains(request.id) else { return }

        // The accepted history entry may be one `perform` wrote locally, so it cannot tell an unpaid request
        // from one whose proof was already submitted and deleted. The SDK record is read after the proofs:
        // a proof is only deleted once the SDK has moved the record past `.accepted`.
        let sdkLifecycleState: Paykit.PaymentRequestLifecycleState?
        do {
            sdkLifecycleState = try await service.lifecycleState(of: acceptedRequest)
        } catch {
            logWarning("Failed to confirm Paykit payment request is unpaid: \(error)")
            return
        }
        guard sdkLifecycleState == .accepted,
              actionGeneration == stateGeneration,
              !acceptedRequest.isPaymentDeadlineExpired(at: now()),
              !pendingRequests.contains(where: { $0.id == request.id })
        else { return }

        pendingRequests.append(acceptedRequest)
        pendingRequests.sort { ($0.createdAt ?? .distantFuture) < ($1.createdAt ?? .distantFuture) }
    }

    func paymentRequestForRetry(_ id: PaykitPaymentRequest.ID) async -> PaykitPaymentRequest? {
        approvedPaymentRequestIds.remove(id)
        let pendingRequest = pendingRequests.first(where: { $0.id == id })
        if let pendingRequest, pendingRequest.billingPeriod != nil {
            return pendingRequest
        }
        guard let request = pendingRequest ?? historyRequests.first(where: {
            $0.id == id && $0.direction == .incoming && $0.lifecycleState == .accepted
        }) else { return nil }

        // A pending entry can outlive its payment until the next refresh, so a one-time request is only
        // retried while the SDK still has it unpaid.
        let actionGeneration = stateGeneration
        let sdkLifecycleState: Paykit.PaymentRequestLifecycleState?
        do {
            sdkLifecycleState = try await service.lifecycleState(of: request)
        } catch {
            logWarning("Failed to confirm Paykit payment request is unpaid: \(error)")
            return nil
        }
        let payableStates: [Paykit.PaymentRequestLifecycleState] = pendingRequest == nil ? [.accepted] : [.proposed, .accepted]
        guard let sdkLifecycleState,
              payableStates.contains(sdkLifecycleState),
              sdkLifecycleState != .accepted || acceptedRequestIds.contains(id),
              actionGeneration == stateGeneration,
              !request.isPaymentDeadlineExpired(at: now())
        else { return nil }
        if let pendingRequest = pendingRequests.first(where: { $0.id == id }) {
            return pendingRequest
        }

        pendingRequests.append(request)
        return request
    }

    func consumeExpiredRequestedPresentation() -> PaykitPaymentRequest? {
        guard !expiredRequestedPresentations.isEmpty else { return nil }
        return expiredRequestedPresentations.removeFirst()
    }

    func consumeUnavailableRequestedPresentation() -> PaykitPaymentRequest? {
        guard !unavailableRequestedPresentations.isEmpty else { return nil }
        return unavailableRequestedPresentations.removeFirst()
    }

    func reconcileExpiredRequests() {
        discardExpiredRequests()
    }

    @discardableResult
    func deferPresentation(_ request: PaykitPaymentRequest) -> PaykitPaymentRequestPresentationDeferral {
        let wasRequestedPresentation = requestedPresentationId == request.id
        let presentationDate = now()
        let requestExpired = request.isExpired(at: presentationDate)
        discardExpiredRequests(
            at: presentationDate,
            handledRequestedExpirationId: requestExpired && wasRequestedPresentation ? request.id : nil
        )
        if requestExpired {
            return .requestExpired(wasRequested: wasRequestedPresentation)
        }
        guard pendingRequests.contains(where: { $0.id == request.id }) else {
            return wasRequestedPresentation ? .requestedPresentationEnded : .ignored
        }

        let isRequestedPresentation = requestedPresentationId == request.id
        presentationGeneration += 1
        if !isRequestedPresentation {
            presentedRequestIds.remove(request.id)
        }
        let attempt = presentationRetryAttempts[request.id, default: 0]
        let delay: TimeInterval
        if attempt < Self.presentationRetryDelays.count {
            presentationRetryAttempts[request.id] = attempt + 1
            delay = Self.presentationRetryDelays[attempt]
        } else if isRequestedPresentation {
            presentationRetryDeadlines.removeValue(forKey: request.id)
            requestedPresentationId = nil
            presentedRequestIds.insert(request.id)
            persistPresentedRequestIds()
            logWarning("Stopped retrying requested incoming Paykit payment request after \(attempt + 1) presentation attempts")
            schedulePresentationRetry()
            return .requestedPresentationEnded
        } else {
            delay = Self.automaticPresentationRetryDelay
        }
        presentationRetryDeadlines[request.id] = retryNow().advanced(by: .seconds(delay))
        schedulePresentationRetry()
        return .retryScheduled
    }

    func deferPresentation(
        _ request: PaykitPaymentRequest,
        diagnosticReason: IncomingPaykitPaymentRequestFailureReason
    ) -> (deferral: PaykitPaymentRequestPresentationDeferral, shouldLogDiagnostic: Bool) {
        let wasRequestedPresentation = requestedPresentationId == request.id
        let deferral = deferPresentation(request)
        guard !wasRequestedPresentation, deferral == .retryScheduled else {
            return (deferral, false)
        }

        let shouldLogDiagnostic = automaticPresentationDiagnosticReasons[request.id, default: []]
            .insert(diagnosticReason).inserted
        return (deferral, shouldLogDiagnostic)
    }

    func markPresentedIfPending(_ request: PaykitPaymentRequest) -> Bool {
        discardExpiredRequests()
        guard pendingRequests.contains(where: { $0.id == request.id }) else { return false }
        presentedRequestIds.insert(request.id)
        if requestedPresentationId == request.id {
            presentationGeneration += 1
            requestedPresentationId = nil
        }
        presentationRetryAttempts.removeValue(forKey: request.id)
        presentationRetryDeadlines.removeValue(forKey: request.id)
        automaticPresentationDiagnosticReasons.removeValue(forKey: request.id)
        schedulePresentationRetry()
        persistPresentedRequestIds()
        return true
    }

    func handleUnavailablePaymentRoute(_ request: PaykitPaymentRequest, paymentRejected: Bool) {
        if paymentRejected {
            _ = markPresentedIfPending(request)
        } else {
            deferPresentation(request)
        }
    }

    private func performRefresh(
        generation: Int,
        excludingProtectedRequestId: PaykitPaymentRequest.ID?,
        mode: PaykitPaymentRequestRefreshMode,
        messagePriority: PaykitSdkOperationLock.Priority,
        combineReceiveObservation: Bool
    ) async -> Bool {
        do {
            guard let activeIdentity else { return false }
            let snapshot = try await service.synchronize(
                mode: mode, priority: messagePriority, messagePriority: messagePriority, expectedIdentity: activeIdentity,
                combineReceiveObservation: combineReceiveObservation
            )
            guard generation == refreshGeneration, PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity) else { return false }
            async let completedProofKinds = completedPaymentProofKinds(activeIdentity)
            async let inFlightRequestIds = inFlightPaymentRequestIds(activeIdentity)
            let (locallyCompletedProofKinds, locallyInFlightRequestIds) = await (completedProofKinds, inFlightRequestIds)
            let retainedRetries = await retainedHardwarePaymentsForRetry(activeIdentity)
            let locallyCompletedRequestIds = Set(locallyCompletedProofKinds.keys)
            guard generation == refreshGeneration,
                  PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity)
            else { return false }
            pruneAcceptedRequestIds(snapshot.history, identity: activeIdentity)
            let refreshDate = now()
            let subscriptionDate = subscriptionNow()
            let handledRequestedExpirationId = recordRequestedPresentationExpiration(at: refreshDate)
            // The snapshot already dropped expired proposals; skip ones it still keeps, or the timer reports them again.
            recordSilentExpirations(
                at: refreshDate,
                excluding: [handledRequestedExpirationId, excludingProtectedRequestId].compactMap { $0 }
                    + snapshot.incoming.map(\.id)
            )
            let previousPending = pendingRequests
            receivedPaymentContacts = snapshot.receivedPaymentContacts
            let satisfiedUsdtProofs = (try? PaykitUsdtPaymentService.shared.satisfiedProofs(identity: activeIdentity)) ?? [:]
            subscriptions = snapshot.subscriptions.map {
                $0.withVerifiedUsdtPayments(satisfiedUsdtProofs).withExpiredLifecycle(at: subscriptionDate)
            }
            let visibleProposalIds = Set(subscriptions.filter {
                $0.isPayer && $0.isProposalVisible(at: subscriptionDate)
            }.map(\.id))
            presentedSubscriptionProposalIds.formIntersection(visibleProposalIds)
            for subscription in subscriptions
                where subscription.isPayer &&
                subscription.wasAccepted &&
                subscriptionAcceptedAt[subscription.id] == nil
            {
                subscriptionAcceptedAt[subscription.id] = subscription.paidPeriods
                    .compactMap { PaykitPreciseInstant(timestamp: $0.sdkValue.startsAt) }
                    .min() ?? PaykitPreciseInstant(date: subscription.createdAt ?? refreshDate)
            }
            let recurringRequestsBySubscription = subscriptions.filter(\.isPayer).map { subscription in
                let requests: [PaykitPaymentRequest] = if let acceptedAt = subscriptionAcceptedAt[subscription.id] {
                    subscription.requests(through: subscriptionDate, acceptedAt: acceptedAt)
                } else {
                    []
                }
                return (subscription, requests)
            }
            let retainedRetryRequests = snapshot.incoming + snapshot.history + recurringRequestsBySubscription
                .filter { $0.0.lifecycleState == .activeRecurring }
                .flatMap { $0.1.filter { $0.lifecycleState == .activeRecurring } }
            retainedHardwareRetries = retainedRetries.filter { id, proof in
                guard id == proof.requestId, !locallyCompletedRequestIds.contains(id),
                      PubkyPublicKeyFormat.matches(proof.identity, activeIdentity),
                      proof.retainedHardwareRetry != nil,
                      let request = retainedRetryRequests.first(where: { $0.id == id }),
                      request.direction == .incoming,
                      [.accepted, .recoveryRequired, .activeRecurring].contains(request.lifecycleState),
                      request.matchesOnchainPayment(proof),
                      request.billingPeriod == proof.billingPeriod,
                      request.acceptedPaymentEndpointIdentifiers.contains(proof.paymentEndpointIdentifier)
                else { return false }
                return true
            }
            let activeRecurringRequestIds = Set(recurringRequestsBySubscription
                .filter { $0.0.lifecycleState == .activeRecurring }
                .flatMap { $0.1.map(\.id) })
            dismissedSubscriptionPaymentIds.formIntersection(activeRecurringRequestIds)
            persistSubscriptionState()
            let recurringPending = recurringRequestsBySubscription
                .filter { $0.0.lifecycleState == .activeRecurring }
                .flatMap { _, requests in
                    requests.filter {
                        $0.lifecycleState != .proofSubmitted &&
                            !$0.isExpired(at: refreshDate) &&
                            !locallyCompletedRequestIds.contains($0.id) &&
                            (!locallyInFlightRequestIds.contains($0.id) || retainedHardwareRetries[$0.id] != nil) &&
                            !dismissedSubscriptionPaymentIds.contains($0.id)
                    }
                }
                .sorted { ($0.billingPeriod?.startsAt ?? .distantFuture) < ($1.billingPeriod?.startsAt ?? .distantFuture) }
            let recurringHistory = recurringRequestsBySubscription.flatMap { subscription, requests in
                requests.compactMap { request in
                    if request.lifecycleState == .proofSubmitted {
                        return request
                    }
                    if let proofKind = locallyCompletedProofKinds[request.id] {
                        return request.updatingLifecycleState(.proofSubmitted, paymentProofKind: proofKind)
                    }
                    return subscription.lifecycleState == .activeRecurring && request.isExpired(at: refreshDate) ? request : nil
                }
            }
            let protectedRequests = pendingRequests.filter {
                processingRequestIds.contains($0.id) && $0.id != excludingProtectedRequestId
            }
            let oneTimePending = snapshot.incoming.filter {
                ($0.requiresAcceptance || acceptedRequestIds.contains($0.id)) &&
                    !locallyCompletedRequestIds.contains($0.id) &&
                    (!locallyInFlightRequestIds.contains($0.id) || retainedHardwareRetries[$0.id] != nil) &&
                    !approvedPaymentRequestIds.contains($0.id)
            }
            let oneTimeHistory = snapshot.history.map { request in
                guard let proofKind = locallyCompletedProofKinds[request.id] else { return request }
                return request.updatingLifecycleState(.proofSubmitted, paymentProofKind: proofKind)
            }
            pendingRequests = recurringPending + oneTimePending
            for request in protectedRequests where !pendingRequests.contains(where: { $0.id == request.id }) {
                pendingRequests.append(request)
            }
            historyRequests = (oneTimeHistory + recurringHistory).sorted {
                ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast)
            }
            // The states Paykit gave, not the ones shown: a payment that is only complete here can still be taken back
            endedRequestIds = Set((snapshot.history + recurringRequestsBySubscription.flatMap(\.1))
                .filter { Self.endedLifecycleStates.contains($0.lifecycleState) }.map(\.id))
                .subtracting(locallyInFlightRequestIds).subtracting(locallyCompletedRequestIds).subtracting(processingRequestIds)
            let synchronizedRequestIds = Set(pendingRequests.map(\.id))
            if let requestedId = requestedPresentationId, !synchronizedRequestIds.contains(requestedId) {
                presentationGeneration += 1
                if requestedId != handledRequestedExpirationId,
                   let request = previousPending.first(where: { $0.id == requestedId })
                {
                    unavailableRequestedPresentations.append(request)
                    requestedPresentationUnavailableTrigger += 1
                }
                requestedPresentationId = nil
            }
            await subscriptionNotificationScheduler.synchronize(
                subscriptions,
                acceptedAt: subscriptionAcceptedAt,
                pendingRequestIds: synchronizedRequestIds,
                payerIdentity: activeIdentity,
                notificationsEnabled: SettingsViewModel.shared.enableNotifications,
                now: subscriptionDate,
                clockOffset: subscriptionClockOffset
            )
            let currentRequestIds = Set(pendingRequests.map(\.id))
            presentedRequestIds.formIntersection(currentRequestIds.union(declinedRequestIds))
            presentationRetryAttempts = presentationRetryAttempts.filter { currentRequestIds.contains($0.key) }
            presentationRetryDeadlines = presentationRetryDeadlines.filter { currentRequestIds.contains($0.key) }
            automaticPresentationDiagnosticReasons = automaticPresentationDiagnosticReasons.filter { currentRequestIds.contains($0.key) }
            persistPresentedRequestIds()
            discardExpiredRequests(handledRequestedExpirationId: handledRequestedExpirationId)
            schedulePresentationRetry()
            return generation == refreshGeneration &&
                PubkyPublicKeyFormat.matches(self.activeIdentity, activeIdentity) && !Task.isCancelled
        } catch is CancellationError {
            return false
        } catch {
            guard generation == refreshGeneration else { return false }
            discardExpiredRequests()
            if error as? PaykitPaymentRequestError != .operationInProgress {
                logWarning("Failed to refresh incoming Paykit payment requests: \(error)")
            }
            return false
        }
    }

    private func applyCommittedSubscription(_ subscription: PaykitSubscription, at date: Date) async {
        guard let activeIdentity else { return }
        let satisfiedUsdtProofs = (try? PaykitUsdtPaymentService.shared.satisfiedProofs(identity: activeIdentity)) ?? [:]
        let subscription = subscription.withVerifiedUsdtPayments(satisfiedUsdtProofs)
        subscriptions.removeAll { $0.id == subscription.id }
        subscriptions.append(subscription)

        guard subscription.isPayer else {
            await subscriptionNotificationScheduler.synchronize(
                subscriptions.filter(\.isPayer),
                acceptedAt: subscriptionAcceptedAt,
                pendingRequestIds: Set(pendingRequests.map(\.id)),
                payerIdentity: activeIdentity,
                notificationsEnabled: SettingsViewModel.shared.enableNotifications,
                now: date,
                clockOffset: subscriptionClockOffset
            )
            discardExpiredRequests()
            return
        }

        let recurringRequests = subscriptionAcceptedAt[subscription.id].map {
            subscription.requests(through: date, acceptedAt: $0)
        } ?? []
        let paymentDate = now()
        pendingRequests.removeAll { $0.belongs(to: subscription) }
        if subscription.lifecycleState == .activeRecurring {
            pendingRequests.append(contentsOf: recurringRequests.filter {
                $0.lifecycleState != .proofSubmitted && !$0.isExpired(at: paymentDate)
            })
            pendingRequests.sort { ($0.createdAt ?? .distantFuture) < ($1.createdAt ?? .distantFuture) }
        }
        historyRequests.removeAll { $0.belongs(to: subscription) }
        historyRequests.append(contentsOf: recurringRequests.filter {
            $0.lifecycleState == .proofSubmitted ||
                (subscription.lifecycleState == .activeRecurring && $0.isExpired(at: paymentDate))
        })
        historyRequests.sort { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        await subscriptionNotificationScheduler.synchronize(
            subscriptions,
            acceptedAt: subscriptionAcceptedAt,
            pendingRequestIds: Set(pendingRequests.map(\.id)),
            payerIdentity: activeIdentity,
            notificationsEnabled: SettingsViewModel.shared.enableNotifications,
            now: date,
            clockOffset: subscriptionClockOffset
        )
        discardExpiredRequests()
    }

    private func perform(
        _ request: PaykitPaymentRequest,
        resultingState: Paykit.PaymentRequestLifecycleState,
        markApprovedForPayment: Bool = false,
        preservePending: Bool = false,
        failureRefreshMode: PaykitPaymentRequestRefreshMode = .full,
        operation: (PaykitPaymentRequest) async throws -> Void
    ) async throws {
        guard !request.isExpired(at: now()) else {
            discardExpiredRequests(openedRequestId: request.id)
            throw PaykitPaymentRequestError.requestExpired
        }
        guard pendingRequests.contains(where: { $0.id == request.id }) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        let actionGeneration = stateGeneration
        guard processingRequestIds.insert(request.id).inserted else {
            throw PaykitPaymentRequestError.operationInProgress
        }
        defer {
            if actionGeneration == stateGeneration {
                processingRequestIds.remove(request.id)
            }
        }

        do {
            try await operation(request)
            guard actionGeneration == stateGeneration else { return }
            if markApprovedForPayment {
                guard !request.isPaymentDeadlineExpired(at: now()) else { throw PaykitPaymentRequestError.requestExpired }
                approvedPaymentRequestIds.insert(request.id)
            }
            if preservePending {
                return
            }
            invalidateRefresh()
            let updatedRequest = request.updatingLifecycleState(resultingState)
            historyRequests.removeAll { $0.id == request.id }
            historyRequests.insert(updatedRequest, at: 0)
            pendingRequests.removeAll { $0.id == request.id }
            if Self.declinedLifecycleStates.contains(resultingState) {
                presentedRequestIds.insert(request.id)
            } else {
                presentedRequestIds.remove(request.id)
            }
            presentationRetryAttempts.removeValue(forKey: request.id)
            presentationRetryDeadlines.removeValue(forKey: request.id)
            automaticPresentationDiagnosticReasons.removeValue(forKey: request.id)
            schedulePresentationRetry()
            if requestedPresentationId == request.id {
                presentationGeneration += 1
                requestedPresentationId = nil
            }
            persistPresentedRequestIds()
            discardExpiredRequests()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard actionGeneration == stateGeneration else { throw error }
            invalidateRefresh()
            await refresh(excludingProtectedRequestId: request.id, mode: failureRefreshMode, forceFresh: true)
            throw error
        }
    }

    private func invalidateRefresh() {
        refreshGeneration += 1
        refreshTask?.task.cancel()
        refreshTask = nil
    }

    private func pruneAcceptedRequestIds(_ requests: [PaykitPaymentRequest], identity: String) {
        let finishedIds = Set(requests.compactMap { request -> PaykitPaymentRequest.ID? in
            guard request.direction == .incoming, request.billingPeriod == nil,
                  acceptedRequestIds.contains(request.id)
            else { return nil }
            switch request.lifecycleState {
            case .proofSubmitted, .canceled, .rejected: return request.id
            default: return nil
            }
        })
        guard !finishedIds.isEmpty else { return }
        do {
            let remaining = try acceptanceStore.load(identity: identity).subtracting(finishedIds)
            try acceptanceStore.save(remaining, identity: identity)
            acceptedRequestIds = remaining
        } catch {
            logWarning("Failed to prune accepted Paykit payment requests: \(error)")
        }
    }

    private func discardExpiredRequests(
        at: Date? = nil,
        handledRequestedExpirationId: PaykitPaymentRequest.ID? = nil,
        openedRequestId: PaykitPaymentRequest.ID? = nil
    ) {
        let date = at ?? now()
        let subscriptionDate = subscriptionNow()
        recordRequestedPresentationExpiration(at: date, excluding: handledRequestedExpirationId)
        recordSilentExpirations(at: date, excluding: [handledRequestedExpirationId, openedRequestId].compactMap { $0 })
        let historyIds = Set(historyRequests.map(\.id))
        historyRequests.append(contentsOf: pendingRequests.filter {
            $0.billingPeriod != nil && $0.isExpired(at: date) && !historyIds.contains($0.id)
        })
        historyRequests.sort { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        pendingRequests.removeAll { $0.isExpired(at: date) }
        subscriptions = subscriptions.map { $0.withExpiredLifecycle(at: subscriptionDate) }
        presentedSubscriptionProposalIds.formIntersection(
            Set(subscriptions.filter { $0.isPayer && $0.isProposalVisible(at: subscriptionDate) }.map(\.id))
        )
        persistSubscriptionState()
        if requestedSubscriptionProposalId.map({ id in
            subscriptions.contains { $0.id == id && $0.isProposalVisible(at: subscriptionDate) }
        }) == false {
            requestedSubscriptionProposalId = nil
        }
        let requestIds = Set(pendingRequests.map(\.id))
        presentedRequestIds.formIntersection(requestIds.union(declinedRequestIds))
        presentationRetryAttempts = presentationRetryAttempts.filter { requestIds.contains($0.key) }
        presentationRetryDeadlines = presentationRetryDeadlines.filter { requestIds.contains($0.key) }
        automaticPresentationDiagnosticReasons = automaticPresentationDiagnosticReasons.filter { requestIds.contains($0.key) }
        if requestedPresentationId.map({ !requestIds.contains($0) }) == true {
            presentationGeneration += 1
            requestedPresentationId = nil
        }
        persistPresentedRequestIds()
        scheduleExpiration()
        schedulePresentationRetry()
    }

    private func recordSilentExpirations(at date: Date, excluding handledIds: [PaykitPaymentRequest.ID]) {
        let expired = pendingRequests.filter {
            $0.id != requestedPresentationId && !handledIds.contains($0.id) && !reportedSilentExpirationIds.contains($0.id)
                && !processingRequestIds.contains($0.id)
                && $0.direction == .incoming && $0.billingPeriod == nil && $0.lifecycleState == .proposed
                && $0.isExpired(at: date)
        }
        guard !expired.isEmpty else { return }
        reportedSilentExpirationIds.formUnion(expired.map(\.id))
        silentlyExpiredRequests = expired
        silentExpirationTrigger += 1
    }

    @discardableResult
    private func recordRequestedPresentationExpiration(
        at date: Date,
        excluding handledRequestedExpirationId: PaykitPaymentRequest.ID? = nil
    ) -> PaykitPaymentRequest.ID? {
        guard let requestedPresentationId,
              requestedPresentationId != handledRequestedExpirationId,
              let expiredRequest = pendingRequests.first(where: {
                  $0.id == requestedPresentationId && $0.isExpired(at: date)
              })
        else { return nil }

        expiredRequestedPresentations.append(expiredRequest)
        reportedSilentExpirationIds.insert(expiredRequest.id)
        requestedPresentationExpirationTrigger += 1
        return requestedPresentationId
    }

    private func schedulePresentationRetry() {
        presentationRetryTask?.cancel()
        presentationRetryTask = nil

        guard let nextRetry = presentationRetryDeadlines.values.min() else { return }
        let delay = max(Duration.zero, retryNow().duration(to: nextRetry))
        presentationRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.presentationRetryTask = nil
            self?.presentationRetryTrigger += 1
        }
    }

    private func scheduleExpiration() {
        expirationTask?.cancel()
        expirationTask = nil

        let date = now()
        let subscriptionDate = subscriptionNow()
        let requestDelays = pendingRequests.filter { $0.lifecycleState == .proposed }.compactMap(\.expiresAt).map {
            $0.timeIntervalSince(date)
        }
        // Payment deadlines are inclusive; reconcile just after the boundary.
        let paymentDeadlineDelays = pendingRequests.compactMap(\.paymentDeadline).map {
            $0.date.addingTimeInterval(0.001).timeIntervalSince(date)
        }
        let subscriptionDelays = subscriptions.filter {
            $0.isProposal || $0.lifecycleState == .activeRecurring
        }.flatMap {
            [$0.proposalExpiresAt, $0.recurrence.endsAt].compactMap { $0 }
        }.filter { $0 > subscriptionDate }.map {
            $0.timeIntervalSince(subscriptionDate)
        }
        guard let nextDelay = (requestDelays + paymentDeadlineDelays + subscriptionDelays).min() else { return }
        let delay = max(0, nextDelay)
        expirationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.reconcileExpiredRequests()
        }
    }

    @discardableResult
    private func persistSubscriptionState(identity: String? = nil) -> Bool {
        let subscriptionState = PaykitSubscriptionState(
            acceptedAt: subscriptionAcceptedAt,
            presentedProposalIds: presentedSubscriptionProposalIds,
            dismissedPaymentIds: dismissedSubscriptionPaymentIds
        )
        guard subscriptionState != persistedSubscriptionState else { return true }
        guard let identity = identity ?? activeIdentity else { return false }
        do {
            try subscriptionStateStore.save(subscriptionState, identity: identity)
            persistedSubscriptionState = subscriptionState
            return true
        } catch {
            logWarning("Failed to persist Paykit subscription state: \(error)")
            return false
        }
    }

    private func persistPresentedRequestIds() {
        guard let activeIdentity, presentedRequestIds != persistedPresentedRequestIds else { return }
        do {
            try presentationStore.save(presentedRequestIds, identity: activeIdentity)
            persistedPresentedRequestIds = presentedRequestIds
        } catch {
            logWarning("Failed to persist surfaced Paykit payment requests: \(error)")
        }
    }
}
