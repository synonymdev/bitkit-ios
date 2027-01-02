@testable import Bitkit
import BitkitCore
import Foundation
import os
import Paykit
import XCTest

/// In-memory stores and pointer-free FFI fakes shared by the Paykit request and payment tests.
final class PaykitMemoryJournalStore: PaykitMethodJournalStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var attempts: [PaykitMethodAttempt]
    private var failing = false
    private var savesFail = false
    private var laterLoads: (change: LaterLoads, after: Int)?

    /// What the store holds for every load after the next few: nothing it can read, or no attempts.
    enum LaterLoads {
        case fail
        case empty
    }

    init(_ attempts: [PaykitMethodAttempt] = []) {
        self.attempts = attempts
    }

    /// Changes every load after the next `count` to `change`.
    func makeLoads(_ change: LaterLoads, after count: Int) {
        lock.withLock { laterLoads = (change, count) }
    }

    private var writes: [[PaykitMethodAttempt]] = []

    var saved: [PaykitMethodAttempt] {
        lock.withLock { attempts }
    }

    /// Every state the store held after a save, in order.
    var history: [[PaykitMethodAttempt]] {
        lock.withLock { writes }
    }

    func breakStore() {
        lock.withLock { failing = true }
    }

    /// It can still be read, as on a full disk.
    func breakSaves() {
        lock.withLock { savesFail = true }
    }

    func repairStore() {
        lock.withLock { (failing, savesFail) = (false, false) }
    }

    func load() throws -> [PaykitMethodAttempt] {
        try lock.withLock {
            if failing {
                throw CocoaError(.fileReadCorruptFile)
            }
            if let later = laterLoads {
                guard later.after == 0 else {
                    laterLoads = (later.change, later.after - 1)
                    return attempts
                }
                switch later.change {
                case .fail: throw CocoaError(.fileReadCorruptFile)
                case .empty: return []
                }
            }
            return attempts
        }
    }

    func save(_ attempts: [PaykitMethodAttempt]) throws {
        try lock.withLock {
            if failing || savesFail {
                throw CocoaError(.fileWriteUnknown)
            }
            self.attempts = attempts
            writes.append(attempts)
        }
    }
}

extension PaykitSignedTransaction {
    /// A signed transaction with one input that pays each address its sats.
    static func paying(_ outputs: [(address: String, sats: UInt64)]) -> PaykitSignedTransaction {
        let paid = outputs.map { address, sats in
            let script = PaykitBitcoin.script(ofAddress: address) ?? ""
            let amount = (0 ..< 8).map { String(format: "%02x", UInt8(truncatingIfNeeded: sats >> (8 * UInt64($0)))) }.joined()
            return amount + String(format: "%02x", script.count / 2) + script
        }.joined()
        let input = String(repeating: "11", count: 32) + "00000000" + "00" + "ffffffff"
        let bytes = "02000000" + "01" + input + String(format: "%02x", outputs.count) + paid + "00000000"
        return PaykitSignedTransaction(txid: (try? SignedTransactionId.fromHex(bytes)) ?? "", bytes: bytes, feeSats: 200, walletId: "trezor:1")
    }
}

final class PaykitMemoryLedger: PaykitOutcomeLedgerStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var ranks: [String: PaykitOutcomeRank]

    init(_ ranks: [String: PaykitOutcomeRank] = [:]) {
        self.ranks = ranks
    }

    var saved: [String: PaykitOutcomeRank] {
        lock.withLock { ranks }
    }

    func load() throws -> [String: PaykitOutcomeRank] {
        lock.withLock { ranks }
    }

    func save(_ ranks: [String: PaykitOutcomeRank]) throws {
        lock.withLock { self.ranks = ranks }
    }
}

final class PaykitMemorySentRequests: PaykitSentRequestStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [PaykitSentRequest]

    init(_ requests: [PaykitSentRequest] = []) {
        self.requests = requests
    }

    var saved: [PaykitSentRequest] {
        lock.withLock { requests }
    }

    /// Each state saved, in order.
    private(set) var saves: [[PaykitSentRequest]] = []

    /// What `save` throws from now on instead of saving.
    private var saveError: Error?

    func set(saveError: Error?) {
        lock.withLock { self.saveError = saveError }
    }

    /// What `load` throws from now on instead of answering.
    private var loadError: Error?

    func set(loadError: Error?) {
        lock.withLock { self.loadError = loadError }
    }

    func load() throws -> [PaykitSentRequest] {
        try lock.withLock {
            if let loadError {
                throw loadError
            }
            return requests
        }
    }

    func save(_ requests: [PaykitSentRequest]) throws {
        try lock.withLock {
            if let saveError {
                throw saveError
            }
            self.requests = requests
            saves.append(requests)
        }
    }
}

extension PriorPaymentDoubt {
    /// What Paykit answers for a payment that is open only since the server lost the account, which started again at `generation`.
    static func sinceLoss(generation: UInt64 = 2) -> PriorPaymentDoubt {
        PriorPaymentDoubt(
            obligation: Data([9]), step: 3, restored: [], unknown: [], orphaned: [], nextPossiblyDuplicate: false, pendingAtMethod: [],
            otherAppFailed: [], divergent: false, afterDistrust: false, earlyPin: false,
            beforeLoss: ProviderLossBoundary(generation: generation, declaredAtMs: 1, uncertainUntilMs: 2, payment: nil),
            unverifiedHistory: false, mayBeMoved: false, claimDeletedByAge: false
        )
    }
}

/// A refusal with no Rust object behind it: every method is overridden, so none reaches the FFI.
final class PaykitFakeRefusal: PaymentRefusal, @unchecked Sendable {
    private let fakeKind: RefusalKind
    private let fakeCode: String
    private let underlying: PaymentRefusal?

    init(_ kind: RefusalKind, code: String = "fake", underlying: PaymentRefusal? = nil) {
        fakeKind = kind
        fakeCode = code
        self.underlying = underlying
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("fakes have no pointer")
    }

    override func attemptedFailure() -> PaymentRefusal? {
        underlying
    }

    override func kind() -> RefusalKind {
        fakeKind
    }

    override func reason() -> String {
        "\(fakeCode): what its case means"
    }
}

extension EndpointCandidate {
    /// One from the payee's private list, for a payment without a request.
    init(id: UInt32, identifier: String, payload: String) {
        self.init(id: id, identifier: identifier, payload: payload, source: .privatePaymentList, paidFor: .unrequested)
    }
}

/// The Dispatch rule behind a failure, with no Rust object behind it.
final class PaykitFakeDispatchRefusal: DispatchRefusal, @unchecked Sendable {
    private let fakeKind: DispatchRefusalKind

    init(_ kind: DispatchRefusalKind) {
        fakeKind = kind
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("fakes have no pointer")
    }

    override func kind() -> DispatchRefusalKind {
        fakeKind
    }
}

/// A wallet failure with no Rust object behind it: every method is overridden, so none reaches the FFI.
final class PaykitFakeFailure: WalletFailure, @unchecked Sendable {
    private let fakeCode: String
    private let fakeRefusal: PaymentRefusal?
    private let fakeKeptBatch: Data?
    private let fakeRetryAfterMs: UInt64?
    private let fakeDispatchRefusal: DispatchRefusal?

    /// Of a call that sent and kept nothing, as what Paykit kept earlier couldn't be sent: `code` says why.
    static func behindKept(code: String) -> PaykitFakeFailure {
        PaykitFakeFailure(
            code: code,
            dispatchRefusal: PaykitFakeDispatchRefusal(.keptBatchesAhead(batchId: Data([1]), keptSinceMs: 1, answerUntilMs: 2, kept: 1))
        )
    }

    init(
        code: String, refusal: PaymentRefusal? = nil, keptBatch: Data? = nil, retryAfterMs: UInt64? = nil,
        dispatchRefusal: DispatchRefusal? = nil
    ) {
        fakeCode = code
        fakeRefusal = refusal
        fakeKeptBatch = keptBatch
        fakeRetryAfterMs = retryAfterMs
        fakeDispatchRefusal = dispatchRefusal
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("fakes have no pointer")
    }

    override func code() -> String {
        fakeCode
    }

    override func context() -> String {
        "fake \(fakeCode)"
    }

    override func dispatchRefusal() -> DispatchRefusal? {
        fakeDispatchRefusal
    }

    override func keptBatch() -> Data? {
        fakeKeptBatch
    }

    override func quotaLimit() -> String? {
        nil
    }

    override func refusal() -> PaymentRefusal? {
        fakeRefusal
    }

    override func retryAfterMs() -> UInt64? {
        fakeRetryAfterMs
    }

    override func serviceCode() -> String? {
        nil
    }

    override func settlementBucket() -> UInt16? {
        nil
    }

    override func settlementWarningOutcome() -> SettlementWarningOutcome? {
        nil
    }
}

/// A doubtful attempt handle with no Rust object behind it.
final class PaykitFakeDoubtfulAttempt: DoubtfulAttempt, @unchecked Sendable {
    private let id: String

    init(_ id: String) {
        self.id = id
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("fakes have no pointer")
    }

    override func attemptId() -> String {
        id
    }
}

enum PaykitTestHex {
    static func string(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// The tags kept for Lightning payments, by payment hash.
final class MemoryPaymentTags: @unchecked Sendable {
    private let lock = NSLock()
    private var _saved: [String: BitkitCore.PreActivityMetadata] = [:]

    var saved: [String: [String]] {
        lock.withLock { _saved.mapValues(\.tags) }
    }

    var seam: PaykitPaymentTags {
        PaykitPaymentTags(
            save: { [self] tags, hash in
                let metadata = BitkitCore.PreActivityMetadata(
                    walletId: WalletScope.default, paymentId: hash, tags: tags, paymentHash: hash, txId: nil, address: nil, isReceive: false,
                    feeRate: 0, isTransfer: false, channelId: nil, createdAt: 1
                )
                return lock.withLock { _saved.updateValue(metadata, forKey: hash) }
            },
            restore: { [self] earlier, hash in lock.withLock { _saved[hash] = earlier } }
        )
    }
}

extension PaykitAutomaticPayments {
    func covered(among requests: [OneTimeRequest]) async -> Covered {
        await coverage()(requests)
    }
}

/// A fake wallet that tells of one request what its list does, so no test can have the two differ.
protocol PaykitFakeRequestReading: PaykitRequestReading {
    /// What it lists as it is asked, for the whole list as for one request.
    func answerRequests() async throws -> OneTimeRequestList
    /// Whether it tells of one request although its lists aren't complete, as Paykit does after a provider loss until it has listed all
    /// again, and once another phone goes on with the wallet.
    var tellsOfOneWhileIncomplete: Bool { get async }
    /// What it refuses to tell of one request alone with.
    var requestError: Error? { get async }
}

extension PaykitFakeRequestReading {
    func reconcileAllowance(record _: Data) async throws -> AllowanceUsage? {
        nil
    }

    var tellsOfOneWhileIncomplete: Bool {
        false
    }

    var requestError: Error? {
        nil
    }

    func request(id: RequestId) async throws -> OneTimeRequest {
        let list = try await answerRequests()
        if let error = await requestError {
            throw error
        }
        let isAnswered = await tellsOfOneWhileIncomplete
        guard list.complete || isAnswered else {
            throw PaykitWalletPause.shared.stands
                ? WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
                : WalletError.RetryLater(failure: PaykitFakeFailure(code: "records_not_listed"))
        }
        return try list.request(id)
    }
}

extension OneTimeRequestList {
    func request(_ id: RequestId) throws -> OneTimeRequest {
        guard let request = entries.first(where: { $0.id == id }) else {
            throw WalletError.Permanent(failure: PaykitFakeFailure(code: "not_found"))
        }
        return request
    }
}

extension OneTimeRequest {
    /// A request with none of the terms this wallet only shows.
    init(
        id: RequestId, record: Data, amount: Amount, paymentReference: String, label: String?, proposalExpiresAtMs: UInt64?,
        createdAtMs: UInt64 = 1_700_000_000_000, paymentDeadlineMs: UInt64? = nil, metadataJson: Data? = nil,
        status: OneTimeRequestStatus, stopReason: String? = nil, stoppedBy: StoppedBy? = nil, held: PaymentRefusal?, manualOnly: Bool,
        divergent: Bool, receipt: Receipt?
    ) {
        self.init(
            id: id, record: record, amount: amount, paymentReference: paymentReference, label: label,
            proposalExpiresAtMs: proposalExpiresAtMs, createdAtMs: createdAtMs, paymentDeadlineMs: paymentDeadlineMs,
            acceptedEndpointIdentifiers: nil, conversion: nil, metadataJson: metadataJson, status: status, stopReason: stopReason,
            stoppedBy: stoppedBy, held: held, manualOnly: manualOnly, divergent: divergent, receipt: receipt, allowance: nil, proofJson: nil
        )
    }
}

extension PayeeRequest {
    /// A sold request with only the terms this wallet reads.
    init(
        record: Data, payer: Data, requestHash: Data?, paymentReference: String? = nil, destination: RequestDestination? = nil,
        amount: Amount?, label: String?, attemptId: String?, status: PayeeStatus, stopReason: String? = nil,
        stoppedBy: StoppedBy? = nil, divergent: Bool, recurring: Bool, periods: [PeriodView], paymentDeadlineMs: UInt64? = nil,
        conversion: RequestConversion? = nil
    ) {
        self.init(
            record: record, payer: payer, requestHash: requestHash, paymentReference: paymentReference, destination: destination,
            amount: amount, label: label, attemptId: attemptId, status: status, stopReason: stopReason, stoppedBy: stoppedBy,
            divergent: divergent, recurring: recurring, recurrence: nil, perPeriodEndpoints: false, createdAtMs: nil, acceptanceCreatedAtMs: nil,
            proposalExpiresAtMs: nil, paymentDeadlineMs: paymentDeadlineMs, periodDeadlineS: nil, acceptedEndpointIdentifiers: nil,
            conversion: conversion, metadataJson: nil, periods: periods
        )
    }
}

extension RecurringRequest {
    /// A subscription's request with only the terms this wallet reads.
    init(
        id: RequestId, record: Data = Data([3]), amount: Amount, paymentReference: String, label: String? = nil,
        proposalExpiresAtMs: UInt64? = nil, acceptanceCreatedAtMs: UInt64?, periodDeadlineS: UInt64? = nil,
        acceptedEndpointIdentifiers: [String]? = nil, metadataJson: Data? = nil, status: RecurringRequestStatus, stopReason: String? = nil,
        held: PaymentRefusal? = nil, recurrence: Recurrence, periods: [PeriodView] = []
    ) {
        self.init(
            id: id, record: record, amount: amount, paymentReference: paymentReference, label: label,
            proposalExpiresAtMs: proposalExpiresAtMs, createdAtMs: 1_700_000_000_000, acceptanceCreatedAtMs: acceptanceCreatedAtMs,
            periodDeadlineS: periodDeadlineS, acceptedEndpointIdentifiers: acceptedEndpointIdentifiers, conversion: nil,
            metadataJson: metadataJson, status: status, stopReason: stopReason, stoppedBy: nil, held: held, manualOnly: true,
            divergent: false, receipt: nil, recurrence: recurrence, destination: .any, perPeriodEndpoints: false, periods: periods
        )
    }
}

extension WalletNotice {
    static func fake(_ id: String, _ kind: WalletNoticeKind) -> WalletNotice {
        WalletNotice(
            id: id, kind: kind, settlement: nil, attemptId: nil, messageId: nil, counterparty: nil, settlementMarks: [], requestHash: nil,
            messageHash: nil, raisedAtMs: 0, lostFromMs: nil, lostUntilMs: nil, endpointsWithdrawn: [], endpointsOffered: [],
            endpointsChanged: [], stop: nil, requestCount: nil, mostCounted: []
        )
    }
}

extension PeriodView {
    /// A Billing Period this wallet isn't paying now.
    init(
        record: Data, billingPeriod: BillingPeriod, details: [PeriodDetailsView], paid: Bool, mayBePaid: Bool = false, credited: Bool,
        receipt: Receipt?, allowance: Data? = nil
    ) {
        self.init(
            record: record, billingPeriod: billingPeriod, details: details, paid: paid, recordUnread: false, mayBePaid: mayBePaid,
            beingPaidHere: false,
            credited: credited, receipt: receipt, allowance: allowance, proofJson: nil
        )
    }
}

extension AllowanceView {
    /// An Allowance this wallet needs nothing more for.
    init(
        record: Data, counterparty: Data, allowanceId: String = "a1", role: AllowanceRole?, proposedHere: Bool = true, terms: AllowanceTerms?,
        acceptanceCreatedAtMs: UInt64? = nil, status: AllowanceStatus, consented: Bool, confirmationNeeded: Bool = false,
        resumeNeeded: Bool = false, paidSats: UInt64? = 0
    ) {
        self.init(
            record: record, counterparty: counterparty, allowanceId: allowanceId, role: role, proposedHere: proposedHere, terms: terms,
            acceptanceCreatedAtMs: acceptanceCreatedAtMs, status: status, endNotRecorded: false, executorAppId: nil, consented: consented,
            confirmationNeeded: confirmationNeeded, hold: AllowanceHold(noPointer: .init()), resumeNeeded: resumeNeeded,
            totals: paidSats.map { AllowanceTotals(paid: PaykitBitcoin.amount(sats: $0), reserved: PaykitBitcoin.amount(sats: 0)) },
            blocked: false
        )
    }
}

extension PaykitPushContext {
    /// One whose alerts all have the same text.
    init(
        identity: String, appId: Data, includesUsdt: Bool, names: [String: String], title: String, body: String, isLinkedFromRing: Bool = false
    ) {
        let text = Text(title: title, body: body)
        self.init(
            identity: identity, appId: appId, includesUsdt: includesUsdt, names: names, request: text, subscription: text, allowance: text,
            isLinkedFromRing: isLinkedFromRing
        )
    }
}

/// The payer and the payee of Paykit's USDT proof fixtures.
enum PaykitTestIdentity {
    static let payerId = "6frao8w9ss5cn544qd64hynikrbr97ae1s5941c7ma5e1epifhgy"
    static let payeeId = "7p4fn44qoshcwgfndz5grt7fyyz1eycqyduxdqe8o58of1byzodo"
    static let payer = (try? pubkyPublicKeyToBytes(value: payerId)) ?? Data()
    static let payee = (try? pubkyPublicKeyToBytes(value: payeeId)) ?? Data()
}

extension MethodPayment {
    /// A payment the user started.
    init(
        payee: Data = PaykitTestIdentity.payee, endpoint: String, payload: String, amount: Amount, attemptId: String, paymentReference: String?
    ) {
        self.init(
            payer: PaykitTestIdentity.payer, payee: payee, endpoint: endpoint, payload: payload, amount: amount, attemptId: attemptId,
            paymentReference: paymentReference, userStarted: true, allowanceRecordKey: nil
        )
    }
}

extension PaykitPaymentPlan {
    /// This choice as the user reviewed it for `payment`.
    func reviewed(for payment: MethodPayment) -> PaykitPaymentPlan {
        var plan = self
        plan.payee = payment.payee
        plan.destination = PaykitDestination(
            appId: Data([4]), endpoint: payment.endpoint, payload: payment.payload, payloadHash: Data([5]), amount: payment.amount
        )
        return plan
    }
}

extension PaykitPaymentPlans {
    /// The payment method begins `attemptId` to pay what is staged.
    func began(attemptId: String) {
        _ = current.map { began($0, attemptId: attemptId) }
    }
}

extension MethodProof {
    /// A proof of a payment for a request.
    init(endpoint: String, payload: String?, amount: Amount, attemptId: String, proofJson: Data) {
        self.init(
            payer: PaykitTestIdentity.payer, payee: PaykitTestIdentity.payee, endpoint: endpoint, payload: payload, amount: amount,
            paidFor: .request, attemptId: attemptId, proofJson: proofJson
        )
    }
}

extension PaykitUsdt.Proof {
    /// A well-formed proof of the transfer `hash` names, 64 hex digits; its signature signs nothing.
    static func fake(hash: String) -> PaykitUsdt.Proof {
        PaykitUsdt.Proof(UsdtPaymentProof(
            chainId: PaykitUsdt.chainId, transactionHash: "0x" + hash, receiptLogIndex: "3", signature: "0x" + String(repeating: "1c", count: 65)
        ))
    }
}

extension PaykitLnurlPay {
    /// Takes `limits` in millisats, or can't be read without any. Its service says so only after `delay`, whoever still waits.
    static func fake(
        limits: (min: UInt64, max: UInt64)?, delay: Duration = .zero, invoice: @escaping @Sendable (UInt64, String?) throws -> String = { _, _ in
            throw URLError(.badServerResponse)
        }
    ) -> PaykitLnurlPay {
        PaykitLnurlPay(
            decode: { lnurl in
                try await Task { try await Task.sleep(for: delay) }.value
                guard let limits else { throw URLError(.badServerResponse) }
                return .lnurlPay(data: LnurlPayData(
                    uri: lnurl, callback: "", minSendable: limits.min, maxSendable: limits.max, metadataStr: "", commentAllowed: 100,
                    allowsNostr: false, nostrPubkey: nil
                ))
            },
            invoice: { _, msats, comment in try invoice(msats, comment) }
        )
    }
}

/// What ends a payment right after it was first checked, as while its send waits in a queue.
enum PaykitPaymentEnd: CaseIterable {
    case requestExpires, walletCloses

    /// Saving a send that `isRecorded` asks once more whether the wallet is open, before that check.
    func afterOneCheck<T>(isRecorded: Bool = false, _ pay: () async throws -> T) async rethrows -> T {
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let passes = self == .walletCloses && isRecorded ? 2 : 1
        let isStillFine: @Sendable () -> Bool = {
            checks.withLock {
                $0 += 1
                return $0 <= passes
            }
        }
        switch self {
        case .requestExpires:
            let request = PaykitReviewedRequest(expiresAtMs: 2000, now: { isStillFine() ? 2000 : 2001 })
            return try await PaykitRailCancellation.$request.withValue(request, operation: pay)
        case .walletCloses:
            return try await PaykitRailCancellation.$isWalletOpen.withValue(isStillFine, operation: pay)
        }
    }
}

extension XCTestCase {
    /// Checks that `change` has the payment method look up its attempts still open.
    func assertLooksUpOpenAttempts(
        _ message: String = "", line: UInt = #line, isolation _: isolated (any Actor)? = #isolation, _ change: () async throws -> Void
    ) async throws {
        let looks = OSAllocatedUnfairLock(initialState: 0)
        let lookups = Task.detached {
            await PaykitAttemptLookups.shared.run(open: {
                looks.withLock { $0 += 1 }
                return []
            }, lookUp: { _ in })
        }
        func reaches(_ count: Int) async throws -> Bool {
            for _ in 0 ..< 500 where looks.withLock({ $0 }) < count {
                try await Task.sleep(for: .milliseconds(10))
            }
            return looks.withLock { $0 } >= count
        }
        let result: Result<Bool, Error>
        do {
            let isStarted = try await reaches(1)
            XCTAssertTrue(isStarted, "They are looked up at the start", line: line)
            try await change()
            result = try await .success(reaches(2))
        } catch {
            result = .failure(error)
        }
        // The next one can run only after it.
        lookups.cancel()
        await lookups.value
        XCTAssertTrue(try result.get(), message, line: line)
    }
}

/// The calls for many, one peer after the other, for the fake wallets that need nothing else of them.
extension PaykitContactsWallet {
    func keepPeers(peers: [Data]) async throws -> [PeerAnswer] {
        var answers: [PeerAnswer] = []
        for peer in peers {
            do {
                try await keepPeer(peer: peer)
                answers.append(PeerAnswer(peer: peer, error: nil))
            } catch {
                let error = error as? WalletError ?? .RetryLater(failure: PaykitFakeFailure(code: "transport"))
                answers.append(PeerAnswer(peer: peer, error: error))
            }
        }
        return answers
    }
}

/// The call that removes many, one peer after the other, for the fake wallets that need nothing else of it.
extension PaykitContactsWallet {
    func removePeers(peers: [Data]) async throws -> [PeerAnswer] {
        var answers: [PeerAnswer] = []
        for peer in peers {
            do {
                try await removeReply(peer: peer)
                try await removeKeptPeer(peer: peer)
                answers.append(PeerAnswer(peer: peer, error: nil))
            } catch let error as WalletError {
                answers.append(PeerAnswer(peer: peer, error: error))
            }
        }
        return answers
    }
}
