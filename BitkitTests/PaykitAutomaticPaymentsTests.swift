@testable import Bitkit
import BitkitCore
import Combine
import Foundation
import LDKNode
import os
import Paykit
import XCTest

final class PaykitAutomaticPaymentsTests: XCTestCase {
    private actor FakeWallet: PaykitAutomaticPaymentsWallet, PaykitFakeRequestReading, PaykitContactsWallet {
        private let hasUnjudgedMessage: @Sendable (Data) async throws -> Bool

        init(hasUnjudgedMessage: @escaping @Sendable (Data) async throws -> Bool = { _ in false }) {
            self.hasUnjudgedMessage = hasUnjudgedMessage
        }

        func hasUnjudgedMessageFrom(counterparty: Data) async throws -> Bool {
            try await hasUnjudgedMessage(counterparty)
        }

        private var views: [AllowanceView] = []
        private var listed: [OneTimeRequest] = []
        private var reconciledUsage: [Data: Result<AllowanceUsage?, Error>] = [:]
        private(set) var reconcileCalls = 0
        private var added: Set<Data> = []
        private var deleted: Set<Data> = []
        private var blocked: Set<Data> = []

        /// As in Paykit, their open requests read as blocked until they are unblocked.
        func block(peer: Data) {
            blocked.insert(peer)
            PaykitWalletReads.shared.expire()
        }

        func unblock(peer: Data) {
            blocked.remove(peer)
            PaykitWalletReads.shared.expire()
        }

        func delete(peer: Data) {
            deleted.insert(peer)
        }

        func addBack(peer: Data) {
            added.insert(peer)
            deleted.remove(peer)
            deletedElsewhere.remove(peer)
        }

        private var deletedElsewhere: Set<Data> = []

        /// Another phone deletes them: this wallet has them until it asks its server for the contacts.
        func deleteElsewhere(peer: Data) {
            deletedElsewhere.insert(peer)
        }

        private var unclear: Set<Data> = []

        /// Those of whom it can't tell whether it keeps them, as after a restore until it has read its contacts.
        func set(unclear: Set<Data>) {
            self.unclear = unclear
        }

        private var replied: Set<Data> = []

        /// Something was sent to `peer`, so they can answer it.
        func grantReply(to peer: Data) {
            replied.insert(peer)
        }

        private(set) var allowListReads = 0
        private var allowListError: WalletError?

        func set(allowListError: WalletError?) {
            self.allowListError = allowListError
        }

        private var whileListingContacts: (@Sendable () async -> Void)?

        /// `change` happens while the wallet lists its contacts the next time.
        func setWhileListingContacts(_ change: @escaping @Sendable () async -> Void) {
            whileListingContacts = change
        }

        func allowList() async throws -> AllowList {
            allowListReads += 1
            let change = whileListingContacts
            whileListingContacts = nil
            await change?()
            if let allowListError {
                throw allowListError
            }
            deleted.formUnion(deletedElsewhere)
            let kept = added.union(views.map(\.counterparty)).subtracting(deleted)
            let reply = ReplyGrant(origin: .app(appId: PaykitAutomaticPaymentsTests.appId), atMs: 1, lastUsedMs: nil)
            return AllowList(
                peers: kept.union(replied).map {
                    AllowedPeer(pubky: $0, kept: kept.contains($0), reply: replied.contains($0) ? reply : nil)
                },
                deny: Array(blocked), flagged: [], inviteCodes: []
            )
        }

        func keepPeer(peer: Data) async throws {
            addBack(peer: peer)
        }

        private var removalError: WalletError?

        /// No contact is removed from now on.
        func set(removalError: WalletError?) {
            self.removalError = removalError
        }

        private var whileRemoving: (@Sendable () async -> Void)?

        /// `change` happens after the wallet is told to remove a contact and before it has.
        func setWhileRemoving(_ change: @escaping @Sendable () async -> Void) {
            whileRemoving = change
        }

        func removeKeptPeer(peer: Data) async throws {
            await whileRemoving?()
            if let removalError {
                throw removalError
            }
            delete(peer: peer)
        }

        private var replyRemovalError: WalletError?

        func set(replyRemovalError: WalletError?) {
            self.replyRemovalError = replyRemovalError
        }

        func removeReply(peer: Data) async throws {
            if let replyRemovalError {
                throw replyRemovalError
            }
            replied.remove(peer)
        }

        func withdrawListFrom(recipient _: Data) async throws {}

        private var deletedNext: Data?

        /// The contact is deleted while the wallet is asked for the requests the next time.
        func deleteDuringNextRequests(peer: Data) {
            deletedNext = peer
        }

        private var afterRequests: (@Sendable () async -> Void)?
        private var whileAskedForContact: (@Sendable () async -> Void)?

        /// `change` happens while the wallet is asked whether it keeps someone, the first time after it is asked for the requests.
        func setWhileAskedForContact(_ change: @escaping @Sendable () async -> Void) {
            afterRequests = change
        }

        private var lookError: (peer: Data, error: WalletError)?

        /// The wallet can't tell whether it keeps `peer`.
        func failLooks(for peer: Data, with error: WalletError?) {
            lookError = error.map { (peer, $0) }
        }

        func keptPeer(peer: Data) async throws -> KeptPeer {
            let change = whileAskedForContact
            whileAskedForContact = nil
            await change?()
            if let lookError, lookError.peer == peer {
                throw lookError.error
            }
            guard !unclear.contains(peer) else { return .unknown }
            guard !blocked.contains(peer) else { return .blocked }
            return deleted.contains(peer) ? .notKept : .kept
        }

        func set(allowances: [AllowanceView]) {
            views = allowances
        }

        func set(reconciledUsage: Result<AllowanceUsage?, Error>, for record: Data) {
            self.reconciledUsage[record] = reconciledUsage
        }

        func reconcileAllowance(record: Data) async throws -> AllowanceUsage? {
            reconcileCalls += 1
            if let result = reconciledUsage[record] {
                return try result.get()
            }
            return AllowanceUsage(
                lifetime: "0",
                periods: [AllowancePeriodUsage(amount: "0", count: 0)],
                reserved: 0, spent: 0, released: 0
            )
        }

        /// `isTold` as by the read of the feed that brought them.
        func set(requests: [OneTimeRequest], isTold: Bool = true) {
            listed = requests
            if isTold {
                PaykitWalletReads.shared.expire()
            }
        }

        private var failsNextRead = false

        func failNextRead() {
            failsNextRead = true
        }

        /// What the lists leave out: the Allowances of these records, and as many requests.
        private var leftOut: (allowances: Set<UInt8>, requests: UInt64) = ([], 0)
        private var isLeftOutForGood = false
        private var awaitsKey = false
        /// Whether it listed all it holds, which it hasn't after a restore until it first read all from its server.
        private var isComplete = true
        private(set) var tellsOfOneWhileIncomplete = false

        func set(isComplete: Bool, tellsOfOne: Bool = false) {
            self.isComplete = isComplete
            tellsOfOneWhileIncomplete = tellsOfOne
            PaykitWalletReads.shared.expire()
        }

        func leaveOut(allowances: Set<UInt8> = [], requests: UInt64 = 0, awaitsKey: Bool = false, forGood: Bool = false) {
            leftOut = (allowances, requests)
            isLeftOutForGood = forGood
            self.awaitsKey = awaitsKey
            PaykitWalletReads.shared.expire()
        }

        func allowances() async throws -> AllowanceList {
            defer { listRead() }
            guard !failsNextRead else {
                failsNextRead = false
                throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy"))
            }
            guard !awaitsKey else { throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "value_awaits_key")) }
            let readable = views.filter { !leftOut.allowances.union(leftOutNext).contains($0.record[0]) }
            leftOutNext = []
            let missing = UInt64(views.count - readable.count)
            return AllowanceList(entries: readable, leftOut: missing, neverOpen: isLeftOutForGood ? missing : 0, complete: isComplete)
        }

        func appId() async throws -> Data {
            PaykitAutomaticPaymentsTests.appId
        }

        /// How often the whole list was asked for.
        private(set) var requestReads = 0

        func requests() async throws -> OneTimeRequestList {
            requestReads += 1
            return try await answerRequests()
        }

        func answerRequests() async throws -> OneTimeRequestList {
            defer { listRead() }
            if let afterRequests {
                whileAskedForContact = afterRequests
                self.afterRequests = nil
            }
            if let deletedNext {
                delete(peer: deletedNext)
                self.deletedNext = nil
            }
            let entries = listed.map { request in
                var request = request
                if request.status == .open, blocked.contains(request.id.payee) {
                    request.status = .blocked
                }
                return request
            }
            return OneTimeRequestList(entries: entries, leftOut: leftOut.requests, notLoaded: 0, complete: isComplete)
        }

        private var leftOutNext: Set<UInt8> = []

        /// Only the next list of the Allowances leaves out these records.
        func leaveOutNext(allowances: Set<UInt8>) {
            leftOutNext = allowances
        }

        private var arrivals: (lists: Int, allowances: [AllowanceView], requests: [OneTimeRequest])?

        /// What a read of the feed brings right after the Allowances and the requests were asked for `lists` times in all.
        func bring(after lists: Int, allowances: [AllowanceView], requests: [OneTimeRequest]) {
            arrivals = (lists, allowances, requests)
        }

        private func listRead() {
            guard let arrivals else { return }
            guard arrivals.lists == 1 else {
                self.arrivals?.lists -= 1
                return
            }
            self.arrivals = nil
            set(allowances: arrivals.allowances)
            set(requests: arrivals.requests)
        }
    }

    private struct Payment: Equatable {
        let request: RequestId
        let allowance: UInt8
        let sats: UInt64
    }

    /// The payments asked for, answered in turn and "paid" from then on. Each one with an outcome leaves its attempt in the
    /// payment journal, as the payment method does.
    private final class Payer: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [Payment] = []
        private var answers: [Result<PaykitPayResult?, Error>] = []
        private var nextJournalFailureReason: String?
        private var holdsNext = false
        private var held: CheckedContinuation<Void, Never>?
        private let store: PaykitMemoryJournalStore

        init(store: PaykitMemoryJournalStore) {
            self.store = store
        }

        var payments: [Payment] {
            lock.withLock { made }
        }

        func answer(_ results: Result<PaykitPayResult?, Error>...) {
            lock.withLock { answers += results }
        }

        func setNextJournalFailureReason(_ reason: String?) {
            lock.withLock { nextJournalFailureReason = reason }
        }

        private var holdingAllowance: UInt8?

        /// The Allowance Paykit holds, until nil.
        var heldAllowance: UInt8? {
            get { lock.withLock { holdingAllowance } }
            set { lock.withLock { holdingAllowance = newValue } }
        }

        func holdNext() {
            lock.withLock { holdsNext = true }
        }

        func waitUntilHeld() async {
            let end = ContinuousClock.now + .seconds(30)
            while lock.withLock({ held == nil }) {
                guard ContinuousClock.now < end else { return XCTFail("No payment began") }
                await Task.yield()
            }
        }

        func release() async {
            await waitUntilHeld()
            lock.withLock {
                defer { held = nil }
                return held
            }?.resume()
        }

        func pay(_ request: OneTimeRequest, _ record: Data, _ sats: UInt64) async throws -> PaykitPayResult? {
            let attemptId = "a\(payments.count + 1)"
            let answer: Result<PaykitPayResult?, Error> = lock.withLock {
                made.append(Payment(request: request.id, allowance: record[0], sats: sats))
                if holdingAllowance == record[0] {
                    return .success(.refused(code: "allowance_execution_held"))
                }
                return answers.isEmpty ? .success(.outcome(.paid(attemptId: attemptId, proofMessageId: nil))) : answers.removeFirst()
            }
            if lock.withLock({ holdsNext }) {
                await withCheckedContinuation { continuation in
                    lock.withLock {
                        holdsNext = false
                        held = continuation
                    }
                }
            }
            if case let .success(.outcome(outcome)) = answer {
                let state: PaykitMethodAttempt.State = switch PaykitOutcomeRank(outcome) {
                case .paid: .paid
                case .failed: .failed
                case .open, .needsCheck: .submitting
                }
                let recordedId: String = if case let .failed(failedId, _) = outcome {
                    failedId
                } else {
                    attemptId
                }
                var attempt = PaykitAutomaticPaymentsTests.attempt(recordedId, for: request.id, sats: sats, state: state)
                if case let .failed(_, reason) = outcome {
                    let journalReason = lock.withLock {
                        defer { nextJournalFailureReason = nil }
                        return nextJournalFailureReason
                    }
                    attempt.failureReason = journalReason ?? reason
                }
                try store.save(store.load() + [attempt])
            }
            return try answer.get()
        }
    }

    private static func attempt(
        _ id: String,
        for request: RequestId,
        allowance: String? = "01",
        sats: UInt64 = 1500,
        state: PaykitMethodAttempt.State
    ) -> PaykitMethodAttempt {
        var attempt = PaykitMethodAttempt(
            attemptId: id, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: PaykitBitcoin.amount(sats: sats).value,
            rail: .lightning, createdAtMs: 1
        )
        attempt.paysFor = PaykitIncomingRequest.ID(request: request).journalKey
        attempt.allowance = allowance
        attempt.state = state
        return attempt
    }

    private static let appId = Data(repeating: 7, count: 16)

    private var wallet: FakeWallet!
    private var store: PaykitMemoryJournalStore!
    private var payer: Payer!
    private var file: PaykitStateFile<PaykitAutomaticPaymentState>!
    private let told = OSAllocatedUnfairLock(initialState: [PaykitAllowanceEvent]())
    private let canPay = OSAllocatedUnfairLock(initialState: true)
    private let isEnabled = OSAllocatedUnfairLock(initialState: true)
    private let isAppActive = OSAllocatedUnfairLock(initialState: true)
    private let isSignedIn = OSAllocatedUnfairLock(initialState: true)
    private let isStoreLost = OSAllocatedUnfairLock(initialState: false)
    /// Whether the last read got to the end of the feed.
    private let isReadToEnd = OSAllocatedUnfairLock(initialState: true)
    private static let defaultsSuite = "PaykitAutomaticPaymentsTests"
    private static let owner = "owner"
    private static var deletedContacts: DeletedContacts {
        DeletedContacts(defaults: UserDefaults(suiteName: defaultsSuite) ?? .standard)
    }

    /// What happens as the app is asked the next time whether it is open.
    private let whileAskedIfOpen = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    /// What happens as the wallet is asked the next time whether it can pay.
    private let whileAskedToPay = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    /// The contacts of whom a message waits to be judged.
    private let unjudged = OSAllocatedUnfairLock(initialState: Set<Data>())
    /// What happens each time that is asked.
    private let whileAskedForMessages = OSAllocatedUnfairLock<(@Sendable (Data) async throws -> Void)?>(initialState: nil)
    /// How often what waits to be sent was asked to go out.
    private let asks = OSAllocatedUnfairLock(initialState: 0)
    /// How often a read of the feed was asked for.
    private let feedReads = OSAllocatedUnfairLock(initialState: 0)
    private let date = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    private let contactListsUrl = FileManager.default.temporaryDirectory.appendingPathComponent("contact-lists-\(UUID().uuidString).json")
    /// For no open wallet, so nothing is given out or sent.
    private lazy var contactLists: PaykitContactLists = {
        var sources = PaykitContactLists.Sources.live
        sources.enrollment = { nil }
        sources.isReady = { false }
        sources.sendQueued = {}
        return PaykitContactLists(sources: sources, file: PaykitContactListFile(url: contactListsUrl))
    }()

    override func setUp() {
        super.setUp()
        startAfresh()
    }

    private func startAfresh() {
        if let file {
            try? FileManager.default.removeItem(at: file.url)
        }
        wallet = newWallet()
        store = PaykitMemoryJournalStore()
        payer = Payer(store: store)
        file = PaykitStateFile(url: FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json"))
        told.withLock { $0 = [] }
        canPay.withLock { $0 = true }
        isEnabled.withLock { $0 = true }
        isAppActive.withLock { $0 = true }
        isSignedIn.withLock { $0 = true }
        isStoreLost.withLock { $0 = false }
        isReadToEnd.withLock { $0 = true }
        unjudged.withLock { $0 = [] }
        whileAskedForMessages.withLock { $0 = nil }
        UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file.url)
        try? FileManager.default.removeItem(at: contactListsUrl)
        UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite)
        super.tearDown()
    }

    private func newWallet() -> FakeWallet {
        FakeWallet { [unjudged, whileAskedForMessages] peer in
            try await whileAskedForMessages.withLock { $0 }?(peer)
            return unjudged.withLock { $0.contains(peer) }
        }
    }

    private func startOver() {
        try? FileManager.default.removeItem(at: file.url)
        wallet = newWallet()
        store = PaykitMemoryJournalStore()
        payer = Payer(store: store)
    }

    /// A new one on the same files is the app after a restart.
    private func service(
        file stateFile: PaykitStateFile<PaykitAutomaticPaymentState>? = nil,
        canPay ready: (@Sendable (UInt64) async -> Bool)? = nil,
        canPayWithFee: (@Sendable (UInt64) async -> Bool)? = nil,
        areSpendingRailsSettled: @escaping @Sendable () async -> Bool = { false },
        isBalanceConfirmedShort: @escaping @Sendable (UInt64) async -> Bool = { _ in false },
        paymentChecks: @escaping @Sendable () throws -> [PaykitPaymentCheck] = { [] },
        insufficientBalanceNotifier: PaykitAutomaticPayments.InsufficientBalanceNotifier = .noop,
        walletBusy: @escaping @Sendable () -> Bool = { false },
        allowanceChecked: @escaping @Sendable () -> Void = {},
        currentIdentity: @escaping @Sendable () -> String? = { PaykitAutomaticPaymentsTests.owner },
        isOwnKeyHeldBack: @escaping @Sendable () -> Bool = { PaykitSessionRefusal.isNotedForOwnPubky() },
        sleep: @escaping @Sendable (Duration) async -> Void = { _ in },
        whileAskingForWallet: @escaping @Sendable () -> Void = {},
        isWalletOpen: Bool = true,
        isNodeRunning: @escaping @Sendable () -> Bool = { true }
    ) -> PaykitAutomaticPayments {
        let (wallet, payer, told, canPay, isEnabled, isAppActive, date) = (wallet!, payer!, told, canPay, isEnabled, isAppActive, date)
        let (whileAskedToPay, whileAskedIfOpen) = (whileAskedToPay, whileAskedIfOpen)
        let (isSignedIn, isStoreLost) = (isSignedIn, isStoreLost)
        return PaykitAutomaticPayments(
            wallet: {
                whileAskingForWallet()
                return isWalletOpen ? wallet : nil
            },
            file: stateFile ?? file,
            journal: PaykitMethodJournal(store: store),
            isEnabled: { isEnabled.withLock { $0 } },
            isAppActive: {
                let change = whileAskedIfOpen.withLock { next in
                    defer { next = nil }
                    return next
                }
                change?()
                return isAppActive.withLock { $0 }
            },
            isSignedIn: { isSignedIn.withLock { $0 } },
            canPay: ready ?? { _ in
                let change = whileAskedToPay.withLock { next in
                    defer { next = nil }
                    return next
                }
                await change?()
                return canPay.withLock { $0 }
            },
            canPayWithFee: canPayWithFee,
            areSpendingRailsSettled: areSpendingRailsSettled,
            isBalanceConfirmedShort: isBalanceConfirmedShort,
            isNodeRunning: isNodeRunning,
            paymentChecks: paymentChecks,
            insufficientBalanceNotifier: insufficientBalanceNotifier,
            walletBusy: walletBusy,
            allowanceChecked: allowanceChecked,
            currentIdentity: currentIdentity,
            isStoreLost: { isStoreLost.withLock { $0 } },
            isOwnKeyHeldBack: isOwnKeyHeldBack,
            isListedDeleted: { Self.deletedContacts.contains($0, of: Self.owner) },
            wasReadToEnd: { [isReadToEnd] _ in isReadToEnd.withLock { $0 } },
            pay: { request, record, sats, isDue in
                try await PaykitAutomaticPayments.waitingWithoutNode(isNodeRunning: isNodeRunning) {
                    guard await isDue() else { return nil }
                    return try await payer.pay(request, record, sats)
                }
            },
            tell: { event in told.withLock { $0.append(event) } },
            sendQueued: { [asks] in asks.withLock { $0 += 1 } },
            readFeed: { [feedReads] in feedReads.withLock { $0 += 1 } },
            awaited: PaykitAwaitedPayments(limit: .seconds(60)),
            now: { date.withLock { $0 } },
            sleep: sleep
        )
    }

    /// The service after the reads that had the Allowances start, so what comes next is newer than they are.
    private func service(paying allowances: [AllowanceView]) async -> PaykitAutomaticPayments {
        let service = service()
        await wallet.set(allowances: allowances)
        await read([], by: service)
        await read([], by: service)
        return service
    }

    private func read(_ requests: [OneTimeRequest], by service: PaykitAutomaticPayments, isReconciled: Bool = true) async {
        let (gone, awaitingRead) = (service.goneAtMs, service.awaitingRead)
        await wallet.set(requests: requests)
        service.noteRead()
        await service.afterReceive(wallet, isReconciled: isReconciled, gone: gone, awaitingRead: awaitingRead).value
    }

    /// What a read of the feed does before it and as it ends.
    private func look(by service: PaykitAutomaticPayments) async {
        do {
            try await service.beginRead(of: wallet)
            service.endRead()
        } catch {
            XCTFail("No read: \(error)")
        }
    }

    private func peer(_ seed: UInt8 = 3) throws -> (publicKey: String, bytes: Data) {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try (publicKey, BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private func allowance(
        _ record: UInt8 = 1,
        of seed: UInt8 = 3,
        role: AllowanceRole = .allower,
        status: AllowanceStatus = .accepted,
        perPayment: UInt64 = 5000,
        monthly: UInt64 = 50000,
        consented: Bool = true,
        confirmationNeeded: Bool = false,
        resumeNeeded: Bool = false,
        paidSats: UInt64? = 0,
        blocked: Bool? = false
    ) throws -> AllowanceView {
        var view = try AllowanceView(
            record: Data([record]), counterparty: peer(seed).bytes, allowanceId: "a\(record)", role: role,
            terms: PaykitWalletAllowances.terms(perPaymentSats: perPayment, monthlySats: monthly), status: status, consented: consented,
            confirmationNeeded: confirmationNeeded, resumeNeeded: resumeNeeded, paidSats: paidSats
        )
        view.blocked = blocked
        return view
    }

    private func request(
        _ hash: UInt8 = 1,
        from seed: UInt8 = 3,
        amount: Amount = PaykitBitcoin.amount(sats: 1500),
        status: OneTimeRequestStatus = .open,
        held: PaymentRefusal? = nil,
        manualOnly: Bool = false,
        madeAt: UInt64? = nil,
        acceptedEndpointIdentifiers: [String]? = nil
    ) throws -> OneTimeRequest {
        var req = try OneTimeRequest(
            id: RequestId(payee: peer(seed).bytes, requestHash: Data(repeating: hash, count: 32)), record: Data([hash]), amount: amount,
            paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, createdAtMs: madeAt ?? nowMs, status: status, held: held,
            manualOnly: manualOnly, divergent: false, receipt: nil
        )
        req.acceptedEndpointIdentifiers = acceptedEndpointIdentifiers
        return req
    }

    private func request(_ hash: UInt8 = 1, sats: UInt64) throws -> OneTimeRequest {
        try request(hash, amount: PaykitBitcoin.amount(sats: sats))
    }

    /// Reads `request`, which is above what one payment may be, and has `change` happen before that is found.
    private func exceedOnePayment(
        _ request: OneTimeRequest, by service: PaykitAutomaticPayments, _ change: @escaping @Sendable () async -> Void
    ) async throws {
        // The wallet is asked about the earlier one first.
        whileAskedToPay.withLock { $0 = change }
        try await read([self.request(9), request], by: service)
    }

    /// Reads `request`, which Paykit refuses as the month is used up, and has `change` happen before that.
    private func useUpMonth(_ request: OneTimeRequest, by service: PaykitAutomaticPayments, _ change: () async -> Void) async {
        await tryPayment(of: request, by: service, endsIn: .refused(code: "allowance_limit"), change)
    }

    /// Reads `request`, whose payment `endsIn` that, and has `change` happen before.
    private func tryPayment(
        of request: OneTimeRequest, by service: PaykitAutomaticPayments, endsIn result: PaykitPayResult, _ change: () async -> Void
    ) async {
        payer.answer(.success(result))
        payer.holdNext()
        await wallet.set(requests: [request])
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()
        await change()
        await payer.release()
        await pass.value
    }

    private var nowMs: UInt64 {
        date.withLock { $0.paykitMs }
    }

    private func pass(minutes: Double) {
        date.withLock { $0 += minutes * 60 }
    }

    // MARK: What is paid

    /// Ring took back its approval of a pubky made in Bitkit, so nothing happens by the own key until it approves again.
    func testNothingIsPaidByItselfWhileARefusalIsNoted() async throws {
        try isolateKeychain(.pubkySecretKey, .paykitEnrollment, .paykitRingNote)
        let saved = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = saved }
        let secretKeyHex = String(repeating: "11", count: 32)
        try Keychain.upsert(key: .pubkySecretKey, data: Data(secretKeyHex.utf8))
        let pubky = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        var marker = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        marker.appId = Data([4])
        try KeychainPaykitEnrollmentStateStore().save(marker)
        try PaykitSessionRefusal.note()
        let service = try await service(paying: [allowance()])
        let request = try request()

        await read([request], by: service)
        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])

        PaykitSessionRefusal.forget()
        await read([request], by: service)

        XCTAssertEqual(payer.payments, [Payment(request: request.id, allowance: 1, sats: 1500)])
    }

    func testARequestTheAllowanceCoversIsPaidOnce() async throws {
        let service = try await service(paying: [allowance()])
        let request = try request()

        await read([request], by: service)
        await read([request], by: service)
        await read([request], by: self.service())

        XCTAssertEqual(payer.payments, [Payment(request: request.id, allowance: 1, sats: 1500)], "Also when its record still calls it open")
        XCTAssertEqual(told.withLock { $0 }, [], "The payment's outcome tells the user")
    }

    func testNothingIsPaidByAListReadBeforeTheRequestWasOver() async throws {
        let service = try await service(paying: [allowance()])
        for status in [OneTimeRequestStatus.cancelled, .paid, .rejected] {
            let request = try request()
            await wallet.set(requests: [request])
            let kept = try await PaykitWalletReads.shared.requests(of: wallet)
            XCTAssertEqual(kept.entries.map(\.status), [.open])

            try await wallet.set(requests: [self.request(status: status)], isTold: false)
            await service.afterReceive(wallet, isReconciled: true).value

            XCTAssertEqual(payer.payments, [], "The wallet itself is asked right before: \(status)")
        }
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    func testRequestsOlderThanTheAllowanceStayTheUsersForGood() async throws {
        let older = try request(1)
        await wallet.set(requests: [older])
        await self.service().afterReceive(wallet, isReconciled: true).value
        try await wallet.set(allowances: [allowance()])
        // What comes in the same read as an acceptance without a time can't be told apart from what came before it.
        let service = service()
        try await read([older, request(2)], by: service)
        try await read([older, request(2)], by: service)
        let newer = try request(3)
        try await read([older, request(2), newer], by: self.service())

        XCTAssertEqual(payer.payments.map(\.request), [newer.id])
    }

    func testRequestsThatCameWhileTheAppWasClosedArePaidAlsoAfterAReadThatFailed() async throws {
        _ = try await service(paying: [allowance()])
        let request = try request()
        await wallet.set(requests: [request])
        await wallet.failNextRead()
        let restarted = service()

        await restarted.afterReceive(wallet, isReconciled: true).value
        XCTAssertEqual(payer.payments, [])
        await restarted.afterReceive(wallet, isReconciled: true).value

        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    func testARequestMadeAfterTheAcceptanceIsPaidThoughBothCameWhileTheAppWasClosed() async throws {
        let acceptedAtMs: UInt64 = 1_800_000_000_000
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = acceptedAtMs
        await wallet.set(allowances: [accepted])
        let older = try request(1, madeAt: acceptedAtMs - 1)
        let (atOnce, newer, farAhead) = try (
            request(2, madeAt: acceptedAtMs), request(3, madeAt: acceptedAtMs + 1), request(4, madeAt: .max)
        )
        let paid = [atOnce.id, newer.id, farAhead.id]
        await wallet.set(requests: [older, atOnce, newer, farAhead])
        pass(minutes: 60)
        let service = service()

        let covered = await service.covered(among: [older, atOnce, newer, farAhead])
        XCTAssertEqual(covered, .init(waiting: Set(paid)), "None opens before the first pass")
        await service.afterReceive(wallet, isReconciled: true).value
        await self.service().afterReceive(wallet, isReconciled: true).value

        XCTAssertEqual(payer.payments.map(\.request), paid, "As in 3.2: the contact's own clock tells which came first")
    }

    func testARequestIsPaidOnceItsAllowanceCanBeReadAgain() async throws {
        for (isRestarted, awaitsKey) in [(false, false), (true, false), (false, true), (true, true)] {
            var service = try await service(paying: [allowance()])
            let request = try request()
            if isRestarted {
                service = self.service()
            }
            await wallet.leaveOut(allowances: [1], awaitsKey: awaitsKey)

            await read([request], by: service)
            let covered = await service.covered(among: [request])
            XCTAssertEqual(payer.payments, [])
            XCTAssertEqual(covered, .init(waiting: isRestarted ? [] : [request.id]), "It doesn't open on its own")

            await wallet.leaveOut()
            await read([request], by: service)
            XCTAssertEqual(payer.payments.map(\.request), [request.id], "restarted: \(isRestarted), waits for its key: \(awaitsKey)")
            startOver()
        }
    }

    func testNothingIsPaidOrForgottenByAListThatIsntComplete() async throws {
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        // The contact's clock is ahead, so only the note taken at the user's yes says that it was asked for before.
        let (older, newer) = try (request(1, madeAt: nowMs + 60000), request(2, madeAt: nowMs + 60000))
        try await wallet.set(allowances: [allowance(status: .proposed)])
        await wallet.set(requests: [older])
        let service = service()
        try await service.leaveOpenRequests()
        await wallet.set(allowances: [accepted])

        await wallet.set(isComplete: false)
        for listed in [[], [newer]] {
            await read(listed, by: service)
            XCTAssertEqual(payer.payments, [])
        }

        await wallet.set(isComplete: true)
        await read([older, newer], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [newer.id], "The other stays the user's to pay")
    }

    func testAfterARestartAnotherAllowanceOfTheContactDecidesOnlyWhileItMayPay() async throws {
        let others = try [
            (allowance(2, status: .ended), true), (allowance(2, role: .allowee), true),
            // While this one is paused, what its contact asks for is the user's.
            (allowance(2, confirmationNeeded: true), false),
        ]
        for (other, isPaid) in others {
            _ = try await service(paying: [allowance(), other])
            let (older, request) = try (request(1, madeAt: nowMs - 60000), request(2))
            let service = service()
            await wallet.leaveOut(allowances: [1])
            await read([older, request], by: service)
            XCTAssertEqual(payer.payments, [])

            await wallet.leaveOut()
            await read([older, request], by: service)
            await read([older, request], by: self.service())

            XCTAssertEqual(payer.payments.map(\.request), isPaid ? [request.id] : [], "\(other.status) as \(String(describing: other.role))")
            startOver()
        }
    }

    func testARequestIsTheUsersWhileTheOnlyAllowanceThatPaysItIsLeftOut() async throws {
        _ = try await service(paying: [allowance(), allowance(2, status: .ended)])
        let request = try request()
        let service = service()
        await wallet.leaveOut(allowances: [1])

        await read([request], by: service)
        await read([request], by: self.service())
        let covered = await service.covered(among: [request])
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(covered, .init(), "It shows like any other request")

        service.leaveToUser(request.id)
        await wallet.leaveOut()
        await read([request], by: service)
        await read([request], by: self.service())
        XCTAssertEqual(payer.payments, [], "The user pays it by hand, so nothing pays it a second time")
    }

    func testARequestSeenWhileTheAnswerToItsAllowanceWaitedStaysTheUsers() async throws {
        try await wallet.set(allowances: [allowance(status: .proposed)])
        let request = try request()
        await wallet.set(requests: [request])
        let service = service()
        await service.afterReceive(wallet, isReconciled: true, end: .deferred).value
        await service.payWaiting()?.value
        XCTAssertEqual(payer.payments, [])

        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = request.createdAtMs - 1
        await wallet.set(allowances: [accepted])
        await service.afterReceive(wallet, isReconciled: true).value

        XCTAssertEqual(payer.payments, [], "Its date doesn't tell that it was made after the acceptance")
    }

    func testAnAllowanceWhoseEndFailedPaysOnlyWhatIsAskedForLater() async throws {
        let service = try await service(paying: [allowance()])
        let older = try request(1)
        // No wallet is open, so its end fails in front of the user.
        let allowances = PaykitWalletAllowances(wallet: { nil }, automaticPayments: service, tell: { _ in }, storeChanged: {})
        do {
            try await allowances.end(XCTUnwrap(PaykitAllowance(allowance())))
            XCTFail("There was no wallet to end it")
        } catch {}

        pass(minutes: 1)
        await read([older], by: service)
        await read([older], by: service)
        pass(minutes: 1)
        let newer = try request(2)
        await read([older, newer], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [newer.id], "It starts anew")
    }

    func testARequestThatIsTheUsersStaysTheirsWhileRecordsAreLeftOut() async throws {
        var other = try allowance(2)
        other.counterparty = try peer(4).bytes
        let (older, blocked) = try (request(1), request(2, from: 4, status: .blocked))
        await wallet.set(requests: [older])
        await service().afterReceive(wallet, isReconciled: true).value

        // The contact's Allowance came after the request, which no list shows meanwhile. Another contact is blocked.
        other.blocked = true
        try await wallet.set(allowances: [allowance(), other, allowance(9)])
        await wallet.leaveOut(allowances: [9], requests: 1)
        let service = service()
        await read([blocked], by: service)
        other.blocked = false
        try await wallet.set(allowances: [allowance(), other])
        await wallet.leaveOut()
        try await read([older, request(2, from: 4)], by: service)

        XCTAssertEqual(payer.payments, [])
    }

    func testAnAllowanceThatEndedPaysNothingMoreThoughAnotherIsLeftOut() async throws {
        let service = try await service(paying: [allowance(1), allowance(2)])
        let request = try request()
        try await wallet.set(allowances: [allowance(1, status: .ended), allowance(2)])
        await wallet.leaveOut(allowances: [2])
        await read([], by: service)

        try await wallet.set(allowances: [allowance(1), allowance(2, status: .ended)])
        await wallet.leaveOut()
        await read([request], by: service)

        XCTAssertEqual(payer.payments, [], "One that pays again covers only what comes after")
    }

    func testWhatAContactAskedWhileBlockedStaysTheUsers() async throws {
        var (blocked, accepted) = try (allowance(blocked: true), allowance())
        blocked.acceptanceCreatedAtMs = 1
        accepted.acceptanceCreatedAtMs = 1
        let service = try await service(paying: [allowance()])
        await wallet.set(allowances: [blocked])
        try await read([request(status: .blocked)], by: service)

        await wallet.set(allowances: [accepted])
        try await read([request()], by: service)

        XCTAssertEqual(payer.payments, [])
    }

    func testARequestUnderAnAllowanceAnotherAppPaysOpensLikeAnyOther() async throws {
        for (executor, isPaid) in [(Data(repeating: 8, count: 16), false), (Self.appId, true)] {
            var allowance = try allowance()
            allowance.executorAppId = executor
            let service = await service(paying: [allowance])
            let request = try request()
            canPay.withLock { $0 = false }
            await read([request], by: service)
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(waiting: isPaid ? [request.id] : []))

            canPay.withLock { $0 = true }
            await read([request], by: service)
            XCTAssertEqual(payer.payments.count, isPaid ? 1 : 0)
            try? FileManager.default.removeItem(at: file.url)
            await wallet.set(requests: [])
        }
    }

    /// Its files go on beside a new app's store, while the Allowance was the old app's to pay under.
    func testAnAllowanceOfAStoreThatCantBeReadPaysNothingInTheNextApp() async throws {
        _ = try await service(paying: [allowance()])
        let state = try file.load()
        XCTAssertFalse(state.startedAtMs.isEmpty)
        var old = try allowance()
        old.executorAppId = Data(repeating: 8, count: 16)
        for listed in [[], [old]] {
            try file.save(state)
            await wallet.set(requests: [])
            let service = await service(paying: listed)
            let request = try request()

            await read([request], by: service)
            await read([request], by: service)

            XCTAssertEqual(payer.payments, [])
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(), "It is the user's to pay")
        }
    }

    func testARequestThatWaitedWhenTheUserAcceptedStaysTheirs() async throws {
        // By its contact's clock it was made after the acceptance.
        let waiting = try request(1, madeAt: nowMs + 60000)
        await wallet.set(requests: [waiting])
        try await wallet.set(allowances: [allowance(status: .proposed)])
        try await service().leaveOpenRequests()
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [accepted])

        let newer = try request(2)
        await read([waiting, newer], by: service())

        XCTAssertEqual(payer.payments.map(\.request), [newer.id])
    }

    func testARequestThatArrivesWithItsAllowanceAsTheUserAcceptsAnotherOneIsPaid() async throws {
        for lists in [1, 2] {
            var (offered, accepted) = try (allowance(1, status: .proposed), allowance(1))
            (offered.proposedHere, accepted.proposedHere) = (false, false)
            accepted.acceptanceCreatedAtMs = nowMs
            var other = try allowance(2)
            other.acceptanceCreatedAtMs = nowMs
            let service = await service(paying: [offered])
            pass(minutes: 1)
            let request = try request()
            await wallet.bring(after: lists, allowances: [offered, other], requests: [request])

            try await service.leaveOpenRequests()
            await wallet.set(allowances: [accepted, other])
            await read([request], by: service)
            await read([request], by: service)

            XCTAssertEqual(payer.payments.map(\.allowance), [2], "after \(lists)")
            startOver()
        }
    }

    func testARequestPaykitCouldntReadWhenTheUserAcceptedStaysTheirs() async throws {
        let acceptedAtMs: UInt64 = 1_800_000_000_000
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = acceptedAtMs
        let (older, newer) = try (request(1, madeAt: acceptedAtMs - 60000), request(2, madeAt: acceptedAtMs + 1))
        try await wallet.set(allowances: [allowance(status: .proposed)])
        await wallet.leaveOut(requests: 1)
        let service = service()
        try await service.leaveOpenRequests()
        await wallet.set(allowances: [accepted])
        await read([newer], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [newer.id])

        await wallet.leaveOut()
        await read([older, newer], by: service)
        let latest = try request(3)
        await read([older, newer, latest], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [newer.id, latest.id])
    }

    func testWhatCameWhileAutomaticPaymentsWerePausedStaysTheUsers() async throws {
        let service = try await service(paying: [allowance()])
        let paused = try request(1)
        try await wallet.set(allowances: [allowance(confirmationNeeded: true)])
        await read([paused], by: service)

        try await service.leaveOpenRequests(resuming: Data([1]))
        try await wallet.set(allowances: [allowance()])
        await service.payWaiting()?.value
        await read([paused], by: service)
        let newer = try request(2)
        await read([paused, newer], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [newer.id])
    }

    func testWhatWasAskedForDuringAPauseStaysTheUsersAlsoWhenItArrivesAfterTheResume() async throws {
        // Left out of the list at the resume, or not there yet. Once nothing could be read right after it.
        for (leftOut, failsToRead) in [(1, false), (0, false), (0, true)] as [(UInt64, Bool)] {
            var (running, paused) = try (allowance(), allowance(confirmationNeeded: true))
            (running.acceptanceCreatedAtMs, paused.acceptanceCreatedAtMs) = (nowMs, nowMs)
            let service = await service(paying: [running])
            await wallet.set(allowances: [paused])
            await read([], by: service)
            pass(minutes: 1)
            let during = try request(1)
            pass(minutes: 1)

            await wallet.leaveOut(requests: leftOut)
            try await service.leaveOpenRequests(resuming: running.record)
            await wallet.set(allowances: [running])
            if failsToRead {
                await wallet.failNextRead()
            }
            await service.payWaiting()?.value
            await read([], by: service)
            await read([], by: service)
            pass(minutes: 1)
            let after = try request(2)
            await wallet.leaveOut()
            await read([during, after], by: service)
            await read([during, after], by: self.service())

            XCTAssertEqual(payer.payments.map(\.request), [after.id], "left out: \(leftOut), not read after the resume: \(failsToRead)")
            let covered = await service.covered(among: [during])
            XCTAssertEqual(covered, .init(), "It opens like any other")
            startOver()
        }
    }

    func testAPauseNoReadSawEndsWithTheResumeToo() async throws {
        for isRestarted in [false, true] {
            var service = try await service(paying: [allowance()])
            pass(minutes: 1)
            let during = try request(1)
            pass(minutes: 1)

            try await service.leaveOpenRequests(resuming: Data([1]))
            if isRestarted {
                // The app ended right after Paykit heard the yes.
                service = self.service()
            }
            await read([], by: service)
            await read([], by: service)
            let after = try request(2)
            await read([during, after], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [after.id], "restarted: \(isRestarted)")
            startOver()
        }
    }

    /// Its date alone doesn't tell, as the contact's clock can be ahead.
    func testWhatTheServerStillHasWhenTheUserAcceptsOrResumesStaysTheirs() async throws {
        for (isResumed, isBeingRead) in [(false, false), (false, true), (true, false), (true, true)] {
            var (before, after) = try (allowance(status: .proposed), allowance())
            if isResumed {
                before = try allowance(confirmationNeeded: true)
            } else {
                (before.proposedHere, after.proposedHere) = (false, false)
                after.acceptanceCreatedAtMs = nowMs
            }
            let service = isResumed ? await service(paying: [after]) : service()
            await wallet.set(allowances: [before])
            await read([], by: service)
            feedReads.withLock { $0 = 0 }

            let awaitingRead = service.awaitingRead
            try await service.leaveOpenRequests(resuming: isResumed ? before.record : nil)
            await wallet.set(allowances: [after])
            await service.payWaiting()?.value
            XCTAssertEqual(feedReads.withLock { $0 }, 1, "Else the first request after it would come with the next read")
            if isBeingRead {
                await service.afterReceive(wallet, isReconciled: true, awaitingRead: awaitingRead).value
            }
            // As far ahead as a clock may be.
            let waiting = try request(1, madeAt: nowMs + 5 * 60000)
            await read([waiting], by: service)
            let covered = await service.covered(among: [waiting])
            XCTAssertEqual(covered, .init(), "It opens like any other")
            pass(minutes: 6)
            let newer = try request(2)
            await read([waiting, newer], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [newer.id], "resumed: \(isResumed), being read: \(isBeingRead)")
            XCTAssertEqual(feedReads.withLock { $0 }, 1, "Once for each start")
            startOver()
        }
    }

    /// What waits for something else, as a key, holds back no Allowance unless it is from its contact: what they asked for before can come
    /// with a later read then.
    func testAnAllowanceStartsAfterAReadToTheEndOfTheFeedUnlessAMessageOfItsContactWaits() async throws {
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        let unwritten = WalletReceiveReport(
            generation: 1, sequence: 1, stopped: false, more: false, heldCursor: nil, sendersAwaited: 0, events: [waiting], applied: [],
            heldMessages: WalletHeldMessages(released: 0, withdrawn: 0, stillHeld: nil), resends: 0, resendRefused: nil,
            recordsUnlisted: nil, scopeKeysAwaited: false, keyEpochsAwaited: [], accountGone: false,
            divergent: [], appRecordOwed: nil
        )
        let ends: [(name: String, end: PaykitFeedReadEnd, keepsBatches: Bool)] = [
            ("entries are held back", .incomplete, false), ("a message waits for another", .deferred, false),
            ("something is still to be written", PaykitFeedReadEnd(unwritten), unwritten.keepsBatches),
        ]
        for (name, end, keepsBatches) in ends {
            for waits in [false, true] {
                let name = "\(name), of the contact: \(waits)"
                feedReads.withLock { $0 = 0 }
                let service = service()
                var accepted = try allowance()
                accepted.proposedHere = false
                accepted.acceptanceCreatedAtMs = nowMs
                await wallet.set(allowances: [accepted])
                await read([], by: service)
                let payee = accepted.counterparty
                unjudged.withLock { $0 = waits ? [payee] : [] }
                // As far ahead as a clock may be.
                let shown = try request(1, madeAt: nowMs + 5 * 60000)
                await wallet.set(requests: [shown])
                let awaitingRead = service.awaitingRead
                XCTAssertEqual(Array(awaitingRead.keys), [accepted.record.hex], name)
                await service.afterReceive(
                    wallet, isReconciled: true, end: end, keepsBatches: keepsBatches, awaitingRead: awaitingRead
                ).value
                XCTAssertEqual(Array(service.awaitingRead.keys), waits ? [accepted.record.hex] : [], name)

                var older = [shown]
                if waits {
                    unjudged.withLock { $0 = [] }
                    try older.append(request(2, madeAt: nowMs + 5 * 60000))
                    await read(older, by: service)
                }
                pass(minutes: 6)
                let newer = try request(3)
                await read(older + [newer], by: service)
                XCTAssertEqual(payer.payments.map(\.request), [newer.id], name)
                XCTAssertEqual(feedReads.withLock { $0 }, 1, "\(name): asked for once")
                startOver()
            }
        }
    }

    /// Paykit shows a request whose record it couldn't write yet, and writes it later, as once there is room for it.
    func testARequestThatIsntRecordedAsAnAllowanceStartsStaysTheUsers() async throws {
        let service = service()
        var accepted = try allowance()
        accepted.proposedHere = false
        accepted.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [accepted])
        await read([], by: service)
        // As far ahead as a clock may be.
        let aheadMs = nowMs + 5 * 60000
        try await read([request(1, status: .unrecorded, madeAt: aheadMs)], by: service)
        XCTAssertEqual(service.awaitingRead, [:], "It started")

        pass(minutes: 6)
        try await read([request(1, status: .unrecorded, madeAt: aheadMs), request(2, status: .unrecorded)], by: service)
        XCTAssertEqual(payer.payments, [], "Paykit pays none before it is recorded")
        let (older, newer) = try (request(1, madeAt: aheadMs), request(2))
        await read([older, newer], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [newer.id])
    }

    /// What follows a read can follow it again, as once the node started.
    func testAnAllowanceThatStoppedSinceAReadDoesntStartWhenThatReadIsFollowedAgain() async throws {
        let contact = try peer()
        for isPaused in [true, false] {
            let service = service()
            let accepted = try allowance()
            try await wallet.set(allowances: [allowance(confirmationNeeded: true)])
            await read([], by: service)
            try await service.leaveOpenRequests(resuming: accepted.record)
            await wallet.set(allowances: [accepted])
            await service.payWaiting()?.value
            let awaitingRead = service.awaitingRead
            await read([], by: service)
            XCTAssertEqual(service.awaitingRead, [:], "It started")

            pass(minutes: 1)
            if isPaused {
                try await wallet.set(allowances: [allowance(confirmationNeeded: true)])
                try await service.leaveOpenRequests(resuming: accepted.record)
                await wallet.set(allowances: [accepted])
            } else {
                try await delete(contact, by: service)
                try await save(contact, by: service)
            }
            pass(minutes: 1)
            await service.payWaiting()?.value
            await service.afterReceive(wallet, isReconciled: true, awaitingRead: awaitingRead).value
            XCTAssertEqual(Array(service.awaitingRead.keys), [accepted.record.hex], "paused: \(isPaused)")
            // As far ahead as a clock may be.
            let waiting = try request(1, madeAt: nowMs + 5 * 60000)
            await read([waiting], by: service)
            pass(minutes: 6)
            let newer = try request(2)
            await read([waiting, newer], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [newer.id], "paused: \(isPaused)")
            startOver()
        }
    }

    /// Following a read again can take its place before anything followed it.
    func testAReadThatIsFollowedAgainStillStartsWhatWaitedForIt() async throws {
        let service = service()
        var accepted = try allowance()
        accepted.proposedHere = false
        accepted.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [accepted])
        await read([], by: service)
        let awaitingRead = service.awaitingRead
        await service.payWaiting()?.value
        for _ in 0 ..< 2 {
            await service.afterReceive(wallet, isReconciled: true, awaitingRead: awaitingRead).value
            XCTAssertEqual(service.awaitingRead, [:])
        }
        pass(minutes: 1)
        let request = try request(1)
        await read([request], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    /// Its date alone doesn't tell, as the contact's clock can be ahead.
    func testAnAllowanceGoesOnAfterAPauseOnlyOnceNoMessageOfItsContactWaitsToBeJudged() async throws {
        let running = try allowance()
        var service = await service(paying: [running])
        try await wallet.set(allowances: [allowance(confirmationNeeded: true)])
        await read([], by: service)
        unjudged.withLock { $0 = [running.counterparty] }
        try await service.leaveOpenRequests(resuming: running.record)
        await wallet.set(allowances: [running])
        await service.payWaiting()?.value
        let shown = try request(1, madeAt: nowMs + 60000)
        await read([shown], by: service)
        // As before another Allowance is accepted.
        try await service.leaveOpenRequests()
        await read([shown], by: service)
        service = self.service()
        await read([shown], by: service)
        let covered = await service.covered(among: [shown])
        XCTAssertEqual(covered, .init(), "It opens like any other")

        unjudged.withLock { $0 = [] }
        let judged = try request(2, madeAt: nowMs + 60000)
        await read([shown, judged], by: service)
        XCTAssertEqual(payer.payments, [])
        pass(minutes: 2)
        let after = try request(3)
        await read([shown, judged, after], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [after.id])
    }

    func testANewAllowanceStartsOnceNoMessageOfItsContactWaitsToBeJudgedAndWhatTheyAskedForTillThenStaysTheUsers() async throws {
        let handBacks = OSAllocatedUnfairLock(initialState: 0)
        let presenter = PaykitAutomaticPayments.handBacks.sink { handBacks.withLock { $0 += 1 } }
        defer { presenter.cancel() }
        // The message that waits can also be the answer to another Allowance.
        for (end, isRestarted) in [(.complete, false), (.complete, true), (.deferred, true)] as [(PaykitFeedReadEnd, Bool)] {
            handBacks.withLock { $0 = 0 }
            var accepted = try allowance()
            accepted.acceptanceCreatedAtMs = nowMs
            let payee = accepted.counterparty
            await wallet.set(allowances: [accepted])
            pass(minutes: 1)
            let shown = try request(1)
            await wallet.set(requests: [shown])
            var service = service()
            var covered = await service.covered(among: [shown])
            XCTAssertEqual(covered, .init(waiting: [shown.id]))

            unjudged.withLock { $0 = [payee] }
            await service.afterReceive(wallet, isReconciled: true, end: end).value
            if isRestarted {
                service = self.service()
            } else {
                await read([shown], by: service)
            }
            covered = await service.covered(among: [shown])
            XCTAssertEqual(covered, .init(), "The user pays it")
            XCTAssertEqual(handBacks.withLock { $0 }, 1, "It may open now")

            // From before the acceptance, by a clock that is ahead.
            unjudged.withLock { $0 = [] }
            let judged = try request(2, madeAt: nowMs + 60000)
            await read([shown, judged], by: service)
            await read([shown, judged], by: service)
            pass(minutes: 2)
            let after = try request(3)
            await read([shown, judged, after], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [after.id], "\(end), restarted: \(isRestarted)")
            startOver()
        }
    }

    func testWhatWaitedAfterTheLastReadStaysTheUsersThoughTheNextOneJudgesItBeforeAPassLooks() async throws {
        for (hasWaited, isRestarted) in [(true, false), (true, true), (false, false)] {
            var accepted = try allowance()
            accepted.acceptanceCreatedAtMs = nowMs
            let payee = accepted.counterparty
            await wallet.set(allowances: [accepted])
            var service = service()
            await look(by: service)
            if hasWaited {
                unjudged.withLock { $0 = [payee] }
            }
            if isRestarted {
                service = self.service()
            }
            await look(by: service)
            unjudged.withLock { $0 = [] }

            // As far ahead as a clock may be.
            let judged = try request(1, madeAt: nowMs + 5 * 60000)
            await read([judged], by: service)
            await read([judged], by: service)
            pass(minutes: 6)
            let after = try request(2)
            await read([judged, after], by: service)

            XCTAssertEqual(
                payer.payments.map(\.request), hasWaited ? [after.id] : [judged.id, after.id], "waited: \(hasWaited), restarted: \(isRestarted)"
            )
            startOver()
        }
    }

    /// A push wake reads the feed as well, while the app is closed.
    func testAnAllowanceTheUserAcceptedStartsAnewAlsoWhenTheAppEndedRightAfter() async throws {
        for isAcceptedHere in [true, false] {
            var accepted = try allowance()
            accepted.proposedHere = !isAcceptedHere
            accepted.acceptanceCreatedAtMs = nowMs
            await wallet.set(allowances: [accepted])
            let service = service()

            let judged = try request(1, madeAt: nowMs + 60000)
            await read([judged], by: service)
            await read([judged], by: service)
            pass(minutes: 2)
            let after = try request(2)
            await read([judged, after], by: service)

            XCTAssertEqual(payer.payments.map(\.request), isAcceptedHere ? [after.id] : [judged.id, after.id], "accepted here: \(isAcceptedHere)")
            startOver()
        }
    }

    func testWakeBeforeRestartDoesNotPayAnOlderRequestEvenWithAFastSenderClock() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        file = PaykitStateFile(url: directory.appendingPathComponent("automatic-payments.json"))
        let wake = PaykitWalletWake.missedAllowanceCheck(in: directory)
        var accepted = try allowance()
        accepted.proposedHere = true
        accepted.acceptanceCreatedAtMs = nowMs
        let earlier = try request(1, madeAt: nowMs + 5 * 60000)

        // The extension read the acceptance and the request. The first opening cannot see the Allowance yet.
        try Data().write(to: wake)
        await wallet.set(allowances: [accepted])
        await wallet.leaveOut(allowances: [1])
        await look(by: service())
        XCTAssertTrue(FileManager.default.fileExists(atPath: wake.path))

        // The stored request check fails, even though the next Allowance listing succeeds.
        await wallet.leaveOut()
        await wallet.set(requests: [earlier])
        await wallet.failNextRead()
        await look(by: service())
        XCTAssertTrue(FileManager.default.fileExists(atPath: wake.path))

        // A fresh process can see them both. It must leave the old request to the user even after another restart.
        await look(by: service())
        XCTAssertFalse(FileManager.default.fileExists(atPath: wake.path))
        let restarted = service()
        await read([earlier], by: restarted)
        await read([earlier], by: restarted)
        pass(minutes: 6)
        let later = try request(2)
        await read([earlier, later], by: restarted)
        XCTAssertEqual(payer.payments.map(\.request), [later.id])
    }

    func testOnlyASingleReadAloneCanClearAWake() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        file = PaykitStateFile(url: directory.appendingPathComponent("automatic-payments.json"))
        let marker = PaykitWalletWake.missedAllowanceCheck(in: directory)
        let payments = service()
        try PaykitWalletWake.markWake(at: marker)
        try await payments.beginRead(of: wallet, isOneRead: false)
        XCTAssertTrue(try file.load().hasMissedLook == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        await look(by: payments)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        payments.endRead()
        await look(by: payments)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testNotificationLeavesPotentialAllowancePaymentsForTheApp() throws {
        let offered = try allowance()
        let automatic = try request(1)
        let manual = try request(2, manualOnly: true)
        let other = try request(3, from: 4)
        let settled = try request(4, status: .paid)
        let requests = [automatic, manual, other, settled]

        func shown(_ allowances: AllowanceList) -> [RequestId] {
            PaykitWalletWake.notificationRequests(requests, allowances: allowances).map(\.id)
        }
        XCTAssertEqual(shown(AllowanceList(entries: [offered], leftOut: 0, neverOpen: 0, complete: true)), [manual.id, other.id, settled.id])
        XCTAssertEqual(shown(AllowanceList(entries: [], leftOut: 1, neverOpen: 0, complete: true)), [manual.id, settled.id])
        XCTAssertEqual(shown(AllowanceList(entries: [], leftOut: 0, neverOpen: 0, complete: false)), [manual.id, settled.id])
        XCTAssertEqual(shown(AllowanceList(entries: [], leftOut: 0, neverOpen: 0, complete: true)), requests.map(\.id))
    }

    /// What a read judged after a look that didn't see everything can be from before the acceptance.
    func testAfterALookBeforeAReadThatDidntCountANewAllowanceStartsAnew() async throws {
        enum Miss: CaseIterable {
            case leftOut, failed, besideAnotherRead, beforeAnotherRead
        }
        for miss in Miss.allCases {
            for looksAgain in [false, true] {
                var accepted = try allowance()
                accepted.acceptanceCreatedAtMs = nowMs
                let service = service()
                await look(by: service)
                await wallet.set(allowances: [accepted])
                switch miss {
                case .leftOut:
                    await wallet.leaveOut(allowances: [1])
                    await look(by: service)
                    await wallet.leaveOut()
                case .failed:
                    await wallet.failNextRead()
                    await look(by: service)
                case .besideAnotherRead:
                    await wallet.set(allowances: [])
                    try await service.beginRead(of: wallet)
                    try await service.beginRead(of: wallet)
                    await wallet.set(allowances: [accepted])
                    service.endRead()
                    service.endRead()
                case .beforeAnotherRead:
                    await wallet.set(allowances: [])
                    try await service.beginRead(of: wallet)
                    await wallet.set(allowances: [accepted])
                    try await service.beginRead(of: wallet)
                    service.endRead()
                    service.endRead()
                }
                if looksAgain {
                    await look(by: service)
                }

                // As far ahead as a clock may be.
                let judged = try request(1, madeAt: nowMs + 5 * 60000)
                await read([judged], by: service)
                await read([judged], by: service)
                pass(minutes: 6)
                let after = try request(2)
                await read([judged, after], by: service)
                XCTAssertEqual(payer.payments.map(\.request), [after.id], "\(miss), looks again: \(looksAgain)")

                // Once a look counted, the next one starts with its acceptance.
                await look(by: service)
                var next = try allowance(2)
                next.counterparty = try peer(4).bytes
                next.acceptanceCreatedAtMs = nowMs
                await wallet.set(allowances: [accepted, next])
                await look(by: service)
                pass(minutes: 1)
                let covered = try request(3, from: 4)
                await read([judged, after, covered], by: service)
                XCTAssertEqual(payer.payments.map(\.request), [after.id, covered.id], "\(miss), looks again: \(looksAgain)")
                startAfresh()
            }
        }
    }

    func testANewAllowanceStartsWithAPassThoughPaykitLeavesAnotherOneOutForGood() async throws {
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        try await wallet.set(allowances: [accepted, allowance(9)])
        await wallet.leaveOut(allowances: [9])
        let service = service()
        await look(by: service)
        pass(minutes: 1)
        let before = try request(1)
        try await service.beginRead(of: wallet)
        await read([before], by: service)
        let during = try request(2)
        await read([before, during], by: service)
        XCTAssertEqual(payer.payments, [], "Another read is under way")
        service.endRead()
        await read([before, during], by: service)
        pass(minutes: 1)
        await look(by: service)
        let after = try request(3)
        await read([before, during, after], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [after.id])
    }

    /// Else no look before a read would ever count.
    func testANewAllowanceStartsWithItsAcceptanceBesideOnePaykitNeverReads() async throws {
        for isLastingly in [true, false] {
            let unread = try allowance(9)
            await wallet.set(allowances: [unread])
            await wallet.leaveOut(allowances: [9], forGood: isLastingly)
            let service = service()
            await look(by: service)
            var accepted = try allowance()
            accepted.acceptanceCreatedAtMs = nowMs
            await wallet.set(allowances: [unread, accepted])
            await look(by: service)
            pass(minutes: 1)
            let first = try request(1)
            await read([first], by: service)

            XCTAssertEqual(payer.payments.map(\.request), isLastingly ? [first.id] : [], "for good: \(isLastingly)")
            startAfresh()
        }
    }

    func testAMessageFoundWaitingSinceAPassAskedKeepsItsAllowanceStoppedUntilTheNextOne() async throws {
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        let payee = accepted.counterparty
        await wallet.set(allowances: [accepted])
        let service = service()
        whileAskedForMessages.withLock { [wallet, unjudged, whileAskedForMessages] in
            $0 = { _ in
                whileAskedForMessages.withLock { $0 = nil }
                await wallet?.setWhileAskedForContact {
                    unjudged.withLock { $0 = [payee] }
                    await self.look(by: service)
                }
            }
        }
        await read([], by: service)
        XCTAssertEqual(unjudged.withLock { $0 }, [payee])

        unjudged.withLock { $0 = [] }
        // As far ahead as a clock may be.
        let judged = try request(1, madeAt: nowMs + 5 * 60000)
        await read([judged], by: service)
        pass(minutes: 6)
        let after = try request(2)
        await read([judged, after], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [after.id])
    }

    func testAnAcceptanceStillCheckedIsLookedAtToo() async throws {
        for hasWaited in [true, false] {
            var (checked, accepted) = try (allowance(status: .awaitingConflictCheck), allowance())
            (checked.acceptanceCreatedAtMs, accepted.acceptanceCreatedAtMs) = (nowMs, nowMs)
            await wallet.set(allowances: [checked])
            let service = service()
            let payee = checked.counterparty
            unjudged.withLock { $0 = hasWaited ? [payee] : [] }
            await look(by: service)
            unjudged.withLock { $0 = [] }
            await read([], by: service)
            await wallet.set(allowances: [accepted])

            // As far ahead as a clock may be.
            let judged = try request(1, madeAt: nowMs + 5 * 60000)
            await read([judged], by: service)
            await read([judged], by: service)
            pass(minutes: 6)
            let after = try request(2)
            await read([judged, after], by: service)

            XCTAssertEqual(payer.payments.map(\.request), hasWaited ? [after.id] : [judged.id, after.id], "waited: \(hasWaited)")
            startOver()
        }
    }

    /// As in a wipe, which removes the file.
    func testAClosedWalletDecidesAndWritesNothing() async throws {
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [accepted])
        whileAskedForMessages.withLock { $0 = { _ in throw WalletError.Closed } }
        let service = service()

        await look(by: service)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path), "before a read")
        await read([], by: service)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path), "in a pass")
    }

    func testAPassThatStopsWhileItAsksAboutMessagesLeavesTheStartOpen() async throws {
        for isClosing in [true, false] {
            var accepted = try allowance()
            accepted.acceptanceCreatedAtMs = nowMs
            await wallet.set(allowances: [accepted])
            let (service, request) = try (service(), request(1))
            whileAskedForMessages.withLock { [isStoreLost] in
                $0 = { _ in
                    // The wallet closes, or iOS takes its store.
                    if isClosing {
                        service.stop()
                    } else {
                        isStoreLost.withLock { $0 = true }
                    }
                    throw WalletError.Storage(failure: .Unavailable)
                }
            }
            await read([request], by: service)
            XCTAssertEqual(payer.payments, [])
            whileAskedForMessages.withLock { $0 = nil }
            isStoreLost.withLock { $0 = false }

            await read([request], by: self.service())

            XCTAssertEqual(payer.payments.map(\.request), [request.id], "closing: \(isClosing)")
            startOver()
        }
    }

    func testAnAllowanceWaitsForNoOtherContactsMessageAndOneThatPaysIsntAskedAbout() async throws {
        let asked = OSAllocatedUnfairLock(initialState: [Data]())
        whileAskedForMessages.withLock { $0 = { peer in asked.withLock { $0.append(peer) } } }
        let (payee, other) = try (peer().bytes, peer(4).bytes)
        unjudged.withLock { $0 = [other] }
        let service = try await service(paying: [allowance()])
        XCTAssertEqual(Set(asked.withLock { $0 }), [payee])
        asked.withLock { $0 = [] }

        // Paykit itself pays nothing by itself while one waits.
        unjudged.withLock { $0 = [payee] }
        let request = try request(1)
        await read([request], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [request.id])
        XCTAssertEqual(asked.withLock { $0 }, [])
    }

    func testAnAllowanceDoesntStartWhileItCantBeToldWhetherAMessageWaitsAndOthersPayOn() async throws {
        let service = try await service(paying: [allowance()])
        var other = try allowance(2)
        other.counterparty = try peer(4).bytes
        other.acceptanceCreatedAtMs = nowMs
        try await wallet.set(allowances: [allowance(), other])
        whileAskedForMessages.withLock { $0 = { _ in throw WalletError.Storage(failure: .Unavailable) } }
        let (request, waiting) = try (request(1), request(2, from: 4))
        await read([request, waiting], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [request.id])
        let covered = await service.covered(among: [waiting])
        XCTAssertEqual(covered, .init(), "The user pays it")

        whileAskedForMessages.withLock { $0 = nil }
        await read([request, waiting], by: service)
        pass(minutes: 1)
        let after = try self.request(3, from: 4)
        await read([request, waiting, after], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [request.id, after.id])
    }

    /// The feed is read beside a pass.
    func testWhatIsJudgedAsAnAllowanceGoesOnStaysTheUsers() async throws {
        let running = try allowance()
        let service = await service(paying: [running])
        unjudged.withLock { $0 = [running.counterparty] }
        try await service.leaveOpenRequests(resuming: running.record)
        unjudged.withLock { $0 = [] }
        let judged = try request(1, madeAt: nowMs + 60000)
        let asks = OSAllocatedUnfairLock(initialState: 0)
        whileAskedForMessages.withLock { [wallet] in
            $0 = { _ in
                asks.withLock { $0 += 1 }
                await wallet?.set(requests: [judged])
            }
        }
        await service.payWaiting()?.value
        await read([judged], by: service)

        XCTAssertEqual(asks.withLock { $0 }, 2, "Once in each pass until it starts")
        XCTAssertEqual(payer.payments, [])
    }

    func testAContactWhoWasDeletedIsPaidAgainOnlyOnceSavedAndNoMessageOfTheirsWaitsToBeJudged() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        try await delete(contact, by: service)
        await wallet.grantReply(to: contact.bytes)
        pass(minutes: 1)
        let whileDeleted = try request(1)
        await read([whileDeleted], by: service)
        XCTAssertEqual(payer.payments, [], "No message waits, but they are deleted")

        unjudged.withLock { $0 = [contact.bytes] }
        try await save(contact, by: service)
        await read([whileDeleted], by: service)
        pass(minutes: 1)
        let whileWaiting = try request(2)
        await read([whileDeleted, whileWaiting], by: service)
        XCTAssertEqual(payer.payments, [], "They are a contact, but a message waits")

        unjudged.withLock { $0 = [] }
        pass(minutes: 1)
        await read([whileDeleted, whileWaiting], by: service)
        XCTAssertEqual(payer.payments, [], "It starts only now")
        pass(minutes: 1)
        let after = try request(3)
        await read([whileDeleted, whileWaiting, after], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [after.id])
    }

    func testAnAllowanceDoesntStartWithAContactDeletedWhileTheirMessagesAreAskedAbout() async throws {
        let contact = try peer()
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [accepted])
        let service = service()
        let contacts = contacts(service)
        whileAskedForMessages.withLock { [wallet] in
            $0 = { _ in
                try Self.deletedContacts.add(contact.publicKey, of: Self.owner)
                try await contacts.removeContact(publicKey: contact.publicKey)
                await wallet?.grantReply(to: contact.bytes)
            }
        }

        try await read([request()], by: service)

        XCTAssertEqual(payer.payments, [])
    }

    func testWhatWasAskedForBeforeTheAcceptanceStaysTheUsersAlsoWhenItArrivesLater() async throws {
        for isAcceptedHere in [true, false] {
            let older = try request(1)
            pass(minutes: 1)
            let service = service()
            if isAcceptedHere {
                try await wallet.set(allowances: [allowance(status: .proposed)])
                try await service.leaveOpenRequests()
            }
            var accepted = try allowance()
            accepted.acceptanceCreatedAtMs = nowMs
            await wallet.set(allowances: [accepted])
            let rightAfter = try request(2)
            pass(minutes: 1)
            await read([rightAfter], by: service)
            await read([older, rightAfter], by: service)
            await read([older, rightAfter], by: self.service())

            XCTAssertEqual(payer.payments.map(\.request), [rightAfter.id], "accepted on this phone: \(isAcceptedHere)")
            let covered = await service.covered(among: [older])
            XCTAssertEqual(covered, .init(), "It opens like any other")
            startOver()
        }
    }

    func testAnAllowanceKeepsItsStartWhileItsAcceptanceIsCheckedAgain() async throws {
        var (paused, accepted, checked) = try (
            allowance(confirmationNeeded: true), allowance(), allowance(status: .awaitingConflictCheck)
        )
        (paused.acceptanceCreatedAtMs, accepted.acceptanceCreatedAtMs, checked.acceptanceCreatedAtMs) = (nowMs, nowMs, nowMs)
        let service = await service(paying: [paused])
        pass(minutes: 1)
        let during = try request(1)
        pass(minutes: 1)
        await wallet.set(allowances: [accepted])
        await read([], by: service)
        await read([], by: service)

        await wallet.set(allowances: [checked])
        await read([], by: service)
        await wallet.set(allowances: [accepted])
        let after = try request(2)
        await read([during, after], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [after.id])
    }

    /// The feed is read beside a pass.
    func testARequestThatArrivesWithItsAllowanceBetweenTheListsOfAPassIsPaid() async throws {
        for (before, lists) in [(false, 1), (false, 2), (false, 3), (true, 1), (true, 2), (true, 3)] {
            startOver()
            var (earlier, accepted) = try (allowance(1), allowance(2, perPayment: 1500))
            (earlier.acceptanceCreatedAtMs, accepted.acceptanceCreatedAtMs) = (nowMs, nowMs)
            earlier.counterparty = try peer(4).bytes
            pass(minutes: 1)
            let request = try request()
            let service = service()
            await wallet.set(allowances: before ? [earlier] : [])
            await wallet.bring(after: lists, allowances: before ? [earlier, accepted] : [accepted], requests: [request])

            // The last pass is the one of the read that brought them.
            for _ in 1 ... 3 {
                await service.afterReceive(wallet, isReconciled: true).value
            }

            XCTAssertEqual(payer.payments, [Payment(request: request.id, allowance: 2, sats: 1500)], "Another one starts: \(before), after \(lists)")
        }
    }

    func testWhatWasAskedForWhileAllowancesWereOffStaysTheUsersAlsoWhenItArrivesLater() async throws {
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        let service = await service(paying: [accepted])
        isEnabled.withLock { $0 = false }
        await read([], by: service)
        pass(minutes: 1)
        let during = try request(1)
        pass(minutes: 1)

        isEnabled.withLock { $0 = true }
        await read([], by: service)
        await read([], by: service)
        let after = try request(2)
        await read([during, after], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [after.id])
    }

    func testWhatWasAskedForWhileAllowancesWereOffStaysTheUsersAlsoWhenNothingWasReadMeanwhile() async throws {
        for isAcceptedBefore in [true, false] {
            var accepted = try allowance()
            accepted.acceptanceCreatedAtMs = nowMs
            let service = await service(paying: isAcceptedBefore ? [accepted] : [])
            service.noteSwitch()
            isEnabled.withLock { $0 = false }
            pass(minutes: 1)
            let during = try request(1)
            pass(minutes: 1)

            service.noteSwitch()
            isEnabled.withLock { $0 = true }
            let after = try request(2)
            pass(minutes: 1)
            // Turning on what is on already changes nothing.
            service.noteSwitch()
            await wallet.set(allowances: [accepted])
            await read([during, after], by: self.service())

            XCTAssertEqual(payer.payments.map(\.request), [after.id], "The acceptance was read before: \(isAcceptedBefore)")
            let covered = await service.covered(among: [during])
            XCTAssertEqual(covered, .init(), "It opens like any other")
            startOver()
        }
    }

    func testOnlyOpenBitcoinRequestsAnActiveAllowanceCoversArePaid() async throws {
        let left = try [
            request(1, from: 4),
            request(2, amount: PaykitUsdt.amount(units: 1_000_000)),
            request(3, amount: Amount(asset: PaykitBitcoin.asset, value: "0.000000015")),
            request(4, manualOnly: true),
            request(5, held: PaykitFakeRefusal(.attemptFailed)),
            request(6, status: .cancelled),
            request(7, status: .expired),
            request(8, status: .mayBePaid),
            request(9, status: .paid),
        ]
        let service = try await service(paying: [allowance()])
        await read(left, by: service)
        XCTAssertEqual(payer.payments, [])

        let blocked = try allowance(blocked: true)
        for unpaying in try [allowance(role: .allowee), allowance(status: .ended), allowance(status: .proposed), blocked] {
            let service = await self.service(paying: [unpaying])
            try await read([request(10)], by: service)
        }
        XCTAssertEqual(payer.payments, [])
    }

    func testARequestUnderLimitsBitkitCantShowComesToTheUserLikeAnyOther() async throws {
        var other = try allowance()
        other.terms?.lifetimeAmountLimit = PaykitBitcoin.amount(sats: 100_000)
        let service = await service(paying: [other])
        let request = try request()

        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(told.withLock { $0 }, [], "No limit was reached")
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "Neither hidden nor waiting")
    }

    func testADeletedContactIsNeverPaidAutomatically() async throws {
        canPay.withLock { $0 = false }
        let service = try await service(paying: [allowance()])
        let waiting = try request(1)
        await read([waiting], by: service)

        try await wallet.delete(peer: peer().bytes)
        canPay.withLock { $0 = true }
        try await read([waiting, request(2)], by: service)

        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [waiting])
        XCTAssertEqual(covered, .init())
    }

    func testAContactDeletedWhileTheRequestIsLookedAtAgainIsntPaid() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try peer().bytes
        try await wallet.set(allowances: [allowance()])
        // Asked for in a pass, and once more as the payment's turn comes.
        let service = service(canPay: { _ in
            await wallet.deleteDuringNextRequests(peer: contact)
            return true
        })
        await read([], by: service)
        await read([], by: service)

        try await read([request()], by: service)

        let kept = try await wallet.keptPeer(peer: contact)
        XCTAssertEqual(kept, .notKept)
        XCTAssertEqual(payer.payments, [])
    }

    /// What Paykit tells of it right before the payment counts, also when no read of the feed has told the lists.
    func testARequestThatChangedSinceItsPassBeganIsntPaid() async throws {
        let statuses: [OneTimeRequestStatus] = [
            .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid, .rejected, .cancelled, .expired, .held, .unrecorded, .blocked,
            .divergent, .other,
        ]
        var changes: [(name: String, changed: OneTimeRequest?)] = try statuses.map { try ("\($0)", request(2, status: $0)) }
        changes += try [
            ("declined here", request(2, manualOnly: true)), ("held", request(2, held: PaykitFakeRefusal(.attemptFailed))),
            ("Paykit can't open it", nil),
        ]
        for (name, changed) in changes {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = try await service(paying: [allowance()])
            let first = try request(1)
            payer.holdNext()
            try await wallet.set(requests: [first, request(2)])
            let pass = service.afterReceive(wallet, isReconciled: true)
            await payer.waitUntilHeld()
            let lists = await wallet.requestReads

            await wallet.set(requests: [first] + [changed].compactMap(\.self), isTold: false)
            await payer.release()
            await pass.value

            XCTAssertEqual(payer.payments.map(\.request), [first.id], name)
            let after = await wallet.requestReads
            XCTAssertEqual(after, lists, "\(name): one request is checked without the others")
        }
    }

    /// Paykit tells of a request it held although others can be missing: after a provider loss, and once another phone goes on with the
    /// wallet, also before Bitkit has heard of that.
    func testNothingIsPaidWhileRecordsCanBeMissingThoughTheRequestReadsAsOpen() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        for (tellsOfOne, isPaused) in [(false, false), (true, false), (true, true)] {
            startAfresh()
            PaykitWalletPause.shared.set(false)
            let service = try await service(paying: [allowance()])
            let requests = try [request(1), request(2)]
            payer.holdNext()
            await wallet.set(requests: requests)
            let pass = service.afterReceive(wallet, isReconciled: true)
            await payer.waitUntilHeld()

            await wallet.set(isComplete: false, tellsOfOne: tellsOfOne)
            PaykitWalletPause.shared.set(isPaused)
            let alone = try? await wallet.requestNow(requests[1].id)
            XCTAssertEqual(alone?.status, tellsOfOne ? .open : nil)
            await payer.release()
            await pass.value
            XCTAssertEqual(payer.payments.map(\.request), [requests[0].id], "told of one: \(tellsOfOne), paused: \(isPaused)")
            XCTAssertEqual(told.withLock { $0 }, [])

            await wallet.set(isComplete: true)
            PaykitWalletPause.shared.set(false)
            await read(requests, by: service)
            XCTAssertEqual(payer.payments.map(\.request), requests.map(\.id))
        }
    }

    /// Another Allowance that pays the request can be among what is missing.
    func testNoLimitIsToldWhileAllowancesCanBeMissingThoughTheRequestReadsAsOpen() async throws {
        for sats in [6000, 1500] as [UInt64] {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = try await service(paying: [allowance()])
            let request = try request(sats: sats)

            if sats == 6000 {
                try await exceedOnePayment(request, by: service) { await wallet.set(isComplete: false, tellsOfOne: true) }
            } else {
                await useUpMonth(request, by: service) { await wallet.set(isComplete: false, tellsOfOne: true) }
            }
            let alone = try await wallet.requestNow(request.id)
            XCTAssertEqual(alone?.status, .open)
            XCTAssertEqual(told.withLock { $0 }, [], "\(sats) sats")
            XCTAssertFalse(try file.load().manualRequests.contains(request.id.key), "\(sats) sats")

            await wallet.set(isComplete: true)
            payer.answer(.success(.refused(code: "allowance_limit")))
            await read([request], by: service)
            XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: peer().publicKey, sats: sats)])
        }
    }

    func testTheWholeListIsReadAsOftenForSeveralRequestsAsForOne() async throws {
        let wallet = try XCTUnwrap(wallet)
        let service = try await service(paying: [allowance()])
        func listReads(for requests: [OneTimeRequest]) async -> Int {
            let before = await wallet.requestReads
            await read(requests, by: service)
            return await wallet.requestReads - before
        }

        let forOne = try await listReads(for: [request(1)])
        let forSeveral = try await listReads(for: [request(2), request(3), request(4)])
        XCTAssertEqual(payer.payments.count, 4)
        XCTAssertEqual(forSeveral, forOne)

        let aboveTheLimit = try await listReads(for: [request(5, sats: 6000), request(6, sats: 7000)])
        XCTAssertEqual(told.withLock { $0 }.count, 2)
        XCTAssertEqual(aboveTheLimit, forOne)
    }

    /// Only a pass notes that Allowances stopped, and the contact can be back before the next one.
    func testTheAllowancesOfAContactRemovedDuringAPassStartAnewOnceTheyAreBack() async throws {
        let contact = try peer().bytes
        let moments = ["above a payment's limit", "the month is used up", "as the payment's turn comes", "one above the limit is canceled"]
        for (index, name) in moments.enumerated() {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = try await service(paying: [allowance()])
            let request = try request(sats: index == 0 ? 6000 : 1500)

            switch index {
            case 0: try await exceedOnePayment(request, by: service) { await wallet.delete(peer: contact) }
            case 1: await useUpMonth(request, by: service) { await wallet.delete(peer: contact) }
            case 3:
                // The other one waits until the wallet can pay it, so only this one asks about the contact.
                let above = try self.request(3, sats: 6000)
                let canceled = try self.request(3, amount: above.amount, status: .cancelled)
                canPay.withLock { $0 = false }
                whileAskedToPay.withLock { $0 = {
                    await wallet.delete(peer: contact)
                    await wallet.set(requests: [request, canceled])
                } }
                await read([request, above], by: service)
                canPay.withLock { $0 = true }
            default:
                whileAskedToPay.withLock { $0 = { await wallet.deleteDuringNextRequests(peer: contact) } }
                await read([request], by: service)
            }
            let kept = try await wallet.keptPeer(peer: contact)
            XCTAssertEqual(kept, .notKept, name)
            let paidBefore = payer.payments.count
            XCTAssertEqual(paidBefore, index == 1 ? 1 : 0, name)
            XCTAssertEqual(told.withLock { $0 }, [], "\(name): nothing is told of a contact who is gone")
            XCTAssertFalse(try file.load().manualRequests.contains(request.id.key), name)

            await wallet.addBack(peer: contact)
            pass(minutes: 1)
            await read([request], by: service)
            await read([request], by: service)
            let later = try self.request(2)
            await read([request, later], by: service)

            XCTAssertEqual(payer.payments.dropFirst(paidBefore).map(\.request), [later.id], "\(name): only what was asked for since")
            XCTAssertEqual(told.withLock { $0 }, [], name)
        }
    }

    /// A block doesn't start a pass. The contact's requests are open again once they are unblocked, and Paykit goes on with the
    /// Allowances by itself.
    func testTheAllowancesOfAContactBlockedDuringAPaymentStartAnewOnceTheyAreUnblocked() async throws {
        let contact = try peer().bytes
        let ends: [PaykitPayResult] = [
            .refused(code: "allowance_limit"), .refused(code: "counterparty_blocked"), .refused(code: "blocked"),
            .refused(code: "held_from_automatic"), .refused(code: "destination_changed"), .refused(code: "read_again"),
            .outcome(.paid(attemptId: "a1", proofMessageId: nil)), .mayBePaid, .unknown,
        ]
        for end in ends {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = try await service(paying: [allowance()])
            let (request, older) = try (request(), request(2))

            await tryPayment(of: request, by: service, endsIn: end) { await wallet.block(peer: contact) }
            XCTAssertEqual(payer.payments.map(\.request), [request.id], "\(end)")
            XCTAssertEqual(told.withLock { $0 }, [], "\(end): nothing is told of a contact who is blocked")

            await wallet.unblock(peer: contact)
            pass(minutes: 1)
            await read([request, older], by: service)
            await read([request, older], by: service)
            let later = try self.request(3)
            await read([request, older, later], by: service)

            XCTAssertEqual(payer.payments.dropFirst().map(\.request), [later.id], "\(end): only what was asked for since")
            XCTAssertEqual(told.withLock { $0 }, [], "\(end)")
        }
    }

    /// No pass has to run while the contact is gone.
    func testTheAllowancesOfAContactSavedAgainStartAnew() async throws {
        let contact = try peer()
        for (name, isGone) in [("deleted", true), ("blocked", true), ("saved again without being gone", false)] {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = try await service(paying: [allowance()])
            await read([], by: service)
            let older = try request()

            switch name {
            case "deleted": await wallet.delete(peer: contact.bytes)
            case "blocked": await wallet.block(peer: contact.bytes)
            default: break
            }
            try await contacts(service).saveContact(publicKey: contact.publicKey)
            let kept = try await wallet.keptPeer(peer: contact.bytes)
            XCTAssertEqual(kept, .kept, name)

            pass(minutes: 1)
            await read([older], by: service)
            await read([older], by: service)
            let later = try request(2)
            await read([older, later], by: service)

            XCTAssertEqual(payer.payments.map(\.request), isGone ? [later.id] : [older.id, later.id], "\(name): what was asked for before")
        }
    }

    /// The app may just have started, and Paykit then waits for the key of the Allowance.
    func testAnAllowancePaykitCantReadAsItsContactIsSavedAgainStartsAnew() async throws {
        for (isBlocked, awaitsKey) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "blocked: \(isBlocked), waits for its key: \(awaitsKey)"
            startAfresh()
            _ = try await service(paying: [allowance()])
            let older = try request()
            let service = service()
            await wallet.leaveOut(allowances: [1], awaitsKey: awaitsKey)
            try await leave(blocked: isBlocked)

            try await contacts(service).saveContact(publicKey: peer().publicKey)
            try await assertOnlyNewRequestsArePaid(older, by: service, name)
        }
    }

    /// Paykit lists nothing before it has all records, as in a wallet that was just restored. Nothing is forgotten until then, also
    /// when the user answers another Allowance meanwhile.
    func testTheAllowancesOfAContactSavedAgainStartAnewThoughPaykitHasntListedThemYet() async throws {
        _ = try await service(paying: [allowance()])
        let older = try request()
        let service = service()
        try await leave(blocked: false)
        try await contacts(service).saveContact(publicKey: peer().publicKey)
        let noted = try file.load()

        for resuming in [nil, Data([9])] {
            await wallet.failNextRead()
            await read([older], by: service)
            await wallet.failNextRead()
            do {
                try await service.leaveOpenRequests(resuming: resuming)
                XCTFail("The user's yes would be given")
            } catch {}
            let state = try file.load()
            XCTAssertEqual(state.goneAtMs, noted.goneAtMs)
            XCTAssertEqual(state.startedAtMs, noted.startedAtMs)
            XCTAssertEqual(state.manualRequests, noted.manualRequests)
        }

        try await assertOnlyNewRequestsArePaid(older, by: service)
    }

    /// An Allowance the contact accepted before they were deleted and saved again, and that the wallet doesn't list yet, with a
    /// request from in between.
    private func acceptUnlisted(by service: PaykitAutomaticPayments) async throws -> (allowance: AllowanceView, older: OneTimeRequest) {
        let contact = try peer()
        var accepted = try allowance()
        accepted.acceptanceCreatedAtMs = nowMs
        pass(minutes: 10)
        let older = try request()
        pass(minutes: 10)
        try await delete(contact, by: service)
        try await save(contact, by: service)
        return (accepted, older)
    }

    private func assertGoneIsKept(_ name: String = "", line: UInt = #line) throws {
        XCTAssertEqual(try file.load().goneAtMs?.keys.sorted(), try [peer().bytes.hex], name, line: line)
    }

    /// As one whose proposal got no answer, or that another phone or the contact sent.
    func testAnAllowanceThatIsListedLateStartsAnewUnlessTheReadsBeforeBroughtAllThereIs() async throws {
        let ends: [(name: String, end: PaykitFeedReadEnd, keepsBatches: Bool)] = [
            ("something is still to be sent", .incomplete, true), ("entries are held back", .incomplete, false),
            ("a message waits for another", .deferred, false),
        ]
        for (name, end, keepsBatches) in ends {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = service()
            let (allowance, older) = try await acceptUnlisted(by: service)

            let gone = service.goneAtMs
            await service.afterReceive(wallet, isReconciled: true, end: end, keepsBatches: keepsBatches, gone: gone).value
            await service.payWaiting()?.value
            try assertGoneIsKept(name)

            await wallet.set(allowances: [allowance])
            try await assertOnlyNewRequestsArePaid(older, by: service, name)
        }
    }

    func testAnAllowanceThatIsListedLateStartsAnewWhenItsContactWasGoneDuringTheReadBefore() async throws {
        let contact = try peer()
        for wasGoneBefore in [false, true] {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = service()
            if wasGoneBefore {
                try await delete(contact, by: service)
                try await save(contact, by: service)
                pass(minutes: 1)
            }
            let gone = service.goneAtMs
            let (allowance, older) = try await acceptUnlisted(by: service)

            await service.afterReceive(wallet, isReconciled: true, gone: gone).value
            try assertGoneIsKept("gone before: \(wasGoneBefore)")

            await wallet.set(allowances: [allowance])
            try await assertOnlyNewRequestsArePaid(older, by: service, "gone before: \(wasGoneBefore)")
        }
    }

    /// Their yes can come before any read, after one that didn't bring all, or before a pass that follows one that did.
    func testTheUsersYesToAnotherAllowanceForgetsNobodyWhoIsBack() async throws {
        let ends: [(name: String, end: PaykitFeedReadEnd?)] = [
            ("not read yet", nil), ("a message waits for another", .deferred), ("read", .complete),
        ]
        for (name, end) in ends {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            var service = service()
            if end == .complete {
                await service.afterReceive(wallet, isReconciled: true, gone: service.goneAtMs).value
            }
            let (allowance, older) = try await acceptUnlisted(by: service)
            if end == nil {
                service = self.service()
            } else if end == .deferred {
                await service.afterReceive(wallet, isReconciled: true, end: .deferred, gone: service.goneAtMs).value
            }

            try await service.leaveOpenRequests(resuming: Data([9]))
            try assertGoneIsKept(name)

            await wallet.set(allowances: [allowance])
            try await assertOnlyNewRequestsArePaid(older, by: service, name)
        }
    }

    func testTheAllowancesOfAContactSavedAgainStartAnewAlsoWhileTheirWalletIsClosed() async throws {
        let service = try await service(paying: [allowance()])
        let older = try request()
        try await leave(blocked: true)

        try await contacts(self.service(isWalletOpen: false)).saveContact(publicKey: peer().publicKey)

        try await assertOnlyNewRequestsArePaid(older, by: service)
    }

    /// As one a Shop, a Locks reader or Bitkit 3.2 brings.
    func testTheAllowancesOfAContactTakenOverAgainStartAnew() async throws {
        let service = try await service(paying: [allowance()])
        let older = try request()
        try await leave(blocked: false)

        let isSaved = try await contacts(service).saveContactUnlessBlocked(
            publicKey: peer().publicKey, isDeleted: { false }, isStillCurrent: { true }
        )

        XCTAssertTrue(isSaved)
        try await assertOnlyNewRequestsArePaid(older, by: service)
    }

    /// Another app of the identity saves them again, so nothing here says that they were gone.
    func testTheAllowancesOfAContactBlockedOrDeletedHereStartAnew() async throws {
        let contact = try peer()
        for isBlocked in [true, false] {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            let service = try await service(paying: [allowance()])
            let older = try request()

            if isBlocked {
                try await contacts(service).blockContact(publicKey: contact.publicKey, evenIfSaved: { true }, isStillCurrent: { true })
                await wallet.unblock(peer: contact.bytes)
            } else {
                try await contacts(service).removeContact(publicKey: contact.publicKey, isStillCurrent: { true })
                await wallet.addBack(peer: contact.bytes)
            }

            try await assertOnlyNewRequestsArePaid(older, by: service, "blocked: \(isBlocked)")
        }
    }

    /// Paykit takes the messages of a deleted contact again once it sent them anything, as the proof of an earlier payment.
    func testADeletedContactWhoCanStillReplyIsntPaidUntilTheUserSavesThem() async throws {
        let contact = try peer()
        for restarts in [false, true] {
            let name = "restarts: \(restarts)"
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            var service = try await service(paying: [allowance()])
            try await delete(contact, by: service)
            await wallet.grantReply(to: contact.bytes)
            let kept = try await wallet.keptPeer(peer: contact.bytes)
            XCTAssertEqual(kept, .notKept, name)
            if restarts {
                service = self.service()
            }

            pass(minutes: 1)
            await read([], by: service)
            pass(minutes: 1)
            let since = try request()
            await read([since], by: service)
            XCTAssertEqual(payer.payments, [], name)
            let covered = await service.covered(among: [since])
            XCTAssertEqual(covered, .init(), "\(name): the user pays it")

            pass(minutes: 1)
            try await save(contact, by: service)
            try await assertOnlyNewRequestsArePaid(since, by: service, name)
        }
    }

    /// No Allowance with them was left meanwhile.
    func testNothingIsPaidUnderALaterAllowanceWithADeletedContact() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        try await delete(contact, by: service)
        await wallet.set(allowances: [])
        await read([], by: service)

        pass(minutes: 1)
        var later = try allowance(2)
        later.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [later])
        await wallet.grantReply(to: contact.bytes)
        await read([], by: service)
        pass(minutes: 1)
        try await read([request()], by: service)

        XCTAssertEqual(payer.payments, [])
    }

    func testAContactDeletedRightBeforeTheirPaymentIsntPaidThoughTheyCanReply() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        let contacts = contacts(service)
        whileAskedToPay.withLock { [wallet] in
            $0 = {
                await wallet?.setWhileAskedForContact {
                    try? Self.deletedContacts.add(contact.publicKey, of: Self.owner)
                    try? await contacts.removeContact(publicKey: contact.publicKey)
                    await wallet?.grantReply(to: contact.bytes)
                }
            }
        }

        try await read([request()], by: service)

        XCTAssertEqual(payer.payments, [])
        let list = try await wallet.allowList()
        XCTAssertEqual(list.peers.map(\.kept), [false])
    }

    /// The deletion begins while the payment waits, and the wallet still has them.
    func testAContactSavedAgainIsntPaidOnceTheUserDeletesThemAnew() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        try await delete(contact, by: service)
        try await save(contact, by: service)
        pass(minutes: 1)
        await read([], by: service)
        pass(minutes: 1)
        whileAskedToPay.withLock {
            $0 = {
                service.noteLeaving(contact.bytes, isUnderWay: true)
                try? Self.deletedContacts.add(contact.publicKey, of: Self.owner)
            }
        }

        try await read([request()], by: service)

        XCTAssertEqual(payer.payments, [])
    }

    func testAContactIsntPaidWhileTheirDeletionIsUnderWay() async throws {
        let contact = try peer()
        for error in [nil, WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_offline"))] {
            startAfresh()
            let (wallet, payer) = try (XCTUnwrap(wallet), XCTUnwrap(payer))
            let service = try await service(paying: [allowance()])
            let request = try request()
            await wallet.set(removalError: error)
            await wallet.setWhileRemoving {
                // Another one of them that ends meanwhile leaves this one under way.
                service.noteLeaving(contact.bytes, isUnderWay: true)
                service.noteLeaving(contact.bytes, isUnderWay: false)
                await wallet.set(requests: [request])
                for _ in 1 ... 2 {
                    await service.afterReceive(wallet, isReconciled: true).value
                }
                XCTAssertEqual(payer.payments, [])
                let covered = await service.covered(among: [request])
                XCTAssertEqual(covered.waiting, [request.id], "It isn't the user's to pay yet")
            }

            try? await delete(contact, by: service)

            await service.afterReceive(wallet, isReconciled: true).value
            XCTAssertEqual(payer.payments.map(\.request), error == nil ? [] : [request.id], "Who stayed is paid on")
        }
    }

    /// The wallet has them already, as a refresh can show before the addition's end.
    @MainActor
    func testAContactIsntPaidWhileTheirDeletionWaitsForTheirAddition() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        let request = try request()
        let owner = "pubky" + String(repeating: "o", count: 52)
        let manager = ContactsManager(
            contactsHost: contacts(service),
            deletedContacts: Self.deletedContacts,
            contactLeaving: { service.noteLeaving(contact.bytes, isUnderWay: $1) },
            answerWait: PaykitAnswerWait(limit: .milliseconds(50), lastStoreWrite: { nil }),
            currentIdentity: { owner },
            legacyPaykitImport: LegacyPaykitImport(saved: PaykitWalletBackupStore(load: { nil }, save: { _ in })),
            isPaykitUIEnabled: { false }
        )
        let profile = Bitkit.PubkyProfile(publicKey: contact.publicKey, name: "Alice", bio: "", imageUrl: nil, links: [], tags: [], status: nil)
        let (additionEnds, additionEnd) = AsyncStream.makeStream(of: Void.self)
        await wallet.setWhileListingContacts { await additionEnds.first { _ in true } }
        for change in [
            { try await manager.addContact(publicKey: contact.publicKey, existingProfile: profile) },
            { try await manager.removeContact(publicKey: contact.publicKey) },
        ] as [@MainActor () async throws -> Void] {
            do {
                try await change()
                XCTFail("It waits")
            } catch {
                XCTAssertEqual(error as? PaykitContactsError, .unconfirmed)
            }
        }

        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered.waiting, [request.id], "It isn't the user's to pay yet")
        additionEnd.finish()
        let isGone = await withDeadline(.seconds(5)) { [wallet] in
            while await (try? wallet?.keptPeer(peer: contact.bytes)) != .notKept {
                await Task.yield()
            }
            return true
        }
        XCTAssertEqual(isGone, true)
        await read([request], by: service)
        XCTAssertEqual(payer.payments, [])
    }

    /// The backup can have them as deleted long before the other phone's removal goes out, and this wallet has them until then.
    func testAContactSavedHereIsntPaidOnceAnotherPhoneDeletedThem() async throws {
        let contact = try peer()
        let handBacks = OSAllocatedUnfairLock(initialState: 0)
        let presenter = PaykitAutomaticPayments.handBacks.sink { handBacks.withLock { $0 += 1 } }
        defer { presenter.cancel() }
        for isOnTheListBefore in [false, true] {
            startAfresh()
            let service = try await service(paying: [allowance()])
            try await delete(contact, by: service)
            try await save(contact, by: service)
            if isOnTheListBefore {
                listFromBackup(contact)
            }
            pass(minutes: 1)
            await read([], by: service)
            await read([], by: service)
            pass(minutes: 1)
            let before = try request(1)
            await read([before], by: service)
            XCTAssertEqual(payer.payments.map(\.request), [before.id], "on the list before: \(isOnTheListBefore)")

            await wallet.deleteElsewhere(peer: contact.bytes)
            if !isOnTheListBefore {
                listFromBackup(contact)
            }
            // The proof of the payment lets them reply.
            await wallet.grantReply(to: contact.bytes)
            handBacks.withLock { $0 = 0 }
            let since = try request(2)
            await read([before, since], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [before.id], "on the list before: \(isOnTheListBefore)")
            XCTAssertEqual(handBacks.withLock { $0 }, 1, "It may open now")
            let covered = await service.covered(among: [since])
            XCTAssertEqual(covered, .init(), "The user pays it")

            let paid = payer.payments.count
            pass(minutes: 1)
            try await save(contact, by: service)
            pass(minutes: 1)
            await read([before, since], by: service)
            await read([before, since], by: service)
            XCTAssertEqual(payer.payments.count, paid, "It was asked for while they were deleted")
            pass(minutes: 1)
            let later = try request(3)
            await read([before, since, later], by: service)
            XCTAssertEqual(payer.payments.last?.request, later.id)
        }
    }

    func testNothingIsAskedOfTheWalletForAPaymentToAContactWhoWasNeverDeleted() async throws {
        let service = try await service(paying: [allowance()])

        try await read([request()], by: service)

        XCTAssertEqual(payer.payments.count, 1)
        let reads = await wallet.allowListReads
        XCTAssertEqual(reads, 0)
    }

    /// The wallet has them as a contact until Paykit sends the removal again.
    func testAContactPaykitMayStillRemoveIsntPaid() async throws {
        let contact = try peer()
        let kept = Data([1])
        let ends: [(WalletError, isPaid: Bool)] = [
            (.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), false),
            (.RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: kept)), false),
            (.Recovery(failure: PaykitFakeFailure(code: "recovery_required", keptBatch: kept)), false),
            (.RetryLater(failure: PaykitFakeFailure(code: "transport_offline")), true),
        ]
        for (error, isPaid) in ends {
            startAfresh()
            let service = try await service(paying: [allowance()])
            await wallet.set(removalError: error)
            do {
                try await delete(contact, by: service)
                XCTFail("\(error)")
            } catch {}

            _ = try await contacts(service).contacts()
            let request = try request()
            await read([request], by: service)

            XCTAssertEqual(payer.payments.map(\.request), isPaid ? [request.id] : [], "\(error)")
        }
    }

    func testAContactPaykitMayStillRemoveIsntPaidOnceTheWalletOpensAgainEither() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        await wallet.set(removalError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        try? await delete(contact, by: service)
        service.stop()
        pass(minutes: 1)
        await read([], by: service)
        await read([], by: service)
        pass(minutes: 1)

        let deleted = try request(1)
        await read([deleted], by: service)
        await read([deleted], by: service)
        XCTAssertEqual(payer.payments, [])

        await wallet.delete(peer: contact.bytes)
        _ = try await contacts(service).contacts()
        await wallet.addBack(peer: contact.bytes)
        feedReads.withLock { $0 = 0 }
        _ = try await contacts(service).contacts()
        await eventually("a read the Allowance starts after") { [feedReads] in feedReads.withLock { $0 } == 1 }
        await read([deleted], by: service)
        pass(minutes: 1)
        let since = try request(2)
        await read([deleted, since], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [since.id])
    }

    /// The wallet takes back what they may answer first, so they are a contact still.
    func testAContactWhoseDeletionEndedHalfwayIsPaidOnlyForWhatCameSince() async throws {
        let contact = try peer()
        let ends: [(name: String, reply: WalletError?, contact: WalletError?)] = [
            ("the first step has no answer", .OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), nil),
            ("the second step is refused", nil, .Permanent(failure: PaykitFakeFailure(code: "refused"))),
        ]
        for (name, reply, removal) in ends {
            startAfresh()
            let service = try await service(paying: [allowance()])
            await wallet.grantReply(to: contact.bytes)
            await wallet.set(replyRemovalError: reply)
            await wallet.set(removalError: removal)
            let older = try request()
            do {
                try await contacts(service).removeContact(publicKey: contact.publicKey)
                XCTFail(name)
            } catch {}

            try await assertOnlyNewRequestsArePaid(older, by: service, name)
        }
    }

    /// Only a new list of the contacts tells it here.
    func testAContactAnotherAppAddedBackIsPaidAgain() async throws {
        let contact = try peer()
        for isDeletedHere in [true, false] {
            startAfresh()
            let service = try await service(paying: [allowance()])
            if isDeletedHere {
                try await delete(contact, by: service)
            } else {
                listFromBackup(contact)
                await wallet.delete(peer: contact.bytes)
            }
            await wallet.grantReply(to: contact.bytes)
            let deleted = try request(1)
            await read([deleted], by: service)
            _ = try await contacts(service).contacts()
            await read([deleted], by: service)
            XCTAssertEqual(payer.payments, [])

            pass(minutes: 1)
            await wallet.addBack(peer: contact.bytes)
            feedReads.withLock { $0 = 0 }
            _ = try await contacts(service).contacts()
            await eventually("a read the Allowance starts after") { [feedReads] in feedReads.withLock { $0 } == 1 }
            await read([deleted], by: service)
            pass(minutes: 1)
            let since = try request(2)
            await read([deleted, since], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [since.id], "deleted here: \(isDeletedHere)")
        }
    }

    func testAContactWhoseRemovalCouldntBeWrittenDownIsPaidOnlyForWhatCameSinceTheirReturn() async throws {
        let contact = try peer()
        for isWrittenAtOnce in [true, false] {
            startAfresh()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString)")
            file = PaykitStateFile(url: folder.appendingPathComponent("state.json"))
            defer { try? FileManager.default.removeItem(at: folder) }
            let service = try await service(paying: [allowance()])
            canPay.withLock { $0 = false }
            let waiting = try request(1)
            await read([waiting], by: service)

            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            do {
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
                try await delete(contact, by: service)
                XCTAssertNil(try file.load().goneAtMs?[contact.bytes.hex], "The removal was written down")
                await wallet.addBack(peer: contact.bytes)
                if !isWrittenAtOnce {
                    _ = try await contacts(service).contacts()
                }
            }
            canPay.withLock { $0 = true }
            pass(minutes: 1)
            feedReads.withLock { $0 = 0 }
            _ = try await contacts(service).contacts()
            await eventually("a read the Allowance starts after") { [feedReads] in feedReads.withLock { $0 } == 1 }
            // The start comes after the time that was written down.
            pass(minutes: 1)
            await read([waiting], by: service)
            pass(minutes: 1)
            let since = try request(2)
            await read([waiting, since], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [since.id], "written at once: \(isWrittenAtOnce)")
        }
    }

    func testARemovalThatCouldntBeWrittenDownCountsAtOnceAlsoBetweenTwoPayments() async throws {
        try useFileInOwnFolder()
        let service = try await service(paying: [allowance(1, of: 3), allowance(2, of: 5)])
        pass(minutes: 1)
        let (first, second) = try (request(1, from: 3), request(2, from: 5))
        payer.holdNext()
        await wallet.set(requests: [first, second])
        let payments = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()
        // Another app of the identity saves them again.
        try failToNoteGone(peer(5).bytes, by: service)
        await payer.release()
        await payments.value
        XCTAssertEqual(payer.payments.map(\.request), [first.id])

        for _ in 1 ... 3 {
            pass(minutes: 1)
            await read([second], by: service)
        }
        XCTAssertEqual(payer.payments.map(\.request), [first.id], "It is the user's to pay")
        pass(minutes: 1)
        let later = try request(3, from: 5)
        await read([second, later], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [first.id, later.id])
    }

    func testARemovalThatCouldntBeWrittenDownCountsAlsoOnceTheWalletOpensAgain() async throws {
        for isSignedOut in [false, true] {
            startAfresh()
            try useFileInOwnFolder()
            let service = try await service(paying: [allowance()])
            try failToNoteGone(peer().bytes, by: service)
            if isSignedOut {
                service.reset()
            } else {
                service.stop()
            }
            pass(minutes: 1)
            let before = try request(1)
            for _ in 1 ... 3 {
                await read([before], by: service)
                pass(minutes: 1)
            }
            let since = try request(2)
            await read([before, since], by: service)

            XCTAssertEqual(payer.payments.map(\.request), [since.id], "signed out: \(isSignedOut)")
        }
    }

    func testARemovalThatCouldntBeWrittenDownIsntNotedInTheFileOfTheNextStore() async throws {
        try useFileInOwnFolder()
        let service = try await service(paying: [allowance()])
        try failToNoteGone(peer().bytes, by: service)

        service.reset()
        service.forgetRemovals()
        try FileManager.default.removeItem(at: file.url)
        await read([], by: service)
        await read([], by: service)
        pass(minutes: 1)
        let request = try request()
        await read([request], by: service)

        XCTAssertNil(try file.load().goneAtMs)
        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    /// Their Allowances start anew, also when they are back at once.
    func testNothingIsPaidToAContactWhoWasRemovedWhileTheLastLookAskedForThem() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        // The list of deleted contacts has them, though they are a contact again.
        listFromBackup(contact)
        try await read([request(1)], by: service)
        XCTAssertEqual(payer.payments.count, 1)
        pass(minutes: 1)
        await wallet.setWhileListingContacts {
            try? service.noteGone(contact.bytes)
            service.noteKept(contact.bytes)
        }

        let request = try request(2)
        await read([request], by: service)
        await read([request], by: service)
        await read([request], by: service)

        XCTAssertEqual(payer.payments.count, 1)
    }

    /// They can still answer what was sent to them.
    func testAContactWhoseRemovalGoesOutWithALaterCallIsntPaid() async throws {
        let contact = try peer()
        for isRestarted in [false, true] {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            var service = try await service(paying: [allowance()])
            await wallet.set(removalError: .RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1]))))
            do {
                try await delete(contact, by: service)
                XCTFail("The removal failed")
            } catch {}
            if isRestarted {
                service = self.service()
            }
            let request = try request()
            await wallet.set(requests: [request])
            await service.afterReceive(wallet, isReconciled: true, keepsBatches: true).value

            await wallet.delete(peer: contact.bytes)
            await wallet.grantReply(to: contact.bytes)
            await read([request], by: service)

            XCTAssertEqual(payer.payments, [], "restarted: \(isRestarted)")
        }
    }

    /// The app ended before the removal was sent, and the next wallet has them as a contact until it is.
    func testAContactWhoseRemovalWaitsToBeSentIsntPaidAfterARestart() async throws {
        let contact = try peer()
        for isRemoved in [true, false] {
            startAfresh()
            let wallet = try XCTUnwrap(wallet)
            _ = try await service(paying: [allowance()])
            listFromBackup(contact)
            let service = service()
            let request = try request()
            await wallet.set(requests: [request])
            for _ in 1 ... 2 {
                await service.afterReceive(wallet, isReconciled: true, keepsBatches: true).value
            }
            XCTAssertEqual(payer.payments, [])
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered.waiting, [request.id])
            var reads = await wallet.allowListReads
            XCTAssertEqual(reads, 0, "It can't tell yet")

            if isRemoved {
                await wallet.delete(peer: contact.bytes)
                await wallet.grantReply(to: contact.bytes)
            }
            for _ in 1 ... 2 {
                await service.afterReceive(wallet, isReconciled: true).value
            }
            XCTAssertEqual(payer.payments.map(\.request), isRemoved ? [] : [request.id], "removed: \(isRemoved)")
            reads = await wallet.allowListReads
            XCTAssertEqual(reads, isRemoved ? 0 : 1, "Only before the payment")
        }
    }

    /// Their requests can wait for a while without showing, and are the user's to pay now.
    func testTheListsLearnThatAContactIsDeleted() async throws {
        let service = try await service(paying: [allowance()])
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)

        try await delete(peer(), by: service)

        await fulfillment(of: [told], timeout: 5)
    }

    /// Whose list of deleted contacts it is can't be told any more then, so the server is asked.
    func testADeletedContactIsntPaidWhileTheWalletCloses() async throws {
        XCTAssertNil(PaykitWalletService.openWalletIdentity)
        let contact = try peer()
        await wallet.deleteElsewhere(peer: contact.bytes)
        await wallet.grantReply(to: contact.bytes)
        let payments = OSAllocatedUnfairLock(initialState: 0)
        let service = PaykitAutomaticPayments(
            wallet: { [wallet] in wallet }, file: file, journal: PaykitMethodJournal(store: store), isEnabled: { true }, isAppActive: { true },
            isSignedIn: { true }, canPay: { _ in true },
            pay: { _, _, _, isDue in
                if await isDue() {
                    payments.withLock { $0 += 1 }
                }
                return nil
            }, tell: { _ in }, sendQueued: {}, now: { [date] in date.withLock { $0 } }
        )
        try await wallet.set(allowances: [allowance()])
        await read([], by: service)
        await read([], by: service)

        try await read([request()], by: service)

        XCTAssertEqual(payments.withLock { $0 }, 0)
        let reads = await wallet.allowListReads
        XCTAssertEqual(reads, 1)
    }

    func testSomeoneDeletedBeforeARestoreIsntPaid() async throws {
        let contact = try peer()
        listFromBackup(contact)
        await wallet.set(unclear: [contact.bytes])
        await wallet.delete(peer: contact.bytes)
        await wallet.grantReply(to: contact.bytes)
        let handBacks = OSAllocatedUnfairLock(initialState: 0)
        let presenter = PaykitAutomaticPayments.handBacks.sink { handBacks.withLock { $0 += 1 } }
        defer { presenter.cancel() }
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        let service = try await service(paying: [allowance()])
        XCTAssertEqual(handBacks.withLock { $0 }, 0, "Their requests wait for the answer")
        await wallet.set(unclear: [])
        await read([], by: service)
        XCTAssertEqual(handBacks.withLock { $0 }, 1)
        await fulfillment(of: [told], timeout: 5)

        pass(minutes: 1)
        let since = try request()
        await read([since], by: service)
        await read([since], by: service)

        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [since])
        XCTAssertEqual(covered, .init(), "The user pays it")
        let reads = await wallet.allowListReads
        XCTAssertEqual(reads, 0, "Its own answer is enough")

        try await save(contact, by: service)
        try await assertOnlyNewRequestsArePaid(since, by: service)
    }

    func testAContactSavedAgainIsPaidThoughAnOlderBackupHasThemAsDeleted() async throws {
        let contact = try peer()
        listFromBackup(contact)
        let service = try await service(paying: [allowance()])

        let requests = try [request(1), request(2), request(3)]
        await read([requests[0]], by: service)
        await read([requests[0], requests[1]], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [requests[0].id, requests[1].id])
        for _ in 1 ... 2 {
            await read([requests[0], requests[1]], by: service)
        }
        var reads = await wallet.allowListReads
        XCTAssertEqual(reads, 2, "Before each payment")

        service.stop()
        await read(requests, by: service)
        XCTAssertEqual(payer.payments.map(\.request), requests.map(\.id))
        reads = await wallet.allowListReads
        XCTAssertEqual(reads, 3)
    }

    func testRequestsWaitUntilTheWalletTellsWhetherTheirContactIsDeleted() async throws {
        let contact = try peer()
        let service = try await service(paying: [allowance()])
        listFromBackup(contact)
        await wallet.set(allowListError: .RetryLater(failure: PaykitFakeFailure(code: "transport_offline")))
        let request = try request()

        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered.waiting, [request.id], "It may still be paid, so it doesn't open on its own")

        await wallet.set(allowListError: nil)
        await read([request], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [request.id], "The Allowance didn't count as stopped")
    }

    /// Another phone can have added one it doesn't keep, until a read got to the end of the feed.
    func testARequestWaitsWhileTheWalletCantTellWhetherItsPayeeIsAContactAndIsPaidOnce() async throws {
        let contact = try peer().bytes
        for isUnknown in [true, false] {
            let name = "unknown: \(isUnknown)"
            startAfresh()
            let service = try await service(paying: [allowance()])
            let started = try file.load().startedAtMs
            pass(minutes: 1)
            if isUnknown {
                await wallet.set(unclear: [contact])
            } else {
                await wallet.delete(peer: contact)
                isReadToEnd.withLock { $0 = false }
            }
            let (request, above) = try (request(1), self.request(2, sats: 6000))
            for _ in 1 ... 3 {
                await read([request, above], by: service)
            }

            XCTAssertEqual(payer.payments, [], name)
            let covered = await service.covered(among: [request, above])
            XCTAssertEqual(covered, .init(waiting: [request.id, above.id]), "\(name): it shows, and doesn't open by itself")
            XCTAssertEqual(told.withLock { $0 }, [], "\(name): no limit is told either")
            let state = try file.load()
            XCTAssertEqual(state.startedAtMs, started, name)
            XCTAssertEqual(state.manualRequests, [], name)
            XCTAssertEqual(state.goneAtMs ?? [:], [:], name)

            await wallet.set(unclear: [])
            await wallet.addBack(peer: contact)
            isReadToEnd.withLock { $0 = true }
            for _ in 1 ... 2 {
                await read([request], by: service)
            }
            XCTAssertEqual(payer.payments.map(\.request), [request.id], name)
        }
    }

    func testAContactRemovedElsewhereIsGoneOnceAReadGotToTheEndOfTheFeed() async throws {
        let contact = try peer().bytes
        let handBacks = OSAllocatedUnfairLock(initialState: 0)
        let presenter = PaykitAutomaticPayments.handBacks.sink { handBacks.withLock { $0 += 1 } }
        defer { presenter.cancel() }
        let service = try await service(paying: [allowance()])
        pass(minutes: 1)
        await wallet.delete(peer: contact)
        isReadToEnd.withLock { $0 = false }
        let meanwhile = try request(1)
        await read([meanwhile], by: service)
        var covered = await service.covered(among: [meanwhile])
        XCTAssertEqual(covered, .init(waiting: [meanwhile.id]))
        XCTAssertEqual(handBacks.withLock { $0 }, 0)

        isReadToEnd.withLock { $0 = true }
        await read([meanwhile], by: service)

        covered = await service.covered(among: [meanwhile])
        XCTAssertEqual(covered, .init(), "The user pays it")
        XCTAssertEqual(handBacks.withLock { $0 }, 1, "It may open now")
        await wallet.addBack(peer: contact)
        try await assertOnlyNewRequestsArePaid(meanwhile, by: service)
    }

    /// Also one whose acceptance is still checked then, and while a message of somebody else waits.
    func testAnAllowanceStartsAnewOnceItsContactRemovedElsewhereIsBack() async throws {
        let contact = try peer().bytes
        for (status, end) in [
            (.accepted, .complete), (.awaitingConflictCheck, .complete), (.accepted, .deferred), (.awaitingConflictCheck, .deferred),
        ] as [(AllowanceStatus, PaykitFeedReadEnd)] {
            var (before, accepted) = try (allowance(status: status), allowance())
            (before.acceptanceCreatedAtMs, accepted.acceptanceCreatedAtMs) = (nowMs, nowMs)
            let service = await service(paying: [before])
            pass(minutes: 1)
            await wallet.delete(peer: contact)
            let meanwhile = try request(1)
            await service.afterReceive(wallet, isReconciled: true, end: end).value

            await wallet.addBack(peer: contact)
            await wallet.set(allowances: [accepted])
            try await assertOnlyNewRequestsArePaid(meanwhile, by: service, "\(status), \(end)")
            startOver()
        }
    }

    /// Only the look before a read saw it, as when the next one follows at once.
    func testAnAllowanceStartsAnewWhenItsContactWasGoneOnlyBetweenTwoPasses() async throws {
        let contact = try peer().bytes
        var (checked, accepted) = try (allowance(status: .awaitingConflictCheck), allowance())
        (checked.acceptanceCreatedAtMs, accepted.acceptanceCreatedAtMs) = (nowMs, nowMs)
        let service = await service(paying: [checked])
        pass(minutes: 1)
        await wallet.delete(peer: contact)
        await look(by: service)
        pass(minutes: 1)
        let meanwhile = try request(1)

        await wallet.addBack(peer: contact)
        await wallet.set(allowances: [accepted])
        try await assertOnlyNewRequestsArePaid(meanwhile, by: service)
    }

    /// The read after such a look is made, and can bring them back.
    func testAnAllowanceStartsAnewWhenTheLookThatSawItsContactGoneFailedForAnotherOne() async throws {
        let (contact, other) = try (peer().bytes, peer(4).bytes)
        for isFirst in [true, false] {
            let (own, others) = try (allowance(), allowance(2, of: 4))
            let service = await service(paying: isFirst ? [own, others] : [others, own])
            pass(minutes: 1)
            await wallet.delete(peer: contact)
            await wallet.failLooks(for: other, with: .Storage(failure: .Unavailable))
            await look(by: service)
            await wallet.failLooks(for: other, with: nil)
            pass(minutes: 1)
            let meanwhile = try request(1)

            await wallet.addBack(peer: contact)
            try await assertOnlyNewRequestsArePaid(meanwhile, by: service, "first: \(isFirst)")
            startOver()
        }
    }

    func testNothingIsNotedOnceTheWalletClosedDuringALook() async throws {
        let service = try await service(paying: [allowance(), allowance(2, of: 4)])
        try await wallet.delete(peer: peer().bytes)
        try await wallet.failLooks(for: peer(4).bytes, with: .Closed)

        await look(by: service)

        XCTAssertNil(try file.load().goneAtMs)
    }

    /// Nothing tells whose the one is that Paykit can't read after the restart.
    func testAnAllowanceLeftOutWhileItsContactIsGoneStartsAnewToo() async throws {
        let contact = try peer().bytes
        _ = try await service(paying: [allowance(), allowance(2)])
        let service = service()
        await wallet.leaveOut(allowances: [2])
        await wallet.delete(peer: contact)
        pass(minutes: 1)
        await read([], by: service)
        pass(minutes: 1)
        let meanwhile = try request(1)

        await wallet.addBack(peer: contact)
        await wallet.leaveOut()
        try await assertOnlyNewRequestsArePaid(meanwhile, by: service)
    }

    /// The read can bring them back, and nothing would tell after a restart that they were gone.
    func testNoReadIsMadeWhileItCantBeNotedThatAContactIsGone() async throws {
        try useFileInOwnFolder()
        let service = try await service(paying: [allowance()])
        try await wallet.delete(peer: peer().bytes)
        let folder = file.url.deletingLastPathComponent().path

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        for _ in 1 ... 2 {
            do {
                try await service.beginRead(of: wallet)
                XCTFail("The read would be made")
            } catch {}
        }
    }

    func testItIsNotedOnceThatAContactIsGone() async throws {
        let contact = try peer().bytes
        let service = try await service(paying: [allowance()])
        await wallet.delete(peer: contact)
        await look(by: service)
        let goneAtMs = nowMs

        pass(minutes: 1)
        await look(by: service)
        await read([], by: service)
        XCTAssertEqual(try file.load().goneAtMs, [contact.hex: goneAtMs])

        await wallet.addBack(peer: contact)
        await look(by: service)
        await wallet.delete(peer: contact)
        await look(by: service)
        XCTAssertEqual(try file.load().goneAtMs, [contact.hex: nowMs], "Gone again")
    }

    func testNothingIsPaidOnceTheUserLeftTheAppWhileTheServerIsAskedForTheContact() async throws {
        try listFromBackup(peer())
        let service = try await service(paying: [allowance()])
        await wallet.setWhileListingContacts { [isAppActive] in isAppActive.withLock { $0 = false } }
        let request = try request()

        await read([request], by: service)
        XCTAssertEqual(payer.payments, [])

        isAppActive.withLock { $0 = true }
        await service.payWaiting()?.value
        XCTAssertEqual(payer.payments.map(\.request), [request.id], "Once they are back")
    }

    /// The last question before a payment is whether the app is open, and the wallet still has the contact by then.
    func testAContactIsntPaidOnceTheUserDeletesThemDuringTheLastLook() async throws {
        let contact = try peer()
        for isUnderWay in [true, false] {
            startAfresh()
            try useFileInOwnFolder()
            listFromBackup(contact)
            let service = try await service(paying: [allowance()])
            await wallet.setWhileListingContacts { [whileAskedIfOpen] in
                whileAskedIfOpen.withLock {
                    $0 = {
                        if isUnderWay {
                            service.noteLeaving(contact.bytes, isUnderWay: true)
                        } else {
                            // They are deleted, which can't be written down.
                            try? self.failToNoteGone(contact.bytes, by: service)
                        }
                    }
                }
            }
            let request = try request()

            await read([request], by: service)

            XCTAssertTrue(whileAskedIfOpen.withLock { $0 == nil }, "It came to the last look")
            XCTAssertEqual(payer.payments, [], "under way: \(isUnderWay)")
            guard isUnderWay else { continue }
            service.noteLeaving(contact.bytes, isUnderWay: false)
            await read([request], by: service)
            XCTAssertEqual(payer.payments.map(\.request), [request.id], "Who stayed is paid on")
        }
    }

    /// The read after it can bring them back.
    func testAnAllowanceAcceptedWhileItsContactIsGoneStartsAnewOnceTheyAreBack() async throws {
        let contact = try peer().bytes
        let service = try await service(paying: [allowance()])
        await wallet.delete(peer: contact)
        await look(by: service)
        pass(minutes: 10)
        var (checked, accepted) = try (allowance(2, status: .awaitingConflictCheck), allowance(2))
        (checked.acceptanceCreatedAtMs, accepted.acceptanceCreatedAtMs) = (nowMs, nowMs)
        try await wallet.set(allowances: [allowance(), checked])
        await look(by: service)
        let goneAtMs = nowMs
        pass(minutes: 1)
        await look(by: service)
        XCTAssertEqual(try file.load().goneAtMs, [contact.hex: goneAtMs], "Noted once for each")
        let meanwhile = try request(1)

        await wallet.addBack(peer: contact)
        await wallet.set(allowances: [accepted])
        try await assertOnlyNewRequestsArePaid(meanwhile, by: service)
    }

    /// The one Paykit can still read is paid under by another app, or not at all yet.
    func testAnyAllowanceTellsAfterARestartThatItsContactIsGone() async throws {
        let contact = try peer().bytes
        var (another, proposed) = try (allowance(), allowance(status: .proposed))
        another.executorAppId = Data(repeating: 8, count: 16)
        proposed.consented = false
        for (name, readable) in [("another app's", another), ("a proposal", proposed)] {
            startAfresh()
            _ = try await service(paying: [readable, allowance(2)])
            let service = service()
            await wallet.leaveOut(allowances: [2])
            await wallet.delete(peer: contact)
            pass(minutes: 1)
            await look(by: service)
            pass(minutes: 1)
            let meanwhile = try request(1)

            await wallet.addBack(peer: contact)
            await wallet.leaveOut()
            try await assertOnlyNewRequestsArePaid(meanwhile, by: service, name)
        }
    }

    func testARequestUnderAnAllowanceThatCantStartYetShowsWhileTheWalletCantTellOfItsContact() async throws {
        let contact = try peer().bytes
        let service = service()
        await read([], by: service)
        await wallet.set(unclear: [contact])
        var new = try allowance()
        new.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [new])
        await look(by: service)
        pass(minutes: 1)
        let request = try request()
        for _ in 1 ... 2 {
            await read([request], by: service)
        }

        XCTAssertEqual(try file.load().startedAtMs, [:])
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(waiting: [request.id]))

        await wallet.set(unclear: [])
        for _ in 1 ... 2 {
            await read([request], by: service)
        }
        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    func testARequestIsPaidOnceANewListOfTheContactsShowsItsPayee() async throws {
        let contact = try peer().bytes
        let service = try await service(paying: [allowance()])
        await wallet.set(unclear: [contact])
        let request = try request()
        await read([request], by: service)
        XCTAssertEqual(payer.payments, [])

        await wallet.set(unclear: [])
        _ = try await contacts(service).contacts()

        await eventually("the payment") { [payer] in payer?.payments.map(\.request) == [request.id] }
    }

    func testNoLimitIsToldOfAContactAnotherPhoneDeleted() async throws {
        let contact = try peer()
        listFromBackup(contact)
        let service = try await service(paying: [allowance()])
        await wallet.deleteElsewhere(peer: contact.bytes)
        let above = try request(1, sats: 6000)

        await read([above], by: service)

        XCTAssertEqual(told.withLock { $0 }, [])
        XCTAssertEqual(try file.load().goneAtMs, [contact.bytes.hex: nowMs])
    }

    /// Paykit refuses it so for as long as it can't read what was paid under the Allowance.
    func testARequestWaitsForAsLongAsPaykitCantReadItsAllowanceAndIsPaidOnceAfterThat() async throws {
        let unread = Result<PaykitPayResult?, Error>.success(.refused(code: "dispatch_unavailable"))
        payer.answer(unread, unread, unread, unread)
        let service = try await service(paying: [allowance()])
        let request = try request()

        for tries in 1 ... 4 {
            await read([request], by: service)
            XCTAssertEqual(payer.payments.count, tries, "The same call goes out again")
            pass(minutes: 1)
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(waiting: [request.id]), "It doesn't open by itself")
        }
        XCTAssertEqual(try file.load().manualRequests, [])
        XCTAssertEqual(told.withLock { $0 }, [])

        for _ in 1 ... 2 {
            await read([request], by: service)
        }
        XCTAssertEqual(payer.payments.count, 5)
        XCTAssertEqual(try store.load().map(\.state), [.paid])
    }

    func testAPaymentThatIsStillOpenIsMadeOnce() async throws {
        payer.answer(.success(.outcome(.pending(attemptId: "a1"))))
        let service = try await service(paying: [allowance()])
        let request = try request()

        for _ in 1 ... 3 {
            await read([request], by: service)
        }
        await read([request], by: self.service())
        XCTAssertEqual(payer.payments.count, 1)

        // Paykit goes on with it by itself.
        try store.save([Self.attempt("a1", for: request.id, state: .paid)])
        for service in [service, self.service()] {
            await read([request], by: service)
        }
        XCTAssertEqual(payer.payments.count, 1)
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    func testWhatWasKeptBeforeGoneContactsWereNotedIsStillRead() throws {
        let kept = #"{"startedAtMs":{"aa":1},"stoppedAllowances":["bb"],"enabledAtMs":2,"manualRequests":["cc"]}"#
        try Data(kept.utf8).write(to: file.url)

        try service().noteGone(peer().bytes)

        let state = try file.load()
        XCTAssertEqual(state.startedAtMs, ["aa": 1])
        XCTAssertEqual(state.stoppedAllowances, ["bb"])
        XCTAssertEqual(state.manualRequests, ["cc"])
        XCTAssertEqual(state.goneAtMs, try [peer().bytes.hex: nowMs])
    }

    func testAContactIsntSavedAgainWhileTheirAllowancesCantBeStopped() async throws {
        let contact = try peer()
        for isBlocked in [true, false] {
            startAfresh()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString)")
            file = PaykitStateFile(url: folder.appendingPathComponent("state.json"))
            defer { try? FileManager.default.removeItem(at: folder) }
            let service = try await service(paying: [allowance()])
            let older = try request()
            try await leave(blocked: isBlocked)

            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            do {
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
                try await contacts(service).saveContact(publicKey: contact.publicKey)
                XCTFail("Saved, blocked: \(isBlocked)")
            } catch {}
            let kept = try await wallet.keptPeer(peer: contact.bytes)
            XCTAssertEqual(kept, isBlocked ? .blocked : .notKept)

            try await contacts(service).saveContact(publicKey: contact.publicKey)
            try await assertOnlyNewRequestsArePaid(older, by: service, "blocked: \(isBlocked)")
        }
    }

    func testAnAllowancePaysFromItsAcceptanceWithAContactSavedBeforeIt() async throws {
        let service = service()
        try await contacts(service).saveContact(publicKey: peer().publicKey)
        XCTAssertEqual(try file.load().goneAtMs?.keys.sorted(), try [peer().bytes.hex])
        await read([], by: service)
        XCTAssertEqual(try file.load().goneAtMs, [:], "Nothing here pays them yet")
        pass(minutes: 1)
        var allowance = try allowance()
        allowance.acceptanceCreatedAtMs = nowMs
        pass(minutes: 1)
        let request = try request()

        await wallet.set(allowances: [allowance])
        await read([request], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    /// A contact's clock can be 5 minutes ahead, so an acceptance can look later than a removal that came after it.
    func testAnAllowanceAcceptedByAClockThatIsAheadStartsAnewWithItsContact() async throws {
        let contact = try peer()
        for wasRead in [true, false] {
            startAfresh()
            var allowance = try allowance()
            let acceptedAtMs = nowMs + 5 * 60 * 1000
            allowance.acceptanceCreatedAtMs = acceptedAtMs
            let service = service()
            await wallet.set(allowances: [allowance])
            if wasRead {
                await service.afterReceive(wallet, isReconciled: true).value
            }
            let older = try request(madeAt: acceptedAtMs)

            try await contacts(service).removeContact(publicKey: contact.publicKey, isStillCurrent: { true })
            try await contacts(service).saveContact(publicKey: contact.publicKey)

            try await assertOnlyNewRequestsArePaid(older, by: service, "read before: \(wasRead)")
        }
    }

    private func contacts(_ service: PaykitAutomaticPayments) -> PaykitWalletContacts {
        PaykitWalletContacts(
            wallet: { [wallet] in wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {},
            contactGone: { try service.noteGone($0, isUnsent: $1) }, contactKept: { service.noteKept($0) },
            contactsRead: { service.noteContacts($0) }, requestsLeft: { _ in }, lists: contactLists
        )
    }

    /// As a wallet backup has them deleted, by another phone or an older one.
    private func listFromBackup(_ contact: (publicKey: String, bytes: Data)) {
        Self.deletedContacts.merge([Self.owner: [contact.publicKey]])
    }

    /// So that a test can keep the file from being written.
    private func useFileInOwnFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = PaykitStateFile(url: folder.appendingPathComponent("state.json"))
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    }

    /// The contact is gone while the file can't be written.
    private func failToNoteGone(_ contact: Data, by service: PaykitAutomaticPayments) throws {
        let folder = file.url.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        XCTAssertThrowsError(try service.noteGone(contact))
    }

    /// As the user does it, who has them listed as deleted first.
    private func delete(_ contact: (publicKey: String, bytes: Data), by service: PaykitAutomaticPayments) async throws {
        service.noteLeaving(contact.bytes, isUnderWay: true)
        defer { service.noteLeaving(contact.bytes, isUnderWay: false) }
        try Self.deletedContacts.add(contact.publicKey, of: Self.owner)
        try await contacts(service).removeContact(publicKey: contact.publicKey)
    }

    /// As the user does it, which takes them off that list.
    private func save(_ contact: (publicKey: String, bytes: Data), by service: PaykitAutomaticPayments) async throws {
        try await contacts(service).saveContact(publicKey: contact.publicKey)
        Self.deletedContacts.remove(contact.publicKey, of: Self.owner)
    }

    /// The contact is gone without anything here having noticed, as when another app of the identity did it.
    private func leave(blocked: Bool) async throws {
        let contact = try peer().bytes
        if blocked {
            await wallet.block(peer: contact)
        } else {
            await wallet.delete(peer: contact)
        }
    }

    /// `older` was asked for before the contact came back.
    private func assertOnlyNewRequestsArePaid(
        _ older: OneTimeRequest, by service: PaykitAutomaticPayments, _ name: String = "", line: UInt = #line
    ) async throws {
        pass(minutes: 1)
        await read([older], by: service)
        await wallet.leaveOut()
        await read([older], by: service)
        await read([older], by: service)
        XCTAssertEqual(payer.payments, [], "\(name): what was asked for before", line: line)

        let later = try request(2)
        await read([older, later], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [later.id], "\(name): only what was asked for since", line: line)
    }

    func testNothingIsPaidWhileThePaymentJournalCantBeRead() async throws {
        let service = try await service(paying: [allowance()])
        store.breakStore()

        let request = try request()
        await read([request], by: service)

        XCTAssertEqual(payer.payments, [], "It may hold a payment of the request")
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "It opens for the user")
    }

    func testNothingIsPaidWhileWhatIsTheUsersCantBeRead() async throws {
        let service = try await service(paying: [allowance()])
        try Data("not a state".utf8).write(to: file.url)

        let request = try request()
        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "It opens for the user")
    }

    func testWhileAllowancesAreOffNothingIsPaidAndWhatCameThenStaysTheUsers() async throws {
        let service = try await service(paying: [allowance()])
        isEnabled.withLock { $0 = false }
        let request = try request()

        await read([request], by: service)
        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "It opens for the user")

        isEnabled.withLock { $0 = true }
        await read([request], by: service)
        await read([request], by: service)
        XCTAssertEqual(payer.payments, [])

        try await read([request, self.request(2)], by: service)
        XCTAssertEqual(payer.payments.count, 1, "Only one that came since")
    }

    /// Its contact's clock is ahead, so the request looks as if it came after they are on again.
    func testWhileAllowancesAreOffOneBeingCheckedCoversNothing() async throws {
        var (accepted, checked) = try (allowance(), allowance(status: .awaitingConflictCheck))
        (accepted.acceptanceCreatedAtMs, checked.acceptanceCreatedAtMs) = (nowMs, nowMs)
        let service = await service(paying: [accepted])
        pass(minutes: 1)
        isEnabled.withLock { $0 = false }
        await wallet.set(allowances: [checked])
        let request = try request(madeAt: nowMs + 2 * 60 * 1000)
        await read([request], by: service)

        pass(minutes: 1)
        service.noteSwitch()
        isEnabled.withLock { $0 = true }
        await wallet.set(allowances: [accepted])
        await read([request], by: service)
        await read([request], by: service)
        XCTAssertEqual(payer.payments, [])

        let later = try self.request(2)
        await read([request, later], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [later.id])
    }

    func testAllowancesTurnedOffWhileOneIsPaidPayNoneAfterIt() async throws {
        let service = try await service(paying: [allowance()])
        payer.holdNext()
        try await wallet.set(requests: [request(1), request(2)])
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.isEmpty {
            await Task.yield()
        }

        isEnabled.withLock { $0 = false }
        await payer.release()
        await pass.value

        XCTAssertEqual(payer.payments.count, 1)
    }

    func testAllowancesTurnedOffAsALimitIsReachedTellOfNoneAndLeaveTheRequestToTheUser() async throws {
        let isEnabled = isEnabled
        for sats in [6000, 1500] as [UInt64] {
            startAfresh()
            let service = try await service(paying: [allowance()])
            let request = try request(sats: sats)

            if sats == 6000 {
                try await exceedOnePayment(request, by: service) { isEnabled.withLock { $0 = false } }
            } else {
                await useUpMonth(request, by: service) { isEnabled.withLock { $0 = false } }
            }
            XCTAssertEqual(told.withLock { $0 }, [], "\(sats) sats")
            XCTAssertTrue(try file.load().manualRequests.contains(request.id.key), "\(sats) sats")

            isEnabled.withLock { $0 = true }
            let paidBefore = payer.payments.count
            await read([request], by: service)
            XCTAssertEqual(payer.payments.count, paidBefore, "\(sats) sats: it came before they were turned on")
            XCTAssertEqual(told.withLock { $0 }, [], "\(sats) sats")
        }
    }

    func testAWalletThatClosesAsALimitIsReachedTellsOfItOnlyOnceItIsOpenAgain() async throws {
        let service = try await service(paying: [allowance()])
        let request = try request(sats: 6000)

        try await exceedOnePayment(request, by: service) { service.stop() }
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(told.withLock { $0 }, [])
        XCTAssertFalse(try file.load().manualRequests.contains(request.id.key))

        await read([request], by: service)
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: peer().publicKey, sats: 6000)])
    }

    func testAWalletThatStandsStillLooksForNothingToPay() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let service = try await service(paying: [allowance()])
        await read([], by: service)

        PaykitWalletPause.shared.set(true)
        try await read([request()], by: service)
        await service.payWaiting()?.value
        XCTAssertEqual(payer.payments, [])

        PaykitWalletPause.shared.set(false)
        try await read([request()], by: service)
        XCTAssertEqual(payer.payments.count, 1, "The user took it back")
    }

    func testAPauseFoundWhileTheWalletIsAskedForStartsNoPayment() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let isFound = OSAllocatedUnfairLock(initialState: false)
        let service = service(whileAskingForWallet: {
            if isFound.withLock({ $0 }) {
                PaykitWalletPause.shared.set(true)
            }
        })
        try await wallet.set(allowances: [allowance()])
        await read([], by: service)
        try await wallet.set(requests: [request()])

        isFound.withLock { $0 = true }
        let pass = await service.payWaiting()
        await pass?.value

        XCTAssertNil(pass)
        XCTAssertEqual(payer.payments, [])
    }

    func testAPauseFoundDuringAPaymentStartsNoFurtherOneUntilTheTakeBack() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let service = try await service(paying: [allowance()])
        payer.holdNext()
        let requests = try [request(1), request(2)]
        await wallet.set(requests: requests)
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()

        PaykitWalletPause.shared.set(true)
        await payer.release()
        await pass.value
        XCTAssertEqual(payer.payments.map(\.request), [requests[0].id])

        PaykitWalletPause.shared.set(false)
        await read(requests, by: service)
        XCTAssertEqual(payer.payments.map(\.request), requests.map(\.id))
    }

    func testAPauseThatPaykitRefusesAPaymentForIsKnownAtOnce() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        for refusal in [WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")), PaykitRequestsError.walletPaused] as [Error] {
            startAfresh()
            PaykitWalletPause.shared.set(false)
            let service = try await service(paying: [allowance()])
            payer.answer(.failure(refusal))

            try await read([request(1), request(2)], by: service)

            XCTAssertEqual(payer.payments.count, 1, "\(refusal): the next one would be refused too")
            XCTAssertTrue(PaykitWalletPause.shared.stands, "\(refusal)")
        }
    }

    func testARefusalForAPauseThatComesAfterTheTakeBackPausesNothing() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let service = try await service(paying: [allowance()])
        payer.answer(.failure(PaykitRequestsError.walletPaused))
        payer.holdNext()
        try await wallet.set(requests: [request()])
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()

        PaykitWalletPause.shared.set(false)
        await payer.release()
        await pass.value

        XCTAssertFalse(PaykitWalletPause.shared.stands)
    }

    func testAPauseFoundDuringAPaymentTellsOfNoLimitUntilTheTakeBack() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let service = try await service(paying: [allowance()])
        let requests = try [request(1), request(2, amount: PaykitBitcoin.amount(sats: 5001))]
        payer.holdNext()
        await wallet.set(requests: [requests[0]])
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()
        await wallet.set(requests: requests)
        _ = service.afterReceive(wallet, isReconciled: true)

        PaykitWalletPause.shared.set(true)
        await payer.release()
        await pass.value
        XCTAssertEqual(told.withLock { $0 }, [])

        PaykitWalletPause.shared.set(false)
        await read(requests, by: service)
        XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: peer().publicKey, sats: 5001)])
    }

    func testAPauseFoundAsALimitIsReachedTellsOfNoneUntilTheTakeBack() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        for sats in [6000, 1500] as [UInt64] {
            startAfresh()
            PaykitWalletPause.shared.set(false)
            let service = try await service(paying: [allowance()])
            let request = try request(sats: sats)

            if sats == 6000 {
                try await exceedOnePayment(request, by: service) { PaykitWalletPause.shared.set(true) }
            } else {
                await useUpMonth(request, by: service) { PaykitWalletPause.shared.set(true) }
            }
            XCTAssertEqual(told.withLock { $0 }, [], "\(sats) sats")
            XCTAssertFalse(try file.load().manualRequests.contains(request.id.key), "\(sats) sats")

            PaykitWalletPause.shared.set(false)
            payer.answer(.success(.refused(code: "allowance_limit")))
            await read([request], by: service)
            XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: peer().publicKey, sats: sats)])
        }
    }

    /// Paykit's refusal can also come only after the user took the wallet back.
    func testAPaymentRefusedForAPauseIsMadeAfterTheTakeBackUnlessItsAllowanceWaitsForTheResume() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let answers: [Result<PaykitPayResult?, Error>] = [
            .success(.refused(code: "paused")), .failure(WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))),
            .failure(PaykitRequestsError.walletPaused),
        ]
        for (answer, waitsForResume) in answers.flatMap({ [($0, false), ($0, true)] }) {
            let name = "\(answer), waits for the Resume \(waitsForResume)"
            startAfresh()
            payer.answer(answer)
            let service = try await service(paying: [allowance()])
            let request = try request()
            await read([request], by: service)
            XCTAssertEqual(payer.payments.count, 1, name)
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(waiting: [request.id]), "\(name): it doesn't open for the user")

            PaykitWalletPause.shared.set(false)
            try await wallet.set(allowances: [allowance(confirmationNeeded: waitsForResume)])
            await read([request], by: service)
            XCTAssertEqual(payer.payments.count, waitsForResume ? 1 : 2, name)

            try await service.leaveOpenRequests(resuming: Data([1]))
            try await wallet.set(allowances: [allowance()])
            await read([request], by: service)
            XCTAssertEqual(payer.payments.count, waitsForResume ? 1 : 2, "\(name): what is open at the Resume stays the user's")
            XCTAssertEqual(told.withLock { $0 }, [], name)
        }
    }

    func testAPaymentRefusedForAPauseAfterItBeganIsNeverMadeAgain() async throws {
        payer.answer(.success(.refused(code: "paused")))
        payer.holdNext()
        let service = try await service(paying: [allowance()])
        let request = try request()
        await wallet.set(requests: [request])
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()
        try store.save([Self.attempt("a1", for: request.id, state: .failed)])

        await payer.release()
        await pass.value
        await read([request], by: service)

        XCTAssertEqual(payer.payments.count, 1)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "It opens for the user")
    }

    // MARK: App in the background

    func testAPaymentStartsOnlyWhileTheAppIsInFrontAndOnceItIsAgain() async throws {
        let service = try await service(paying: [allowance()])
        isAppActive.withLock { $0 = false }
        try await read([request()], by: service)
        let covered = try await service.covered(among: [request()])
        XCTAssertEqual(payer.payments, [], "iOS could stop the app in the middle of it")
        XCTAssertEqual(covered, try .init(waiting: [request().id]))

        isAppActive.withLock { $0 = true }
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.count, 1)
    }

    /// The wallet opens and reads its feed before the app has signed the user in again.
    func testAPaymentWaitsUntilTheUserIsSignedIn() async throws {
        let service = try await service(paying: [allowance()])
        isSignedIn.withLock { $0 = false }
        try await read([request()], by: service)
        let covered = try await service.covered(among: [request()])
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(covered, try .init(waiting: [request().id]))

        isSignedIn.withLock { $0 = true }
        await service.payWaiting()?.value
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.count, 1)
    }

    @MainActor
    func testTheUserIsSignedInWhileTheProfileOnScreenHasASession() {
        let shown = PaykitAutomaticPayments.profile
        defer { PaykitAutomaticPayments.profile = shown }
        PaykitAutomaticPayments.profile = nil
        XCTAssertFalse(PaykitAutomaticPayments.isSignedIn)

        let profile = PubkyProfileManager()
        PaykitAutomaticPayments.profile = profile
        XCTAssertFalse(PaykitAutomaticPayments.isSignedIn)
        profile.publicKey = "pubkyme"
        XCTAssertFalse(PaykitAutomaticPayments.isSignedIn, "Its session isn't restored yet")
        profile.authState = .authenticated
        XCTAssertTrue(PaykitAutomaticPayments.isSignedIn)
    }

    func testAnAppThatLeavesDuringAPaymentStartsNoFurtherOneUntilItIsBack() async throws {
        let service = try await service(paying: [allowance()])
        payer.holdNext()
        try await wallet.set(requests: [request(1), request(2)])
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.isEmpty {
            await Task.yield()
        }

        isAppActive.withLock { $0 = false }
        await payer.release()
        await pass.value
        XCTAssertEqual(payer.payments.count, 1)

        isAppActive.withLock { $0 = true }
        await service.payWaiting()?.value
        XCTAssertEqual(payer.payments.count, 2)
    }

    func testTheAppKeepsRunningUntilAPaymentHasEnded() async throws {
        let running = OSAllocatedUnfairLock(initialState: (next: 1, names: [UIBackgroundTaskIdentifier: String]()))
        let (begin, end) = (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask)
        defer {
            Bitkit.BackgroundTime.beginTask = begin
            Bitkit.BackgroundTime.endTask = end
        }
        Bitkit.BackgroundTime.beginTask = { name, _ in
            running.withLock {
                let identifier = UIBackgroundTaskIdentifier(rawValue: $0.next)
                $0.next += 1
                $0.names[identifier] = name
                return identifier
            }
        }
        Bitkit.BackgroundTime.endTask = { identifier in running.withLock { $0.names[identifier] = nil } }
        let isHeld = { running.withLock { $0.names.values.contains("paykit automatic payment") } }
        let service = try await service(paying: [allowance()])
        payer.holdNext()
        try await wallet.set(requests: [request()])
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.isEmpty {
            await Task.yield()
        }

        XCTAssertTrue(isHeld())
        await payer.release()
        await pass.value
        XCTAssertFalse(isHeld())
    }

    func testAWalletWhoseFirstReadIsNotDonePaysNothingYetWhenTheAppComesInFront() async throws {
        try await wallet.set(allowances: [allowance()])
        try await wallet.set(requests: [request()])

        let pass = await service().payWaiting()

        XCTAssertNil(pass)
        XCTAssertEqual(payer.payments, [])
    }

    func testAWalletOpenedAgainPaysNothingInFrontBeforeItsOwnFirstRead() async throws {
        let service = service()
        await service.afterReceive(FakeWallet(), isReconciled: true).value
        service.stop()
        try await wallet.set(allowances: [allowance()])
        try await wallet.set(requests: [request()])

        let pass = await service.payWaiting()

        XCTAssertNil(pass)
        XCTAssertEqual(payer.payments, [])
    }

    /// As after a start whose read of the feed was cut off in the middle: the wallet still lists a request that the last page cancels.
    func testARequestTheRestOfTheFeedCancelsIsntPaidThoughTheAppComesInFrontBefore() async throws {
        let allowance = try allowance()
        await service(paying: [allowance]).stop()
        wallet = FakeWallet()
        await wallet.set(allowances: [allowance])
        let (cancelled, open) = try (request(1), request(2))
        await wallet.set(requests: [cancelled, open])
        let service = service()
        for _ in 1 ... 2 {
            let pass = await service.payWaiting()
            XCTAssertNil(pass)
        }
        XCTAssertEqual(payer.payments, [])

        try await read([request(1, status: .cancelled), open], by: service)
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [open.id])
    }

    // MARK: Limits

    func testARequestAboveALimitIsTheUsersForGoodAndToldOnce() async throws {
        let counterparty = try peer().publicKey
        for (name, allowance) in try [
            ("payment", allowance(perPayment: 1499)),
            ("month", allowance(perPayment: 5000, monthly: 1499)),
        ] {
            told.withLock { $0 = [] }
            canPay.withLock { $0 = false }
            await wallet.set(requests: [])
            let service = await service(paying: [allowance])
            let request = try request()
            await read([request], by: service)
            await read([request], by: service)
            await read([request], by: self.service())

            XCTAssertEqual(payer.payments, [], name)
            XCTAssertEqual(told.withLock { $0 }, [.limitReached(counterparty: counterparty, sats: 1500)], "\(name): also while nothing can be paid")
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    func testARequestTheMonthHasNoRoomForStaysTheUsersNextMonthToo() async throws {
        payer.answer(.success(.refused(code: "allowance_limit")))
        let service = try await service(paying: [allowance()])
        let request = try request()

        await read([request], by: service)
        await read([request], by: self.service())

        XCTAssertEqual(payer.payments.count, 1, "Paykit alone would pay it once the month is over")
        XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: peer().publicKey, sats: 1500)])
    }

    func testARequestIsPaidOnlyUnderAnAllowanceItCameAfter() async throws {
        for (index, isWithinLimits) in [false, true].enumerated() {
            try? FileManager.default.removeItem(at: file.url)
            await wallet.set(requests: [])
            told.withLock { $0 = [] }
            let paidBefore = payer.payments.count
            let first = try allowance(1, perPayment: isWithinLimits ? 5000 : 100)
            let service = await service(paying: [first])
            let request = try request(UInt8(index + 1))
            if isWithinLimits {
                // It waits under the first one, whose month then turns out to be used up.
                canPay.withLock { $0 = false }
                await read([request], by: service)
                payer.answer(.success(.refused(code: "allowance_limit")))
            }

            pass(minutes: 1)
            try await wallet.set(allowances: [first, allowance(2)])
            await read([request], by: service)
            canPay.withLock { $0 = true }
            await read([request], by: service)

            let paid = payer.payments.dropFirst(paidBefore).map(\.allowance)
            XCTAssertEqual(paid, isWithinLimits ? [1] : [], "within limits: \(isWithinLimits)")
            let limit = try PaykitAllowanceEvent.limitReached(counterparty: peer().publicKey, sats: 1500)
            XCTAssertEqual(told.withLock { $0 }, [limit], "within limits: \(isWithinLimits)")
        }
    }

    func testNoLimitIsToldOfARequestThatIsOverOrTheUsersByThen() async throws {
        let changes: [(name: String, change: (PaykitAutomaticPayments, OneTimeRequest) async -> Void)] = [
            ("cancelled", { _, request in
                var cancelled = request
                cancelled.status = .cancelled
                await self.wallet.set(requests: [cancelled])
            }),
            ("paid by hand", { service, request in service.leaveToUser(request.id) }),
            ("declined offline", { _, request in
                var declined = request
                declined.manualOnly = true
                await self.wallet.set(requests: [declined])
            }),
        ]
        for (index, (name, change)) in changes.enumerated() {
            payer.answer(.success(.refused(code: "allowance_limit")))
            payer.holdNext()
            let service = try await service(paying: [allowance()])
            let request = try request(UInt8(index + 1))
            await wallet.set(requests: [request])
            let pass = service.afterReceive(wallet, isReconciled: true)
            await payer.waitUntilHeld()

            await change(service, request)
            await payer.release()
            await pass.value

            XCTAssertEqual(told.withLock { $0 }, [], name)
        }
        XCTAssertEqual(payer.payments.count, changes.count)
    }

    func testNoLimitIsToldOfARequestAboveItThatTheUserDeclinedOffline() async throws {
        let service = try await service(paying: [allowance()])
        let request = try request(sats: 6000)
        var declined = request
        declined.manualOnly = true

        try await exceedOnePayment(request, by: service) { [wallet, declined] in await wallet?.set(requests: [declined]) }

        XCTAssertEqual(told.withLock { $0 }, [])
        XCTAssertFalse(try file.load().manualRequests.contains(request.id.key), "Paykit keeps it as the user's own")
    }

    func testAnotherAllowanceWithTheContactIsTriedBeforeTheLimitIsReached() async throws {
        payer.answer(.success(.refused(code: "allowance_limit")))
        let service = try await service(paying: [allowance(1), allowance(2, perPayment: 100), allowance(3)])

        try await read([request()], by: service)

        XCTAssertEqual(payer.payments.map(\.allowance), [1, 3])
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    /// The other one pays it once Paykit can read it again or has checked its acceptance, whenever in a pass that is.
    func testARequestAboveTheLimitOfOneAllowanceWaitsForAnotherThatGoesOnToPay() async throws {
        // Nil for one that Paykit can't read.
        for lists in [1, 2, 3, 4, 5, 6, nil] {
            var (larger, smaller, checked) = try (
                allowance(1), allowance(2, perPayment: 500), allowance(1, status: .awaitingConflictCheck)
            )
            larger.acceptanceCreatedAtMs = nowMs
            smaller.acceptanceCreatedAtMs = nowMs
            checked.acceptanceCreatedAtMs = nowMs
            let service = await service(paying: [larger, smaller])
            pass(minutes: 1)
            let request = try request()
            await wallet.set(requests: [request])
            if let lists {
                await wallet.set(allowances: [checked, smaller])
                await wallet.bring(after: lists, allowances: [larger, smaller], requests: [request])
            } else {
                await wallet.leaveOut(allowances: [1])
            }
            for _ in 1 ... 3 {
                service.noteRead()
                await service.afterReceive(wallet, isReconciled: true).value
            }
            await wallet.leaveOut()
            await wallet.set(allowances: [larger, smaller])
            await read([request], by: service)

            let name = lists.map { "checked until list \($0)" } ?? "left out"
            XCTAssertEqual(payer.payments, [Payment(request: request.id, allowance: 1, sats: 1500)], name)
            XCTAssertEqual(told.withLock { $0 }, [], name)
            startAfresh()
        }
    }

    func testARequestAboveTheLimitWaitsForAnAllowanceLeftOutSinceTheAppStarted() async throws {
        _ = try await service(paying: [allowance(1), allowance(2, perPayment: 500)])
        await wallet.leaveOut(allowances: [1])
        let restarted = service()
        let request = try request()
        await read([request], by: restarted)
        await read([request], by: restarted)
        XCTAssertEqual(told.withLock { $0 }, [])

        await wallet.leaveOut()
        await read([request], by: restarted)

        XCTAssertEqual(payer.payments, [Payment(request: request.id, allowance: 1, sats: 1500)])
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    func testARequestTheMonthHasNoRoomForWaitsForAnAllowanceThatCameMeanwhile() async throws {
        var (first, other) = try (allowance(1), allowance(2))
        (first.acceptanceCreatedAtMs, other.acceptanceCreatedAtMs) = (nowMs, nowMs)
        let service = await service(paying: [first])
        pass(minutes: 1)
        let request = try request()

        await useUpMonth(request, by: service) { [first, other] in await wallet.set(allowances: [first, other]) }
        XCTAssertEqual(told.withLock { $0 }, [])
        payer.answer(.success(.refused(code: "allowance_limit")))
        await read([request], by: service)

        XCTAssertEqual(payer.payments.map(\.allowance), [1, 1, 2])
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    func testALimitIsReachedOnlyOnceTheAllowancesCouldBeLookedAtAgain() async throws {
        let service = try await service(paying: [allowance()])
        let request = try request()

        await useUpMonth(request, by: service) { await wallet.failNextRead() }
        XCTAssertEqual(told.withLock { $0 }, [])
        await useUpMonth(request, by: service) {}

        XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: peer().publicKey, sats: 1500)])
    }

    func testARequestAboveTheLimitDoesntWaitForAnAllowanceThatWontPayIt() async throws {
        let changes: [(name: String, change: (inout AllowanceView) -> Void)] = [
            ("another app's", { $0.executorAppId = Data(repeating: 8, count: 16) }),
            ("paused", { $0.confirmationNeeded = true }),
            ("too small", { $0.terms = PaykitWalletAllowances.terms(perPaymentSats: 1000, monthlySats: 50000) }),
        ]
        for (name, change) in changes {
            var checked = try allowance(1, status: .awaitingConflictCheck)
            checked.acceptanceCreatedAtMs = nowMs
            change(&checked)
            let service = try await service(paying: [checked, allowance(2, perPayment: 500)])
            pass(minutes: 1)
            try await read([request()], by: service)

            XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: peer().publicKey, sats: 1500)], name)
            startAfresh()
        }
    }

    // MARK: Waiting

    func testARequestWaitsUntilTheSpendingBalanceCanPayIt() async throws {
        canPay.withLock { $0 = false }
        let service = try await service(paying: [allowance()])
        let request = try request()
        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(waiting: [request.id]), "Shown, but it doesn't open on its own meanwhile")

        canPay.withLock { $0 = true }
        await read([request], by: service)
        XCTAssertEqual(payer.payments.count, 1)
    }

    func testARequestWaitsForTheContactsPaymentListAndForPaykitWithoutShowingBetweenReads() async throws {
        payer.answer(.success(.refused(code: "waiting_for_list")), .success(.refused(code: "client_not_now")))
        let service = try await service(paying: [allowance()])
        let request = try request()

        for _ in 0 ..< 2 {
            await read([request], by: service)
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(hidden: [request.id]))
        }

        await read([request], by: service)
        XCTAssertEqual(payer.payments.count, 3)
        let afterwards = await service.covered(among: [request])
        XCTAssertEqual(afterwards, .init())
    }

    /// Before a read finds the loss, and while the account that started again lists its records or awaits the keys to them.
    func testARequestWaitsWhileTheAccountIsLostOrItsRecordsAreNotListedYet() async throws {
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        var refusals: [(name: String, answer: Result<PaykitPayResult?, Error>)] = [
            "records_unlisted", "records_not_listed", "floor_unreadable", "stopped", "alarm", "chain", "recovery_required",
            "own_recovery_required", "dispatch_recovery_required", "dispatch_not_found", "dispatch_stale_generation",
            "dispatch_not_current", "gone", "scope_keys_awaited",
        ].map { ($0, .success(.refused(code: $0))) }
        for code in ["recovery_required", "dispatch_not_current", "gone"] {
            refusals.append(("\(code), thrown", .failure(WalletError.Recovery(failure: PaykitFakeFailure(code: code)))))
        }
        refusals.append((
            "scope_keys_awaited, thrown", .failure(WalletError.RetryLater(failure: PaykitFakeFailure(code: "scope_keys_awaited")))
        ))
        for (name, answer) in refusals {
            startOver()
            payer.answer(answer)
            let service = try await service(paying: [allowance()])
            let request = try request()

            await read([request], by: service)
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(hidden: [request.id]), name)

            await read([request], by: service)
            XCTAssertEqual(try store.load().map(\.state), [.paid], name)
        }
        XCTAssertEqual(handedBack.withLock { $0 }, 0, "None opens for the user")
    }

    func testARequestRefusedInAnOutageIsPaidOnceByTheNextReadUnlessTheUserPaidIt() async throws {
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        var outages: [(name: String, answer: Result<PaykitPayResult?, Error>)] = [
            "identity_unavailable", "dispatch_unavailable", "transport", "homeserver", "transport_no_answer",
        ].map { ($0, .success(.refused(code: $0))) }
        // As when the destinations can't be read before the payment.
        outages += [
            ("transport, thrown", .failure(WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")))),
            ("transport_no_answer, thrown", .failure(WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))),
        ]
        for (outage, answer) in outages {
            for isPaidByHand in [false, true] {
                let name = "\(outage), paid by hand: \(isPaidByHand)"
                startOver()
                payer.answer(answer)
                let service = try await service(paying: [allowance()])
                let request = try request()

                await read([request], by: service)
                let covered = await service.covered(among: [request])
                XCTAssertEqual(covered, .init(hidden: [request.id]), name)
                date.withLock { $0 += PaykitAutomaticPayments.hiddenWait }
                let afterwards = await service.covered(among: [request])
                XCTAssertEqual(afterwards, .init(waiting: [request.id]), "\(name): the user can pay it after a minute")

                if isPaidByHand {
                    service.leaveToUser(request.id)
                }
                for _ in 0 ..< 2 {
                    await read([request], by: service)
                }
                XCTAssertEqual(payer.payments.count, isPaidByHand ? 1 : 2, "\(name): with the refused one")
                XCTAssertEqual(try store.load().map(\.state), isPaidByHand ? [] : [.paid], name)
            }
        }
        XCTAssertEqual(handedBack.withLock { $0 }, 0, "None opens for the user")
    }

    /// The contact's apps can't be confirmed, or the request is priced only with exchange rates, which no Allowance pays.
    func testARequestThatNoAllowanceCanPayIsTheUsers() async throws {
        for code in ["identity_unconfirmed", "unsupported_endpoint"] {
            payer = Payer(store: store)
            payer.answer(.success(.refused(code: code)))
            let service = try await service(paying: [allowance()])
            let request = try request()

            for _ in 0 ..< 2 {
                await read([request], by: service)
                let covered = await service.covered(among: [request])
                XCTAssertEqual(covered, .init(), code)
            }

            XCTAssertEqual(payer.payments.count, 1, code)
        }
    }

    /// Another app of the user's may have paid it, and Paykit leaves it to them.
    func testARequestThatWaitedSinceBeforeALossIsNotPaidByItselfAfterIt() async throws {
        for (status, manualOnly) in [(OneTimeRequestStatus.mayBePaid, false), (.open, true)] {
            startOver()
            payer.answer(.success(.refused(code: "recovery_required")))
            let service = try await service(paying: [allowance()])
            try await read([request()], by: service)

            let since = try request(status: status, manualOnly: manualOnly)
            for _ in 0 ..< 2 {
                await read([since], by: service)
            }

            XCTAssertEqual(payer.payments.count, 1, "\(status)")
            let covered = await service.covered(among: [since])
            XCTAssertEqual(covered, .init(), "\(status)")
        }
    }

    func testARequestThatWaitsAMinuteForTheContactsPaymentListShowsAndIsStillPaid() async throws {
        let refused = Result<PaykitPayResult?, Error>.success(.refused(code: "waiting_for_list"))
        payer.answer(refused, refused, refused)
        let service = try await service(paying: [allowance()])
        let request = try request()

        await read([request], by: service)
        date.withLock { $0 += PaykitAutomaticPayments.hiddenWait - 1 }
        await read([request], by: service)
        let firstMinute = await service.covered(among: [request])
        XCTAssertEqual(firstMinute, .init(hidden: [request.id]))

        date.withLock { $0 += 1 }
        await read([request], by: service)
        let afterwards = await service.covered(among: [request])
        XCTAssertEqual(afterwards, .init(waiting: [request.id]))

        await read([request], by: service)
        XCTAssertEqual(try store.load().map(\.state), [.paid], "The list came")
    }

    func testTheListsLearnThatARequestWaitedAMinuteWithoutAnotherRead() async throws {
        payer.answer(.success(.refused(code: "read_again")), .success(.refused(code: "read_again")))
        let waits = OSAllocatedUnfairLock(initialState: [Duration]())
        let minute = AsyncStream<Void>.makeStream()
        let service = service(sleep: { duration in
            waits.withLock { $0.append(duration) }
            for await _ in minute.stream {}
        })
        try await wallet.set(allowances: [allowance()])
        await read([], by: service)
        await read([], by: service)
        let request = try request()
        await read([request], by: service)
        await read([request], by: service)

        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        date.withLock { $0 += PaykitAutomaticPayments.hiddenWait }
        minute.continuation.finish()
        await fulfillment(of: [told], timeout: 5)

        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(waiting: [request.id]))
        XCTAssertEqual(waits.withLock { $0 }, [.seconds(60)], "Once, from when it began to wait")
    }

    func testAWaitingRequestThatShowsDoesNotHideWhileItIsTriedAgain() async throws {
        payer.answer(.success(.refused(code: "waiting_for_list")))
        let service = try await service(paying: [allowance()])
        let request = try request()
        await read([request], by: service)
        date.withLock { $0 += PaykitAutomaticPayments.hiddenWait }

        payer.holdNext()
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.count < 2 {
            await Task.yield()
        }
        let meanwhile = await service.covered(among: [request])
        XCTAssertEqual(meanwhile, .init(waiting: [request.id]))
        await payer.release()
        await pass.value
    }

    func testADeferredRequestShowsAgainOnceItCannotBePaidAutomatically() async throws {
        payer.answer(.success(.refused(code: "waiting_for_list")), .success(.refused(code: "waiting_for_list")))
        let service = try await service(paying: [allowance()])
        let request = try request()
        await read([request], by: service)

        canPay.withLock { $0 = false }
        await read([request], by: service)
        let waiting = await service.covered(among: [request])
        XCTAssertEqual(waiting, .init(waiting: [request.id]), "The node can't pay it")

        canPay.withLock { $0 = true }
        await read([request], by: service)
        let hidden = await service.covered(among: [request])
        XCTAssertEqual(hidden, .init(hidden: [request.id]))
        try await wallet.set(allowances: [allowance(status: .ended)])
        let ended = await service.covered(among: [request])
        XCTAssertEqual(ended, .init(), "The Allowance ended")
    }

    func testTheListsLearnThatTheAllowanceOfAHiddenRequestEnded() async throws {
        payer.answer(.success(.refused(code: "waiting_for_list")))
        let service = try await service(paying: [allowance()])
        let request = try request()
        await read([request], by: service)
        try await wallet.set(allowances: [allowance(status: .ended)])

        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        await service.payWaiting()?.value

        await fulfillment(of: [told], timeout: 5)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init())
    }

    func testEveryRequestOfAPassIsHiddenFromItsStart() async throws {
        let service = try await service(paying: [allowance()])
        let requests = try [request(1), request(2)]
        await wallet.set(requests: requests)
        payer.holdNext()
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.isEmpty {
            await Task.yield()
        }

        let meanwhile = await service.covered(among: requests)
        XCTAssertEqual(meanwhile, .init(hidden: Set(requests.map(\.id))))
        await payer.release()
        await pass.value
        let afterwards = await service.covered(among: requests)
        XCTAssertEqual(afterwards, .init())
    }

    func testARequestTheUserIsPayingIsTheirs() async throws {
        let service = try await service(paying: [allowance()])
        let request = try request()
        canPay.withLock { $0 = false }
        await read([request], by: service)

        service.leaveToUser(request.id)
        canPay.withLock { $0 = true }
        await read([request], by: service)
        await read([request], by: self.service())

        XCTAssertEqual(payer.payments, [])
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init())
    }

    func testARequestTheUserIsPayingIsTheirsAlsoWhenThatCantBeWrittenDown() async throws {
        let service = try await service(paying: [allowance()])
        let kept = try Data(contentsOf: file.url)
        try Data("not a state".utf8).write(to: file.url)
        let request = try request()

        service.leaveToUser(request.id)
        try kept.write(to: file.url)
        await read([request], by: service)
        await read([request], by: self.service())

        XCTAssertEqual(payer.payments, [], "The next read writes it down")
    }

    /// As when its decline fails: it is still open, and only the note says that it is the user's.
    func testARequestDeclinedDuringAPassThatBeganBeforeItCameStaysTheUsersAfterARestart() async throws {
        let service = try await service(paying: [allowance()])
        let request = try request()
        await wallet.setWhileAskedForContact { [wallet] in
            await wallet?.set(requests: [request])
            service.leaveToUser(request.id)
        }
        await read([], by: service)

        await read([request], by: self.service())

        XCTAssertEqual(payer.payments, [])
    }

    /// A record that couldn't be read can look like a held Allowance, so nothing is left to the user before the next read says so too.
    func testARequestOfAHeldAllowanceIsAskedForAgainAfterTheNextReadBeforeItIsTheUsers() async throws {
        let held = Result<PaykitPayResult?, Error>.success(.refused(code: "allowance_execution_held"))
        payer.answer(held, held, held)
        let service = try await service(paying: [allowance()])
        let request = try request()
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }

        await read([request], by: service)
        await service.payWaiting()?.value
        let waiting = await service.covered(among: [request])
        XCTAssertEqual(waiting.hidden, [request.id], "It waits for the next read")

        await read([request], by: service)
        await read([request], by: service)

        XCTAssertEqual(payer.payments.count, 3)
        XCTAssertEqual(handedBack.withLock { $0 }, 1)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "It is the user's now")
    }

    /// Without the node Paykit holds an Allowance with an attempt it can't be told the end of, which only the node can
    /// lift: the request waits for it, while another Allowance pays.
    func testARequestHeldWhileTheNodeIsOffWaitsForItAndIsPaidOnceWhileAnotherAllowancePays() async throws {
        let isNodeRunning = OSAllocatedUnfairLock(initialState: false)
        payer.heldAllowance = 1
        let service = service(isNodeRunning: { isNodeRunning.withLock { $0 } })
        try await wallet.set(allowances: [allowance(), allowance(2, of: 5)])
        await read([], by: service)
        await read([], by: service)
        let requests = try [request(), request(2, from: 5)]
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }

        for _ in 0 ..< 3 {
            await read(requests, by: service)
            await service.payWaiting()?.value
        }

        XCTAssertEqual(handedBack.withLock { $0 }, 0, "Nothing is left to the user, however often it was held")
        XCTAssertEqual(told.withLock { $0.count }, 0, "And nothing is told")
        XCTAssertTrue(payer.payments.contains { $0.allowance == 2 }, "The other Allowance pays")

        isNodeRunning.withLock { $0 = true }
        payer.heldAllowance = nil
        let before = payer.payments.filter { $0.allowance == 1 }.count
        await service.payWaiting()?.value
        await read(requests, by: service)

        XCTAssertEqual(payer.payments.filter { $0.allowance == 1 }.count, before + 1, "Paid once, now that the node runs")
    }

    func testWithoutTheNodeOnlyWhatItsAbsenceCausesWaits() async throws {
        func answer(_ result: Result<PaykitPayResult?, Error>, isNodeRunning: Bool = false) async throws -> PaykitPayResult? {
            try await PaykitAutomaticPayments.waitingWithoutNode(isNodeRunning: { isNodeRunning }) { try result.get() }
        }
        let waiting = PaykitPayResult.refused(code: PaykitAutomaticPayments.nodeOffCode)

        for code in ["allowance_execution_held", "method_not_submitted"] {
            let refused = try await answer(.success(.refused(code: code)))
            let thrown = try await answer(.failure(WalletError.NotSent(failure: PaykitFakeFailure(code: code))))
            XCTAssertEqual(refused, waiting, code)
            XCTAssertEqual(thrown, waiting, code)
        }
        for code in ["destination", "destination_changed", "allowance_limit"] {
            let refused = try await answer(.success(.refused(code: code)))
            XCTAssertEqual(refused, .refused(code: code))
        }
        do {
            _ = try await answer(.failure(URLError(.notConnectedToInternet)))
            XCTFail("Another error must come through")
        } catch is URLError {}
        let limit = try await answer(.success(.refused(code: "allowance_limit")))
        let unknown = try await answer(.success(.unknown))
        let withNode = try await answer(.success(.refused(code: "destination")), isNodeRunning: true)

        XCTAssertEqual(limit, .refused(code: "allowance_limit"))
        XCTAssertEqual(unknown, .unknown)
        XCTAssertEqual(withNode, .refused(code: "destination"))
        XCTAssertTrue(PaykitAutomaticPayments.waitingCodes.contains(PaykitAutomaticPayments.nodeOffCode))
    }

    func testANodeThatStopsWhilePayingCountsAsOff() async throws {
        let waiting = PaykitPayResult.refused(code: PaykitAutomaticPayments.nodeOffCode)
        for code in ["allowance_execution_held", "method_not_submitted"] {
            var isNodeRunning = true
            let refused = try await PaykitAutomaticPayments.waitingWithoutNode(isNodeRunning: { isNodeRunning }) {
                isNodeRunning = false
                return .refused(code: code)
            }
            isNodeRunning = true
            let thrown = try await PaykitAutomaticPayments.waitingWithoutNode(isNodeRunning: { isNodeRunning }) {
                isNodeRunning = false
                throw WalletError.NotSent(failure: PaykitFakeFailure(code: code))
            }

            XCTAssertEqual(refused, waiting, code)
            XCTAssertEqual(thrown, waiting, code)
        }
    }

    /// There is no node here, so this doesn't show that a running one holds nothing back.
    func testSparkGettingReadyPaysWhatWaitedOnce() async throws {
        let service = try await service(paying: [allowance()])
        canPay.withLock { $0 = false }
        try await read([request()], by: service)
        canPay.withLock { $0 = true }

        await service.sparkSendableChanged(from: nil, to: 1000)?.value
        await service.sparkSendableChanged(from: nil, to: 1000)?.value

        XCTAssertEqual(payer.payments.count, 1)
    }

    func testOnlyMoreFromSparkPaysWhatWaited() async throws {
        let service = try await service(paying: [allowance()])
        canPay.withLock { $0 = false }
        try await read([request()], by: service)
        canPay.withLock { $0 = true }

        for (before, now) in [(1000, 1000), (1000, 10), (1000, nil), (nil, nil)] as [(UInt64?, UInt64?)] {
            let pass = await service.sparkSendableChanged(from: before, to: now)
            XCTAssertNil(pass, "\(String(describing: before)) to \(String(describing: now))")
        }
        XCTAssertEqual(payer.payments.count, 0)

        await service.sparkSendableChanged(from: 1000, to: 1001)?.value

        XCTAssertEqual(payer.payments.count, 1)
    }

    func testACoveredRequestCancelledWhileItWaitsForSparkIsNeverPaid() async throws {
        let isNodeRunning = OSAllocatedUnfairLock(initialState: false)
        try await wallet.set(allowances: [allowance()])
        let service = service(isNodeRunning: { isNodeRunning.withLock { $0 } })
        await read([], by: service)
        await read([], by: service)
        let (first, second, open) = try (request(1), request(2), request(3))
        let cancelled = try [request(1, status: .cancelled), request(2, status: .cancelled)]
        canPay.withLock { $0 = false }
        await read([first, second, open], by: service)
        // That the first one is cancelled comes with a read of the feed during the wait.
        await read([cancelled[0], second, open], by: service)
        XCTAssertEqual(payer.payments, [])

        // That the second one is cancelled comes only with the read made before a payment.
        let wallet = try XCTUnwrap(wallet)
        whileAskedToPay.withLock { $0 = { await wallet.set(requests: [cancelled[0], cancelled[1], open], isTold: false) } }
        canPay.withLock { $0 = true }
        await service.sparkSendableChanged(from: nil, to: 1000)?.value
        XCTAssertEqual(payer.payments.map(\.request), [open.id])

        isNodeRunning.withLock { $0 = true }
        await read(cancelled + [open], by: service)
        await service.payWaiting()?.value
        XCTAssertEqual(payer.payments.map(\.request), [open.id])
    }

    func testWithoutTheNodeAPauseACancelledTaskAndAClosedWalletComeThrough() async throws {
        let paused = try await PaykitAutomaticPayments.waitingWithoutNode(isNodeRunning: { false }) { .refused(code: "paused") }
        let lost = try await PaykitAutomaticPayments.waitingWithoutNode(isNodeRunning: { false }, isStoreLost: { true }) {
            .refused(code: "destination")
        }
        XCTAssertEqual(paused, .refused(code: "paused"))
        XCTAssertEqual(lost, .refused(code: "destination"))

        for error: Error in [PaykitRequestsError.walletPaused, PaykitRequestsError.walletUnavailable, CancellationError()] {
            do {
                _ = try await PaykitAutomaticPayments.waitingWithoutNode(isNodeRunning: { false }) { throw error }
                XCTFail("\(error) must come through")
            } catch let thrown {
                XCTAssertEqual(String(describing: thrown), String(describing: error))
            }
        }
    }

    /// As when the node starts, which has what follows a read go by the last one again.
    func testAReadFollowedAgainIsNoNewReadForAHeldAllowance() async throws {
        let held = Result<PaykitPayResult?, Error>.success(.refused(code: "allowance_execution_held"))
        payer.answer(held, held)
        let service = try await service(paying: [allowance()])
        let request = try request()
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        await wallet.set(requests: [request])
        service.noteRead()

        for _ in 0 ..< 2 {
            await service.afterReceive(wallet, isReconciled: true).value
        }

        XCTAssertEqual(payer.payments.count, 2)
        XCTAssertEqual(handedBack.withLock { $0 }, 0)
    }

    func testARequestFromBeforeAnAllowanceStaysTheUsersBesideARecordThatNeverOpens() async throws {
        let unreadable = try allowance(2)
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        await wallet.leaveOut(allowances: [2], forGood: true)
        let service = await service(paying: [unreadable])
        // By the contact's clock, which is ahead, newer than the acceptance.
        let request = try request(1, from: 5, madeAt: nowMs + 1000)

        await read([request], by: service)
        await wallet.set(allowances: [unreadable, new])
        await read([request], by: service)
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [])
    }

    func testARequestStaysTheUsersThroughAReadThatPutsOffAnotherContactsMessage() async throws {
        let other = try allowance(2, of: 6)
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        let service = await service(paying: [other])
        // By the contact's clock, which is ahead, newer than the acceptance.
        let request = try request(1, from: 5, madeAt: nowMs + 1000)
        unjudged.withLock { $0 = [other.counterparty] }
        await wallet.set(requests: [request])
        await service.afterReceive(wallet, isReconciled: true, end: .deferred).value

        unjudged.withLock { $0 = [] }
        await wallet.set(allowances: [other, new])
        await read([request], by: service)
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [])
    }

    /// The message put off can be the answer to the second one. The first pays nothing that was there before it goes on.
    func testARequestStaysTheUsersBesideAPausedAllowanceOfItsContactWhenAnotherOneStarts() async throws {
        let paused = try allowance(1, confirmationNeeded: true)
        var second = try allowance(2)
        second.acceptanceCreatedAtMs = nowMs
        let service = await service(paying: [paused])
        // By the contact's clock, which is ahead, newer than the acceptance.
        let request = try request(1, madeAt: nowMs + 1000)
        await wallet.set(requests: [request])
        await service.afterReceive(wallet, isReconciled: true, end: .deferred).value
        XCTAssertEqual(try file.load().manualRequests, [request.id.key])

        await wallet.set(allowances: [paused, second])
        await read([request], by: service)
        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
    }

    /// Its date alone doesn't tell, as the contact's clock can be ahead.
    func testARequestThatOneAllowanceCoversIsntPaidUnderOneThatStartedAfterIt() async throws {
        for isRestarted in [true, false] {
            let first = try allowance(1)
            var second = try allowance(2)
            second.proposedHere = false
            second.acceptanceCreatedAtMs = nowMs
            var service = await service(paying: [first])
            canPay.withLock { $0 = false }
            // As far ahead as a clock may be.
            let waiting = try request(1, madeAt: nowMs + 5 * 60000)
            await read([waiting], by: service)
            await wallet.set(allowances: [first, second])
            await read([waiting], by: service)
            await read([waiting], by: service)
            XCTAssertEqual(service.awaitingRead, [:], "The second one started")
            if isRestarted {
                service = self.service()
            }
            canPay.withLock { $0 = true }

            // The first one's month is used up.
            payer.answer(.success(.refused(code: "allowance_limit")), .success(.refused(code: "allowance_limit")))
            await read([waiting], by: service)
            XCTAssertEqual(payer.payments.map(\.allowance), [1], "restarted: \(isRestarted)")

            pass(minutes: 6)
            let newer = try request(2)
            await read([waiting, newer], by: service)
            let paid = payer.payments.filter { $0.request == newer.id }
            XCTAssertEqual(paid.map(\.allowance), [1, 2], "restarted: \(isRestarted)")
            startOver()
        }
    }

    /// Both dates are by the contact's clock, so only the order in which the two came tells.
    func testARequestThatOneAllowanceCoversIsntPaidUnderOneWhoseAcceptanceComesLater() async throws {
        for isRestarted in [true, false] {
            let first = try allowance(1)
            var second = try allowance(2)
            second.acceptanceCreatedAtMs = nowMs
            var service = await service(paying: [first])
            canPay.withLock { $0 = false }
            pass(minutes: 1)
            let waiting = try request(1)
            await read([waiting], by: service)
            await look(by: service)
            if isRestarted {
                service = self.service()
            }

            // The next read brings a request with the acceptance.
            await wallet.set(allowances: [first, second])
            let newer = try request(2)
            await read([waiting, newer], by: service)
            canPay.withLock { $0 = true }
            // The first one's month is used up.
            payer.answer(.success(.refused(code: "allowance_limit")), .success(.refused(code: "allowance_limit")))
            await read([waiting, newer], by: service)

            let paid = { [payer] (id: RequestId) in payer!.payments.filter { $0.request == id }.map(\.allowance) }
            XCTAssertEqual(paid(waiting.id), [1], "restarted: \(isRestarted)")
            XCTAssertEqual(paid(newer.id), [1, 2], "restarted: \(isRestarted)")
            startOver()
        }
    }

    /// Nothing says what covers the request then, also when all of them can be read again right after.
    func testAnAllowanceOfALaterReadLeavesOutWhatWaitedWhileNotAllOfThemCouldBeRead() async throws {
        let first = try allowance(1)
        var second = try allowance(2)
        second.acceptanceCreatedAtMs = nowMs
        let service = await service(paying: [first])
        canPay.withLock { $0 = false }
        pass(minutes: 1)
        let waiting = try request(1)
        await read([waiting], by: service)
        await wallet.leaveOutNext(allowances: [1])
        await look(by: service)

        await wallet.set(allowances: [first, second])
        await read([waiting], by: service)
        await read([waiting], by: service)
        canPay.withLock { $0 = true }
        // The first one's month is used up.
        payer.answer(.success(.refused(code: "allowance_limit")), .success(.refused(code: "allowance_limit")))
        await read([waiting], by: service)
        pass(minutes: 1)
        let newer = try request(2)
        await read([waiting, newer], by: service)

        let paid = { [payer] (id: RequestId) in payer!.payments.filter { $0.request == id }.map(\.allowance) }
        XCTAssertEqual(paid(waiting.id), [1])
        XCTAssertEqual(paid(newer.id), [1, 2])
    }

    /// It pays nothing while Paykit checks its acceptance again, and goes on from its start after that.
    func testAnAllowanceStillPaysWhatItCoveredWhenAnotherOneStartedDuringItsCheck() async throws {
        for isChecked in [true, false] {
            var (first, second, checked, third) = try (
                allowance(1), allowance(2), allowance(2, status: .awaitingConflictCheck), allowance(3)
            )
            (second.acceptanceCreatedAtMs, checked.acceptanceCreatedAtMs) = (nowMs, nowMs)
            first.acceptanceCreatedAtMs = nowMs
            let service = await service(paying: [first, second])
            canPay.withLock { $0 = false }
            pass(minutes: 1)
            let waiting = try request(1)
            await read([waiting], by: service)
            third.proposedHere = false
            third.acceptanceCreatedAtMs = nowMs
            await wallet.set(allowances: [first, checked, third])
            await read([waiting], by: service)
            await read([waiting], by: service)
            XCTAssertEqual(service.awaitingRead, [:], "The third one started")
            if !isChecked {
                await wallet.set(allowances: [first, second, third])
            }
            canPay.withLock { $0 = true }

            // The first one's month is used up.
            payer.answer(.success(.refused(code: "allowance_limit")))
            await read([waiting], by: service)

            XCTAssertEqual(payer.payments.map(\.allowance), isChecked ? [1] : [1, 2], "checked: \(isChecked)")
            startOver()
        }
    }

    func testARequestThatOnlyAnAllowanceBeingCheckedCoversStaysItsAlsoWhenAnotherOneStarts() async throws {
        for hasOther in [true, false] {
            var (first, checked) = try (allowance(1), allowance(1, status: .awaitingConflictCheck))
            (first.acceptanceCreatedAtMs, checked.acceptanceCreatedAtMs) = (nowMs, nowMs)
            let others = hasOther ? try [allowance(2)] : []
            let paused = hasOther ? try [allowance(2, confirmationNeeded: true)] : []
            let service = await service(paying: [first] + paused)
            pass(minutes: 1)
            let request = try request()

            await wallet.set(allowances: [checked] + others)
            await read([request], by: service)
            await read([request], by: service)
            XCTAssertEqual(service.awaitingRead, [:], "The other one started")
            XCTAssertEqual(payer.payments, [])
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(), "The user can pay it meanwhile")
            await wallet.set(allowances: [first] + others)
            await read([request], by: service)

            XCTAssertEqual(payer.payments.map(\.allowance), [1], "another one: \(hasOther)")
            startOver()
        }
    }

    /// Paykit knows by the answer all that the read brought, so what follows it later is no new read.
    func testAReadFollowedAfterAPaymentWasHeldIsNoNewReadForIt() async throws {
        let held = Result<PaykitPayResult?, Error>.success(.refused(code: "allowance_execution_held"))
        payer.answer(held, held)
        let service = try await service(paying: [allowance()])
        let request = try request()
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        await read([], by: service)
        await wallet.set(requests: [request])

        // Answered, and what follows it waits.
        service.noteRead()
        await service.payWaiting()?.value
        await service.afterReceive(wallet, isReconciled: true).value

        XCTAssertEqual(payer.payments.count, 2)
        XCTAssertEqual(handedBack.withLock { $0 }, 0)
    }

    /// The app can have closed once a request was shown and before what follows its read. The next read can bring an Allowance.
    func testARequestStoredAsTheAppClosedStaysTheUsersWhenTheFirstReadBringsAnAllowance() async throws {
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        let request = try request(1, from: 5, madeAt: nowMs + 1000)
        let service = await service(paying: [])
        await wallet.set(requests: [request])

        try await service.beginRead(of: wallet)
        await wallet.set(allowances: [new])
        service.endRead()
        await read([request], by: service)
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [])
    }

    /// The read after a look that missed something can bring the Allowance and a request from before it, as the app closes.
    func testAnAllowanceStartsAnewAfterARestartWhenALookMissedSomething() async throws {
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        let request = try request(1, from: 5, madeAt: nowMs + 1000)
        let before = await service(paying: [])
        await wallet.set(isComplete: false)
        await look(by: before)
        await wallet.set(isComplete: true)
        await wallet.set(allowances: [new])
        await wallet.set(requests: [request])

        let after = service()
        await look(by: after)
        await read([request], by: after)
        await read([request], by: after)
        await after.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [])
    }

    /// Paykit can read the feed more than once for it.
    func testAnAllowancePaysNothingThatPaykitReadByItselfForAWithdrawalNorWhatWasThereBefore() async throws {
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        var offered = new
        offered.status = .proposed
        offered.acceptanceCreatedAtMs = nil
        // The contact's clock can be ahead.
        let earlier = try request(1, from: 5, madeAt: nowMs + 1000)
        let between = try request(2, from: 5, madeAt: nowMs + 1000)
        let before = await service(paying: [offered])
        await wallet.set(requests: [earlier])
        try await before.editingRecord(of: wallet) {
            await wallet.set(requests: [earlier, between])
            await wallet.set(allowances: [new])
        }

        let after = service()
        await look(by: after)
        await read([earlier, between], by: after)
        await read([earlier, between], by: after)
        pass(minutes: 1)
        let later = try request(3, from: 5, madeAt: nowMs)
        await read([earlier, between, later], by: after)

        XCTAssertEqual(payer.payments.map(\.request), [later.id])
    }

    /// Such a call can take long.
    @MainActor
    func testANewAllowancePaysWhatAReadBringsDuringAPushCall() async throws {
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        let request = try request(1, from: 5, madeAt: nowMs + 1000)
        let service = await service(paying: [])
        await look(by: service)

        let pushing = PaykitWalletPauseTests.LeavingWallet(pause: .success(nil))
        try await PaykitPushRegistration.callPush(of: pushing, payments: service) {
            try await service.beginRead(of: wallet)
            await wallet.set(allowances: [new])
            service.endRead()
            await read([request], by: service)
        }

        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    /// As while a running payment holds up the pass over what the first of the two reads brought.
    func testARequestStaysTheUsersWhenTheNextReadBringsTheAllowanceBeforeAPass() async throws {
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        let request = try request(1, from: 5, madeAt: nowMs + 1000)
        let service = await service(paying: [])
        await look(by: service)
        await wallet.set(requests: [request])
        service.noteRead()

        try await service.beginRead(of: wallet)
        await wallet.set(allowances: [new])
        service.endRead()
        await read([request], by: service)
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [])
    }

    func testNoReadIsMadeWhileALookThatDidntCountCantBeNoted() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = PaykitStateFile(url: folder.appendingPathComponent("state.json"))
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = service()
        await wallet.set(isComplete: false)
        try await wallet.set(allowances: [allowance()])

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        do {
            try await service.beginRead(of: wallet)
            XCTFail("The read would be made")
        } catch {}
    }

    func testAFileThatCantBeDecodedHoldsNoReadUp() async throws {
        let service = service()
        await wallet.set(isComplete: false)
        try FileManager.default.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a state".utf8).write(to: file.url)
        addTeardownBlock { [url = file.url] in try? FileManager.default.removeItem(at: url) }

        await look(by: service)
    }

    func testWhatCameWhileAMessageOfItsContactWaitedStaysTheUsersAlsoWhenThatWasTheAcceptance() async throws {
        for status in [AllowanceStatus.proposed, .awaitingConflictCheck] {
            var new = try allowance(3, of: 5)
            new.acceptanceCreatedAtMs = nowMs
            var offered = new
            offered.status = status
            offered.acceptanceCreatedAtMs = nil
            let service = await service(paying: [offered])
            // The contact's clock can be ahead.
            let earlier = try request(1, from: 5, madeAt: nowMs + 1000)
            let contact = new.counterparty
            unjudged.withLock { $0 = [contact] }
            await wallet.set(requests: [earlier])
            await look(by: service)

            unjudged.withLock { $0 = [] }
            await wallet.set(allowances: [new])
            await read([earlier], by: service)
            await read([earlier], by: service)
            pass(minutes: 1)
            let later = try request(2, from: 5, madeAt: nowMs)
            await read([earlier, later], by: service)
            await service.payWaiting()?.value

            XCTAssertEqual(payer.payments.map(\.request), [later.id], "\(status)")
            startOver()
        }
    }

    func testAReadIsMadeThoughItsLookCantBeNotedWhenNothingCouldBePaid() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = PaykitStateFile(url: folder.appendingPathComponent("state.json"))
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = service()

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        // The second of two reads under way doesn't count.
        try await service.beginRead(of: wallet)
        try await service.beginRead(of: wallet)
    }

    func testAnAcceptanceReadWithAllowancesOffPaysNothingAskedForBeforeAfterARestart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = PaykitStateFile(url: folder.appendingPathComponent("state.json"))
        defer { try? FileManager.default.removeItem(at: folder) }
        var new = try allowance(3, of: 5)
        var offered = new
        offered.status = .proposed
        offered.acceptanceCreatedAtMs = nil
        let service = service()
        await wallet.set(allowances: [offered])
        isEnabled.withLock { $0 = false }

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        do {
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            try await service.beginRead(of: wallet)
            XCTFail("The read would be made")
        } catch {}

        // The read that is made once the mark can be saved brings the acceptance.
        await look(by: service)
        new.acceptanceCreatedAtMs = nowMs
        await wallet.set(allowances: [new])
        service.noteSwitch()
        isEnabled.withLock { $0 = true }
        // The contact's clock can be ahead.
        let earlier = try request(1, from: 5, madeAt: nowMs + 1000)
        let after = self.service()
        await look(by: after)
        await read([earlier], by: after)
        await read([earlier], by: after)
        await after.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [])
    }

    func testAPassKeepsWhatALookNotedSinceItReadTheRequests() async throws {
        var new = try allowance(3, of: 5)
        new.acceptanceCreatedAtMs = nowMs
        let request = try request(1, from: 5, madeAt: nowMs + 1000)
        let first = try allowance()
        let service = await service(paying: [first])
        await wallet.setWhileAskedForContact { [wallet] in
            await wallet?.set(requests: [request])
            try? await service.beginRead(of: wallet!)
            service.endRead()
        }
        // The pass asks the wallet again, so the look runs while it is under way.
        await wallet.set(requests: [])
        await service.payWaiting()?.value
        XCTAssertEqual(try file.load().manualRequests, [request.id.key])

        await wallet.set(allowances: [first, new])
        await read([request], by: service)
        await read([request], by: service)
        await service.payWaiting()?.value

        XCTAssertEqual(payer.payments.map(\.request), [])
    }

    func testALookDoesntCountWhenAllowancesAreSwitchedOffWhileItLooks() async throws {
        let service = service()
        await wallet.set(isComplete: false)
        await look(by: service)
        await wallet.set(isComplete: true)
        try await wallet.set(allowances: [allowance()])
        try await wallet.set(requests: [request(1, from: 5, madeAt: nowMs)])
        await wallet.setWhileAskedForContact { [isEnabled] in isEnabled.withLock { $0 = false } }

        await look(by: service)

        XCTAssertEqual(try file.load().hasMissedLook, true)
    }

    func testALookDoesntCountWhenAllowancesAreSwitchedOffAtItsEnd() async throws {
        for isOnAgain in [false, true] {
            let service = service()
            await wallet.set(isComplete: false)
            await look(by: service)
            await wallet.set(isComplete: true)
            try await wallet.set(allowances: [allowance()])
            await wallet.set(requests: [])
            await wallet.setWhileAskedForContact { [isEnabled] in
                isEnabled.withLock { $0 = false }
                guard isOnAgain else { return }
                service.noteSwitch()
                isEnabled.withLock { $0 = true }
            }

            await look(by: service)
            XCTAssertEqual(try file.load().hasMissedLook, true, "on again: \(isOnAgain)")

            isEnabled.withLock { $0 = true }
            await look(by: service)
            XCTAssertNil(try file.load().hasMissedLook, "on again: \(isOnAgain)")
            startOver()
        }
    }

    func testALookDoesntCountWhenAllowancesAreSwitchedOffAndOnAlsoWhenThatCantBeNoted() async throws {
        try useFileInOwnFolder()
        let service = service()
        try await wallet.set(allowances: [allowance()])
        await look(by: service)
        XCTAssertNil(try file.load().hasMissedLook)
        await wallet.set(requests: [])
        let folder = file.url.deletingLastPathComponent().path
        await wallet.setWhileAskedForContact { [isEnabled] in
            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            isEnabled.withLock { $0 = false }
            service.noteSwitch()
            isEnabled.withLock { $0 = true }
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        }

        await look(by: service)

        XCTAssertEqual(try file.load().hasMissedLook, true)
    }

    func testALookNotesWhatIsStoredByWhoIsAContactThen() async throws {
        let contact = try peer().bytes
        let service = try await service(paying: [allowance()])
        let request = try request()
        await wallet.set(requests: [request])
        await wallet.setWhileAskedForContact { try? service.noteGone(contact) }

        await look(by: service)

        XCTAssertEqual(try file.load().manualRequests, [request.id.key], "Their Allowances start anew")
    }

    func testAFileThatCanNeverBeReadHoldsNoReadUpWithoutAnAllowance() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString)")
        file = PaykitStateFile(url: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try await service().beginRead(of: wallet)
    }

    func testAHeldAllowanceThatPaysAfterTheNextReadAsksTheUserNothing() async throws {
        payer.answer(.success(.refused(code: "allowance_execution_held")))
        let service = try await service(paying: [allowance()])
        let request = try request()
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }

        await read([request], by: service)
        await read([request], by: service)

        XCTAssertEqual(payer.payments.count, 2)
        XCTAssertEqual(handedBack.withLock { $0 }, 0)
    }

    func testAHandedBackRequestMayOpenRightAway() async throws {
        payer.answer(.success(.refused(code: "identity_unconfirmed")))
        let service = try await service(paying: [allowance()])
        let handedBack = expectation(description: "handed back")
        let subscription = PaykitAutomaticPayments.handBackPublisher.first().sink { handedBack.fulfill() }

        try await read([request()], by: service)

        await fulfillment(of: [handedBack], timeout: 5)
        subscription.cancel()
    }

    func testWhatAnAllowanceCoveredMayOpenOnceWhenItPaysNothingAnyMore() async throws {
        canPay.withLock { $0 = false }
        let service = try await service(paying: [allowance()])
        let request = try request()
        await read([request], by: service)
        let waiting = await service.covered(among: [request])
        XCTAssertEqual(waiting, .init(waiting: [request.id]))
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)

        for _ in 0 ..< 2 {
            service.setNotResumed(Data([1]))
        }

        await fulfillment(of: [told], timeout: 5)
        XCTAssertEqual(handedBack.withLock { $0 }, 1)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init())
    }

    @MainActor
    func testAWalletWithoutChannelsPaysOnceTheNodeRunsAndSparkIsReadyAndCoversIt() async throws {
        let lightning = Bitkit.LightningService.shared
        let (rail, status) = (lightning.channelFreeRail, lightning.status)
        let spark = FakeSpark()
        lightning.channelFreeRail = spark
        defer {
            lightning.channelFreeRail = rail
            lightning.setCachedStatusForTesting(status)
        }
        try await wallet.set(allowances: [allowance()])
        let service = service(canPay: { @MainActor in PaykitAutomaticPayments.canPayNow($0) })
        await read([], by: service)
        await read([], by: service)
        let request = try request()

        for (isRunning, isReady, balanceSats) in [(false, true, 100_000), (true, false, 100_000), (true, true, 1500)] as [(Bool, Bool, UInt64)] {
            lightning.setCachedStatusForTesting(nodeStatus(isRunning: isRunning))
            (spark.isReady, spark.balanceSats) = (isReady, balanceSats)
            await read([request], by: service)

            let covered = await service.covered(among: [request])
            XCTAssertEqual(payer.payments, [], "running \(isRunning), ready \(isReady), \(balanceSats) sats")
            XCTAssertEqual(covered, .init(waiting: [request.id]), "It waits, and the user can pay it from the list")
        }

        spark.balanceSats = 1504
        await read([request], by: service)
        await read([request], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    private func nodeStatus(isRunning: Bool) -> NodeStatus {
        NodeStatus(
            isRunning: isRunning,
            currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
            latestLightningWalletSyncTimestamp: nil,
            latestOnchainWalletSyncTimestamp: nil,
            latestFeeRateCacheUpdateTimestamp: nil,
            latestRgsSnapshotTimestamp: nil,
            latestPathfindingScoresSyncTimestamp: nil,
            latestNodeAnnouncementBroadcastTimestamp: nil,
            latestChannelMonitorArchivalHeight: nil
        )
    }

    // MARK: Never twice

    func testAFailedPaymentIsTheUsersAndNeverTriedAgain() async throws {
        payer.answer(.success(.outcome(.failed(attemptId: "a1", reason: "no route"))))
        let service = try await service(paying: [allowance()])
        let request = try request()

        await read([request], by: service)
        await read([request], by: service)
        await read([request], by: self.service())

        XCTAssertEqual(payer.payments.count, 1)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "It opens for the user")
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    func testAFailureOrDetailsThatChangedLeaveTheRequestToTheUserForGood() async throws {
        payer.answer(
            .success(.outcome(.failed(attemptId: "a1", reason: "refused"))), .success(.refused(code: "destination_changed")),
            .success(.refused(code: "destination"))
        )
        let service = try await service(paying: [allowance()])
        let requests = try [request(1), request(2), request(3)]

        await read(requests, by: service)
        try store.save([])
        try await wallet.set(allowances: [allowance(1), allowance(2)])
        await read(requests, by: service)
        await read(requests, by: self.service())

        XCTAssertEqual(payer.payments.count, 3, "Also when the payment method kept no attempt")
        let covered = await service.covered(among: requests)
        XCTAssertEqual(covered, .init(), "They open for the user")
    }

    func testAPaymentStillSubmittingWhenTheAppStoppedIsNeverTriedAgain() async throws {
        let request = try request()
        try store.save([Self.attempt("a1", for: request.id, state: .submitting)])
        let service = try await service(paying: [allowance()])

        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(try store.load().map(\.state), [.submitting], "It stays pending")
    }

    func testARequestTheUserOnceTriedToPayStaysTheirs() async throws {
        let request = try request()
        try store.save([Self.attempt("a1", for: request.id, allowance: nil, state: .failed)])
        let service = try await service(paying: [allowance()])

        await read([request], by: service)

        XCTAssertEqual(payer.payments, [])
    }

    func testAnyOtherRefusalOrErrorLeavesTheRequestToTheUserUntilARestart() async throws {
        payer.answer(.success(.refused(code: "identity_unconfirmed")), .failure(PaykitRequestsError.unknownRequest))
        let service = try await service(paying: [allowance()])
        let requests = try [request(1), request(2)]

        await read(requests, by: service)
        await read(requests, by: service)
        XCTAssertEqual(payer.payments.count, 2)
        let covered = await service.covered(among: requests)
        XCTAssertEqual(covered, .init(), "They open for the user")

        await read(requests, by: self.service())
        XCTAssertEqual(payer.payments.count, 4)
        XCTAssertEqual(try store.load().map(\.state), [.paid, .paid])
    }

    func testARefusedRequestIsTriedOnceMoreWhenTheAllowancesChange() async throws {
        let refused = Result<PaykitPayResult?, Error>.success(.refused(code: "identity_unconfirmed"))
        payer.answer(refused, refused)
        let service = try await service(paying: [allowance(1)])
        let request = try request()
        await read([request], by: service)

        try await wallet.set(allowances: [allowance(1), allowance(2)])
        await read([request], by: service)
        await read([request], by: service)

        XCTAssertEqual(payer.payments.count, 2)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init(), "It is the user's again")
    }

    func testAnUnclearPaymentIsNotTriedAgain() async throws {
        payer.answer(.success(.outcome(.pending(attemptId: "a1"))))
        let service = try await service(paying: [allowance()])
        let request = try request()

        await read([request], by: service)
        await read([request], by: service)

        XCTAssertEqual(payer.payments.count, 1)
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    func testAClosingWalletStartsNoFurtherPaymentAndLetsTheRunningOneFinish() async throws {
        let service = try await service(paying: [allowance()])
        try await wallet.set(requests: [request(1), request(2)])
        payer.holdNext()
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.isEmpty {
            await Task.yield()
        }

        service.stop()
        await payer.release()
        await pass.value

        XCTAssertEqual(payer.payments.map(\.request), try [request(1).id])
        XCTAssertEqual(try store.load().map(\.state), [.paid])
    }

    func testNoOtherAllowanceIsTriedOnceTheWalletCloses() async throws {
        payer.answer(.success(.refused(code: "allowance_limit")))
        payer.holdNext()
        let service = try await service(paying: [allowance(1), allowance(2)])
        try await wallet.set(requests: [request()])
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()

        service.stop()
        await payer.release()
        await pass.value

        XCTAssertEqual(payer.payments.map(\.allowance), [1])
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    /// As when the app goes to the background and iOS leaves the payment no more time. Paykit can answer it as refused,
    /// rather than that the wallet is closed.
    func testAPaymentTheCloseStopsBeforeItBeganIsMadeAfterTheReturn() async throws {
        let answers: [Result<PaykitPayResult?, Error>] = [
            .success(.refused(code: "destination_changed")), .success(.refused(code: "identity_unconfirmed")),
            .success(.refused(code: "dispatch_unavailable")), .failure(PaykitRequestsError.walletUnavailable), .failure(WalletError.Closed),
        ]
        for (answer, isRestarted) in answers.flatMap({ [($0, false), ($0, true)] }) {
            startAfresh()
            payer.answer(answer)
            payer.holdNext()
            let service = try await service(paying: [allowance()])
            let request = try request()
            await wallet.set(requests: [request])
            let pass = service.afterReceive(wallet, isReconciled: true)
            await payer.waitUntilHeld()

            service.stop()
            await payer.release()
            await pass.value
            let after = isRestarted ? self.service() : service
            let covered = await after.covered(among: [request])
            XCTAssertEqual(covered.hidden.union(covered.waiting), [request.id], "\(answer): it doesn't open for the user")
            await read([request], by: after)

            XCTAssertEqual(payer.payments.map(\.request), [request.id, request.id], "\(answer), restarted \(isRestarted)")
            XCTAssertEqual(try store.load().map(\.state), [.paid], "\(answer), restarted \(isRestarted)")
            XCTAssertEqual(told.withLock { $0 }, [])
        }
    }

    /// Its invoice or address may have been paid from another wallet by then, and a second attempt can get another one.
    func testAPaymentStoppedAfterItBeganIsNeverMadeAgain() async throws {
        let answers: [Result<PaykitPayResult?, Error>] = [
            .success(.outcome(.failed(attemptId: "a1", reason: "cancelled"))), .success(.outcome(.failed(attemptId: "a1", reason: "no route"))),
            .success(.unknown), .success(.refused(code: "dispatch_unavailable")), .failure(PaykitRequestsError.walletUnavailable),
        ]
        for (index, answer) in answers.enumerated() {
            for (isStoreTaken, isRestarted) in [(false, false), (false, true), (true, false), (true, true)] {
                let name = "\(answer), store taken \(isStoreTaken), restarted \(isRestarted)"
                startAfresh()
                payer.answer(answer)
                payer.holdNext()
                let service = try await service(paying: [allowance()])
                let request = try request()
                await wallet.set(requests: [request])
                let pass = service.afterReceive(wallet, isReconciled: true)
                await payer.waitUntilHeld()

                if isStoreTaken {
                    isStoreLost.withLock { $0 = true }
                } else {
                    service.stop()
                }
                // The payer keeps the attempt of an outcome itself.
                if index > 1 {
                    var begun = Self.attempt("a1", for: request.id, state: .failed)
                    begun.failureReason = "cancelled"
                    try store.save([begun])
                }
                await payer.release()
                await pass.value
                isStoreLost.withLock { $0 = false }
                let after = isRestarted ? self.service() : service
                await read([request], by: after)

                XCTAssertEqual(payer.payments.map(\.request), [request.id], name)
                let covered = await after.covered(among: [request])
                XCTAssertEqual(covered, .init(), "\(name): it opens for the user")
                XCTAssertEqual(told.withLock { $0 }, [], name)
            }
        }
    }

    func testAPaymentWhoseStoreIOSTookIsPaidOnceTheWalletIsOpenAgain() async throws {
        payer.answer(.failure(WalletError.Storage(failure: .Unavailable)))
        payer.holdNext()
        let service = try await service(paying: [allowance()])
        let request = try request()
        await wallet.set(requests: [request])
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()

        isStoreLost.withLock { $0 = true }
        await payer.release()
        await pass.value
        XCTAssertEqual(payer.payments.count, 1)
        isStoreLost.withLock { $0 = false }
        await read([request], by: service)

        XCTAssertEqual(payer.payments.map(\.request), [request.id, request.id])
    }

    func testTheCloseWaitsForAPassThatStillEnds() async throws {
        payer.answer(.success(.outcome(.failed(attemptId: "a1", reason: "no route"))))
        payer.holdNext()
        let service = try await service(paying: [allowance()])
        let request = try request()
        await wallet.set(requests: [request])
        service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()

        service.stop()
        let hasEnded = OSAllocatedUnfairLock(initialState: false)
        let close = Task {
            await service.ended()
            hasEnded.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(hasEnded.withLock { $0 })
        await payer.release()
        await close.value

        let state = try file.load()
        XCTAssertEqual(state.manualRequests, [request.id.key], "What the payment found out holds after the close")
        try FileManager.default.removeItem(at: file.url)
        service.reset()
        try await Task.sleep(for: .milliseconds(50))
        let isBack = FileManager.default.fileExists(atPath: file.url.path)
        XCTAssertFalse(isBack, "Nothing is written once the store is gone")
    }

    func testAWalletThatClosesPaysNothingThatWaited() async throws {
        canPay.withLock { $0 = false }
        let service = try await service(paying: [allowance()])
        try await read([request()], by: service)

        service.stop()
        canPay.withLock { $0 = true }
        let pass = await service.payWaiting()
        await pass?.value

        XCTAssertNil(pass)
        XCTAssertEqual(payer.payments, [])
    }

    func testAReadWhileAPassRunsStartsOneMoreAfterIt() async throws {
        let service = try await service(paying: [allowance()])
        try await wallet.set(requests: [request(1)])
        payer.holdNext()
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.isEmpty {
            await Task.yield()
        }

        try await wallet.set(requests: [request(1), request(2)])
        service.afterReceive(wallet, isReconciled: true)
        service.afterReceive(wallet, isReconciled: true)
        await payer.release()
        await pass.value

        XCTAssertEqual(payer.payments.map(\.request), try [request(1).id, request(2).id])
    }

    func testAPassSendsItsProofsOnceAtItsEnd() async throws {
        let service = try await service(paying: [allowance()])

        try await read([request(1), request(2)], by: service)
        XCTAssertEqual(asks.withLock { $0 }, 1, "Once for both payments")

        try await read([request(1), request(2), request(3)], by: service)
        XCTAssertEqual(payer.payments.count, 3)
        XCTAssertEqual(asks.withLock { $0 }, 2)
    }

    func testAPassThatStartsNoPaymentOrIsEndedByTheCloseSendsNothing() async throws {
        let service = try await service(paying: [allowance()])
        payer.answer(.success(.refused(code: "waiting_for_list")), .success(.refused(code: "destination")))
        try await read([request(1), request(2)], by: service)
        XCTAssertEqual(payer.payments.count, 2)
        XCTAssertEqual(asks.withLock { $0 }, 0, "Paykit refused both")

        try await wallet.set(requests: [request(3)])
        payer.holdNext()
        let pass = service.afterReceive(wallet, isReconciled: true)
        while payer.payments.count < 3 {
            await Task.yield()
        }
        service.stop()
        await payer.release()
        await pass.value
        XCTAssertEqual(asks.withLock { $0 }, 0, "The wallet closes")
    }

    // MARK: What was paid before

    func testNothingIsPaidUnderAnAllowanceWhoseTotalPaykitCantTell() async throws {
        let service = try await service(paying: [allowance(paidSats: nil)])
        let request = try request()

        await read([request], by: service)
        var covered = await service.covered(among: [request])
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(covered, .init(waiting: [request.id]), "The user can pay it from the list")
        XCTAssertEqual(told.withLock { $0 }, [], "It isn't above any limit")

        try await wallet.set(allowances: [allowance(paidSats: 700)])
        await read([request], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [request.id], "Paykit can tell again")
        covered = await service.covered(among: [request])
        XCTAssertEqual(covered, .init())
    }

    func testAnotherAllowanceOfTheContactPaysWhileOneCant() async throws {
        let service = try await service(paying: [allowance(1, paidSats: nil), allowance(2, consented: false), allowance(3)])

        try await read([request()], by: service)

        XCTAssertEqual(payer.payments.map(\.allowance), [3])
    }

    func testARequestAtTheLimitOfOneAllowanceWaitsForAnotherThatCantPayJustNow() async throws {
        for other in try [allowance(2, paidSats: nil), allowance(2, consented: false)] {
            try? FileManager.default.removeItem(at: file.url)
            await wallet.set(requests: [])
            let paidBefore = payer.payments.count
            let service = try await service(paying: [allowance(1), other])
            let request = try request(UInt8(paidBefore + 1))
            payer.answer(.success(.refused(code: "allowance_limit")))
            await read([request], by: service)
            let covered = await service.covered(among: [request])
            XCTAssertEqual(covered, .init(waiting: [request.id]), "The user can pay it from the list")

            payer.answer(.success(.refused(code: "allowance_limit")))
            try await wallet.set(allowances: [allowance(1), allowance(2)])
            await read([request], by: service)

            XCTAssertEqual(payer.payments.dropFirst(paidBefore).map(\.allowance), [1, 1, 2])
            XCTAssertEqual(told.withLock { $0 }, [], "Not every limit was reached")
        }
    }

    func testARequestTheMoneyRunsOutForWaits() async throws {
        let payer = try XCTUnwrap(payer)
        let canPay = canPay
        canPay.withLock { $0 = false }
        let service = service(canPay: { _ in canPay.withLock { $0 } || payer.payments.isEmpty })
        try await wallet.set(allowances: [allowance()])
        await read([], by: service)
        await read([], by: service)
        let requests = try [request(1), request(2)]

        await read(requests, by: service)

        XCTAssertEqual(payer.payments.count, 1, "The first payment takes the money of the second")
        let covered = await service.covered(among: requests)
        XCTAssertEqual(covered.waiting.count, 1)

        canPay.withLock { $0 = true }
        await read(requests, by: service)

        XCTAssertEqual(Set(payer.payments.map(\.request)), Set(requests.map(\.id)), "Paid once there is money again")
    }

    func testARequestWaitsForTheFirstGrantOfANewAllowance() async throws {
        let service = try await service(paying: [allowance(consented: false)])
        let request = try request()

        await read([request], by: service)
        await read([request], by: service)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(covered, .init(waiting: [request.id]), "The user can pay it from the list")
        XCTAssertEqual(told.withLock { $0 }, [], "It isn't above any limit")

        try await wallet.set(allowances: [allowance()])
        await read([request], by: service)
        await read([request], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    func testNothingIsPaidUntilEarlierPaymentsAreSettled() async throws {
        let service = try await service(paying: [allowance()])
        let request = try request()

        await read([request], by: service, isReconciled: false)
        await read([request], by: service, isReconciled: false)
        let covered = await service.covered(among: [request])
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(covered, .init(waiting: [request.id]))

        await read([request], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [request.id])
    }

    // MARK: The lists

    @MainActor
    private final class Sheets: PaykitRequestSheets {
        var openRequest: RequestId?
    }

    /// Whether a list that waits from now on for the payments of `service` was let through.
    private func list(after service: PaykitAutomaticPayments) -> OSAllocatedUnfairLock<Bool> {
        let isThrough = OSAllocatedUnfairLock(initialState: false)
        Task {
            await service.areMade()
            isThrough.withLock { $0 = true }
        }
        return isThrough
    }

    @MainActor
    func testTheListsWaitFromARequestUntilThePassHasPaidAllThatAllowancesPay() async throws {
        let service = try await service(paying: [allowance()])
        try service.requestsCame(from: [peer(4).bytes])
        let other = list(after: service)
        await eventually("the user pays that contact by hand") { other.withLock { $0 } }

        try service.requestsCame(from: [peer(4).bytes, peer().bytes])
        let list = list(after: service)
        payer.holdNext()
        try await wallet.set(requests: [request(1), request(2)])
        let pass = service.afterReceive(wallet, isReconciled: true)
        await payer.waitUntilHeld()
        payer.holdNext()
        await payer.release()
        await payer.waitUntilHeld()
        XCTAssertEqual(payer.payments.count, 2)
        XCTAssertFalse(list.withLock { $0 }, "Not between two payments either")

        await payer.release()
        await pass.value
        await eventually { list.withLock { $0 } }
    }

    @MainActor
    func testTheListsWaitForNoPassThatHasNothingToPay() async throws {
        let service = try await service(paying: [allowance()])
        canPay.withLock { $0 = false }
        try service.requestsCame(from: [peer().bytes])
        let list = list(after: service)

        try await read([request()], by: service)

        await eventually { list.withLock { $0 } }
        XCTAssertEqual(payer.payments, [])
    }

    @MainActor
    func testTheListsWaitNeitherWhileARequestIsOpenToPayNorOnceTheWalletClosesButAgainAfterTheReturn() async throws {
        let service = try await service(paying: [allowance()])
        let contact = try peer().bytes
        let sheets = Sheets()
        service.requestsCame(from: [contact])
        let waiting = list(after: service)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(waiting.withLock { $0 })
        sheets.openRequest = try request().id
        service.requestSheetChanged(in: sheets)
        await eventually("the request opened") { waiting.withLock { $0 } }

        service.requestsCame(from: [contact])
        let whileOpen = list(after: service)
        await eventually("it is still open") { whileOpen.withLock { $0 } }

        sheets.openRequest = nil
        let beforeTheEnd = list(after: service)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(beforeTheEnd.withLock { $0 })
        service.stop()
        await eventually("the wallet closes") { beforeTheEnd.withLock { $0 } }
        XCTAssertFalse(service.isAnyAwaited)
        service.requestsCame(from: [contact])
        XCTAssertTrue(service.isAnyAwaited, "The wallet closed for the background only")
        service.reset()
        service.requestsCame(from: [contact])
        XCTAssertFalse(service.isAnyAwaited, "The next identity has listed no Allowance yet")
        withExtendedLifetime(sheets) {}
    }

    // MARK: The payment journal

    func testAJournalSavedBeforeItKnewAllowancesStillLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let saved = """
        [{"attemptId":"attempt-1","endpoint":"btc-lightning-bolt11","payload":"lnbcrt1","amountValue":"0.000015","rail":"lightning",
        "createdAtMs":1766361600000,"state":"paid","viaSpending":false,"paymentHash":"aa","preimage":"bb","paidAtMs":1766361601000}]
        """
        try Data(saved.utf8).write(to: url)

        let attempts = try PaykitMethodJournal(store: PaykitMethodJournalFile(url: url)).attempts()

        XCTAssertEqual(attempts.map(\.attemptId), ["attempt-1"])
        XCTAssertEqual(attempts.map(\.state), [.paid])
        XCTAssertNil(attempts[0].allowance)
        XCTAssertNil(attempts[0].paysFor)
    }

    // MARK: Insufficient-balance informational notifications

    private final class FakeInsufficientNotifier: @unchecked Sendable {
        private let lock = NSLock()
        private var _allowed = true
        private var _allowPost = true
        private var _posted = [String]()
        private var _active = Set<String>()
        private var _removed = [Set<String>]()
        private var _removedAllCount = 0
        private var _onIsAllowed: (@Sendable () async -> Void)?
        private var _onPost: (@Sendable (String) async -> Void)?
        private var _whileQueued: (@Sendable () async -> Void)?

        var isAllowed: Bool {
            get { lock.withLock { _allowed } }
            set { lock.withLock { _allowed = newValue } }
        }

        var allowPost: Bool {
            get { lock.withLock { _allowPost } }
            set { lock.withLock { _allowPost = newValue } }
        }

        var onIsAllowed: (@Sendable () async -> Void)? {
            get { lock.withLock { _onIsAllowed } }
            set { lock.withLock { _onIsAllowed = newValue } }
        }

        var onPost: (@Sendable (String) async -> Void)? {
            get { lock.withLock { _onPost } }
            set { lock.withLock { _onPost = newValue } }
        }

        /// Runs while the notice waits its turn; then the shortfall is asked about again, as the live notifier does.
        var whileQueued: (@Sendable () async -> Void)? {
            get { lock.withLock { _whileQueued } }
            set { lock.withLock { _whileQueued = newValue } }
        }

        var posted: [String] {
            lock.withLock { _posted }
        }

        var active: Set<String> {
            lock.withLock { _active }
        }

        var removedAllCount: Int {
            lock.withLock { _removedAllCount }
        }

        func clearActive() {
            lock.withLock { _active.removeAll() }
        }

        func notifier() -> PaykitAutomaticPayments.InsufficientBalanceNotifier {
            PaykitAutomaticPayments.InsufficientBalanceNotifier(
                isAllowed: {
                    if let hook = self.onIsAllowed {
                        await hook()
                    }
                    return self.isAllowed
                },
                post: { key, _, _, isCurrent, isStillShort in
                    guard isCurrent(), self.isAllowed, self.allowPost else { return false }
                    if let hook = self.whileQueued {
                        await hook()
                        guard await isStillShort() else { return false }
                    }
                    self.lock.withLock {
                        self._posted.append(key)
                        self._active.insert(key)
                    }
                    await self.onPost?(key)
                    guard isCurrent(), self.isAllowed else {
                        _ = self.lock.withLock { self._active.remove(key) }
                        return false
                    }
                    return true
                },
                activeKeys: { self.lock.withLock { self._active } },
                remove: { keys in
                    self.lock.withLock {
                        self._active.subtract(keys)
                        self._removed.append(keys)
                    }
                },
                removeAll: {
                    self.lock.withLock {
                        self._active.removeAll()
                        self._removedAllCount += 1
                    }
                }
            )
        }
    }

    private func readSettlingNotices(
        _ requests: [OneTimeRequest],
        by service: PaykitAutomaticPayments,
        isReconciled: Bool = true
    ) async {
        await read(requests, by: service, isReconciled: isReconciled)
        await service.waitForInsufficientBalanceNotices()
    }

    func testConfirmedInsufficientBalanceNotifiesOnceAcrossPassesAndRestartAndClearsWhenFunded() async throws {
        let notices = FakeInsufficientNotifier()
        let confirmedShort = OSAllocatedUnfairLock(initialState: true)
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in confirmedShort.withLock { $0 } },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        let req = try request(1, sats: 1500)
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(notices.active, [req.id.key])
        XCTAssertEqual(payer.payments, [])
        XCTAssertEqual(told.withLock { $0 }, [], "Must not trigger manual payment prompt or limit-reached event")

        // Repeated passes and a full app restart must never post a duplicate notice.
        await readSettlingNotices([req], by: service)
        let restarted = self.service(
            areSpendingRailsSettled: { true },
            isBalanceConfirmedShort: { _ in confirmedShort.withLock { $0 } },
            insufficientBalanceNotifier: notices.notifier()
        )
        await readSettlingNotices([req], by: restarted)
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(notices.active, [req.id.key])

        // Once funded, the notice clears and the request pays automatically.
        confirmedShort.withLock { $0 = false }
        canPay.withLock { $0 = true }
        await readSettlingNotices([req], by: restarted)
        XCTAssertEqual(notices.active, [])
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
    }

    func testUnconfirmedPendingNonLightningOrOptOutNeverPostsInsufficientBalance() async throws {
        let notices = FakeInsufficientNotifier()
        let confirmedShort = OSAllocatedUnfairLock(initialState: false)
        let checks = OSAllocatedUnfairLock(initialState: [PaykitPaymentCheck]())
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in confirmedShort.withLock { $0 } },
            paymentChecks: { checks.withLock { $0 } },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        let req = try request(1, sats: 1500)
        // 1. !canPay alone with unconfirmed balance never notifies.
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])

        // 2. Open pending payment check suppresses notification even when balance is confirmed short.
        confirmedShort.withLock { $0 = true }
        checks.withLock {
            $0 = [PaykitPaymentCheck(attemptId: "pending-1", requestHash: req.id.requestHash, periodStart: nil, activity: nil)]
        }
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])
        checks.withLock { $0 = [] }

        // Another request's unconfirmed outgoing payment can temporarily lower Spending.
        try store.save([Self.attempt("other", for: request(8).id, state: .submitting)])
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])
        try store.save([])

        // 3. Non-Lightning-only, explicit empty endpoints, and locally expired requests never notify.
        let onchainOnly = try request(2, amount: PaykitBitcoin.amount(sats: 1500), acceptedEndpointIdentifiers: ["btc-bitcoin-p2wpkh"])
        await readSettlingNotices([onchainOnly], by: service)
        XCTAssertEqual(notices.posted, [])

        let emptyEndpoints = try request(6, amount: PaykitBitcoin.amount(sats: 1500), acceptedEndpointIdentifiers: [])
        await readSettlingNotices([emptyEndpoints], by: service)
        XCTAssertEqual(notices.posted, [])

        var locallyExpired = try request(7, sats: 1500)
        locallyExpired.proposalExpiresAtMs = nowMs - 1
        await readSettlingNotices([locallyExpired], by: service)
        XCTAssertEqual(notices.posted, [])

        // 4. Privacy/notification opt-out suppresses posting, clears notices, and runs ZERO reconcileAllowance ledger work.
        let reconcileBeforeOptOut = await wallet.reconcileCalls
        notices.isAllowed = false
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])
        XCTAssertGreaterThan(notices.removedAllCount, 0)
        let reconcileAfterOptOut = await wallet.reconcileCalls
        XCTAssertEqual(reconcileAfterOptOut, reconcileBeforeOptOut, "Disabled notices must not run durable reconcileAllowance work")

        // 5. Signed-out pass or missing identity never posts.
        notices.isAllowed = true
        isSignedIn.withLock { $0 = false }
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])

        isSignedIn.withLock { $0 = true }
        let noIdentity = self.service(
            isBalanceConfirmedShort: { _ in true },
            insufficientBalanceNotifier: notices.notifier(),
            currentIdentity: { nil }
        )
        await readSettlingNotices([req], by: noIdentity)
        XCTAssertEqual(notices.posted, [])
    }

    func testMonthlyCapReconciliationSuppressesOverCapAndAllowsConfirmedRoom() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in true },
            insufficientBalanceNotifier: notices.notifier()
        )
        // Even when display paidSats is 0 (e.g. failed attempts consumed the cap), reconcileAllowance decides.
        let capped = try allowance(1, perPayment: 5000, monthly: 10000, paidSats: 0)
        await wallet.set(allowances: [capped])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        let req = try request(1, sats: 1500)
        // reconcileAllowance returns nil -> fail closed, no notice.
        await wallet.set(reconciledUsage: .success(nil), for: capped.record)
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])

        // reconcileAllowance reports 9,000 sats used in current month -> 9,000 + 1,500 > 10,000 -> no notice.
        await wallet.set(
            reconciledUsage: .success(
                AllowanceUsage(
                    lifetime: "0.00009",
                    periods: [AllowancePeriodUsage(amount: "0.00009", count: 1)],
                    reserved: 0, spent: 1, released: 0
                )
            ),
            for: capped.record
        )
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])

        let denied = await wallet.reconcileCalls
        await readSettlingNotices([req], by: service)
        await service.checkInsufficientBalanceNotices()
        let repeated = await wallet.reconcileCalls
        XCTAssertEqual(repeated, denied)
        XCTAssertEqual(notices.posted, [])

        // A change in ledger totals invalidates the refusal, even if the allowance itself is still active.
        try await wallet.set(allowances: [allowance(1, perPayment: 5000, monthly: 10000, paidSats: 500)])
        await readSettlingNotices([req], by: service)
        let changed = await wallet.reconcileCalls
        XCTAssertEqual(changed, denied + 1)
        XCTAssertEqual(notices.posted, [])

        // A new allowance month also needs a fresh read.
        date.withLock { $0 += 32 * 86400 }

        await wallet.set(
            reconciledUsage: .success(
                AllowanceUsage(
                    lifetime: "0.00009",
                    periods: [AllowancePeriodUsage(amount: "0", count: 0)],
                    reserved: 0, spent: 1, released: 0
                )
            ),
            for: capped.record
        )
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [req.id.key])
        let callsAfterFirstPost = await wallet.reconcileCalls
        await readSettlingNotices([req], by: service)
        let callsAfterRepeat = await wallet.reconcileCalls
        XCTAssertEqual(callsAfterRepeat, callsAfterFirstPost, "Already-notified request must not re-run reconcileAllowance")
        XCTAssertEqual(notices.active, [req.id.key])

        // Cached room can retain an alert, but cannot justify a new one.
        let another = try request(79, sats: 1500)
        await readSettlingNotices([req, another], by: service)
        let afterNewRequest = await wallet.reconcileCalls
        XCTAssertEqual(afterNewRequest, callsAfterRepeat + 1)
        XCTAssertEqual(notices.active, [req.id.key, another.id.key])

        // Other payments consumed this month's room. Neither request nor the short balance changed.
        try await wallet.set(allowances: [allowance(1, perPayment: 5000, monthly: 10000, paidSats: 9500)])
        await wallet.set(
            reconciledUsage: .success(AllowanceUsage(
                lifetime: "0.000095", periods: [AllowancePeriodUsage(amount: "0.00009", count: 2)],
                reserved: 0, spent: 3, released: 0
            )),
            for: capped.record
        )
        await service.checkInsufficientBalanceNotices()
        let afterOtherPayments = await wallet.reconcileCalls
        XCTAssertEqual(afterOtherPayments, afterNewRequest + 1)
        XCTAssertTrue(notices.active.isEmpty)
        XCTAssertEqual(notices.posted, [req.id.key, another.id.key])
        XCTAssertTrue(payer.payments.isEmpty)
    }

    func testOtherAttemptConsumesMonthlyRoomOfTheFailedAllowanceWhileItsNoticeIsActive() async throws {
        let notices = FakeInsufficientNotifier()
        let service = service(
            canPay: { $0 <= 1500 }, areSpendingRailsSettled: { true }, isBalanceConfirmedShort: { $0 > 1500 },
            insufficientBalanceNotifier: notices.notifier()
        )
        let first = try allowance(1, monthly: 5000)
        try await wallet.set(allowances: [first, allowance(2)])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(77, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "fee-room", reason: "failed"))))
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.active, [req.id.key])
        let postedCalls = await wallet.reconcileCalls
        XCTAssertEqual(postedCalls, 1)

        // A failed attempt can consume room without changing the displayed paid total.
        try store.save(store.load() + [Self.attempt("other", for: request(78).id, sats: 4000, state: .failed)])
        await wallet.set(
            reconciledUsage: .success(AllowanceUsage(
                lifetime: "0.00004", periods: [AllowancePeriodUsage(amount: "0.00004", count: 1)],
                reserved: 0, spent: 1, released: 1
            )),
            for: first.record
        )
        await service.checkInsufficientBalanceNotices()
        let finalCalls = await wallet.reconcileCalls
        XCTAssertEqual(finalCalls, postedCalls + 1)
        XCTAssertTrue(notices.active.isEmpty, "Another record's room cannot retain the first record's fee refusal")
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
    }

    func testOnlyTypedInsufficientFundsFailureNotifiesAfterSubmissionAndRetainsUntilFundedAboveFeeCap() async throws {
        let notices = FakeInsufficientNotifier()
        let sendable = OSAllocatedUnfairLock<UInt64>(initialState: 1500)
        let railsSettled = OSAllocatedUnfairLock(initialState: true)
        let failChecks = OSAllocatedUnfairLock(initialState: false)
        let service = service(
            canPay: { sats in sendable.withLock { $0 >= sats } },
            areSpendingRailsSettled: { railsSettled.withLock { $0 } },
            isBalanceConfirmedShort: { sats in
                railsSettled.withLock { $0 } && sendable.withLock { $0 < sats }
            },
            paymentChecks: {
                if failChecks.withLock({ $0 }) {
                    throw NSError(domain: "test", code: 1)
                }
                return []
            },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // Generic failure / refusal / unknown / mayBePaid must NEVER notify.
        let genericReq = try request(1, sats: 1500)
        payer.setNextJournalFailureReason("route not found")
        payer.answer(.success(.outcome(.failed(attemptId: "f1", reason: "the payment method reported a failure"))))
        await readSettlingNotices([genericReq], by: service)
        XCTAssertEqual(notices.posted, [])

        let refusedReq = try request(2, sats: 1500)
        payer.answer(.success(.refused(code: "destination")))
        await readSettlingNotices([refusedReq], by: service)
        XCTAssertEqual(notices.posted, [])

        let unknownReq = try request(3, sats: 1500)
        payer.answer(.success(.unknown))
        await readSettlingNotices([unknownReq], by: service)
        XCTAssertEqual(notices.posted, [])

        // Typed balanceTooLow while Spending rails are unsettled stays silent.
        railsSettled.withLock { $0 = false }
        let unsettledReq = try request(5, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "f5", reason: "the payment method reported a failure"))))
        await readSettlingNotices([unsettledReq], by: service)
        XCTAssertEqual(notices.posted, [])
        railsSettled.withLock { $0 = true }

        // Typed balanceTooLow fails closed when payment checks cannot be read (throws -> nil).
        failChecks.withLock { $0 = true }
        let unknownChecksReq = try request(6, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "f6", reason: "the payment method reported a failure"))))
        await readSettlingNotices([unknownChecksReq], by: service)
        XCTAssertEqual(notices.posted, [])
        failChecks.withLock { $0 = false }

        // Typed balanceTooLow in journal (even though PaymentOutcome.failed carries generic method failure text) notifies once.
        let feeMarginReq = try request(4, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "f4", reason: "the payment method reported a failure"))))
        await readSettlingNotices([feeMarginReq], by: service)
        XCTAssertEqual(notices.posted, [feeMarginReq.id.key])
        XCTAssertEqual(notices.active, [feeMarginReq.id.key])

        // Next pass at the same 1500-sat balance retains the notice (fee cap is 15 sats -> needs 1515 sats).
        await readSettlingNotices([feeMarginReq], by: service)
        XCTAssertEqual(notices.posted, [feeMarginReq.id.key])
        XCTAssertEqual(notices.active, [feeMarginReq.id.key])

        // Funding above sats + 1% fee cap clears the stale notice without re-paying automatically.
        sendable.withLock { $0 = 1520 }
        await readSettlingNotices([feeMarginReq], by: service)
        XCTAssertEqual(notices.active, [])
    }

    @MainActor
    func testResolvedDisabledAndOpenRequestSheetClearInsufficientBalanceNotice() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in true },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // 1. Resolved request clears active notice and prunes persisted key.
        let req1 = try request(1, sats: 1500)
        await readSettlingNotices([req1], by: service)
        XCTAssertEqual(notices.active, [req1.id.key])
        try await readSettlingNotices([request(1, amount: PaykitBitcoin.amount(sats: 1500), status: .paid)], by: service)
        XCTAssertEqual(notices.active, [])
        XCTAssertEqual(try file.load().insufficientBalanceNotified?.contains(req1.id.key), false)

        // 2. Opening the request's payment sheet clears its notice immediately.
        let req2 = try request(2, sats: 1500)
        await readSettlingNotices([req2], by: service)
        XCTAssertEqual(notices.active, [req2.id.key])
        let sheets = Sheets()
        sheets.openRequest = req2.id
        service.requestSheetChanged(in: sheets)
        await eventually("opening the payment sheet clears its insufficient-balance notice") { notices.active.isEmpty }
        sheets.openRequest = nil

        // 3. Disabling allowances clears active insufficient-balance notices.
        let req3 = try request(3, sats: 1500)
        await readSettlingNotices([req3], by: service)
        XCTAssertEqual(notices.active, [req3.id.key])
        isEnabled.withLock { $0 = false }
        await readSettlingNotices([req3], by: service)
        XCTAssertEqual(notices.active, [])

        // 4. Re-enabling, restarting the allowance (two empty reads), then blocking/deleting via noteGone clears its notice.
        isEnabled.withLock { $0 = true }
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req4 = try request(4, sats: 1500)
        await readSettlingNotices([req4], by: service)
        XCTAssertEqual(notices.active, [req4.id.key])
        try service.noteGone(peer().bytes)
        await eventually("blocking or deleting a contact clears its insufficient-balance notice") { notices.active.isEmpty }
        withExtendedLifetime(sheets) {}
    }

    func testNoticeOnlyBalanceSettledCheckNeverStartsPaymentForFundedEligibleRequest() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = true }
        let service = service(
            isBalanceConfirmedShort: { _ in false },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // Stage a funded eligible request in wallet without running afterReceive / payWaiting.
        let funded = try request(20, sats: 1500)
        await wallet.set(requests: [funded])

        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(payer.payments, [], "Notice-only settlement reevaluation must never trigger automatic payments")
        XCTAssertEqual(asks.withLock { $0 }, 0, "Notice-only check must not trigger proof sends")
        XCTAssertEqual(notices.posted, [])
    }

    func testBlockedNotificationIODoesNotStallPaymentsOrProofSends() async throws {
        let notices = FakeInsufficientNotifier()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        canPay.withLock { $0 = true }
        let service = service(
            isBalanceConfirmedShort: { _ in false },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // Block notification I/O strictly for the payment pass under test, with bounded waits that always release.
        notices.onIsAllowed = {
            for await _ in gate {}
        }
        let req = try request(21, sats: 1500)
        let done = expectation(description: "payment pass completes while notification I/O stays blocked")
        let paymentTask = Task {
            await self.read([req], by: service)
            done.fulfill()
        }
        let paymentWait = await XCTWaiter().fulfillment(of: [done], timeout: 5)
        if paymentWait != .completed {
            release.finish()
            paymentTask.cancel()
        }
        await paymentTask.value
        XCTAssertEqual(paymentWait, .completed, "Payment pass must not stall behind blocked notification I/O")
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
        XCTAssertGreaterThan(asks.withLock { $0 }, 0, "sendQueued must not wait behind notification I/O")

        release.finish()
        let drained = expectation(description: "notice queue drains once notification I/O unblocks")
        let drainTask = Task {
            await service.waitForInsufficientBalanceNotices()
            drained.fulfill()
        }
        let drainWait = await XCTWaiter().fulfillment(of: [drained], timeout: 5)
        if drainWait != .completed {
            service.stop()
            drainTask.cancel()
        }
        await drainTask.value
        XCTAssertEqual(drainWait, .completed, "Notice queue must drain cleanly once notification I/O unblocks")
    }

    func testAsyncDeliveryRechecksKnownChangesAndKeepsNoticeWhilePaymentIsPending() async throws {
        let notices = FakeInsufficientNotifier()
        let checks = OSAllocatedUnfairLock(initialState: [PaykitPaymentCheck]())
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in true },
            paymentChecks: { checks.withLock { $0 } },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // 1. Request becomes held during async post -> withdrawn immediately.
        let heldReq = try request(30, sats: 1500)
        let heldUpdated = try request(30, amount: PaykitBitcoin.amount(sats: 1500), held: PaykitFakeRefusal(.attemptFailed))
        notices.onPost = { [wallet] _ in
            await wallet?.set(requests: [heldUpdated])
        }
        await readSettlingNotices([heldReq], by: service)
        XCTAssertEqual(notices.active, [], "Notice must be withdrawn if request became held during async delivery")

        // 2. Request becomes manual-only during async post -> withdrawn immediately.
        let manualReq = try request(31, sats: 1500)
        let manualUpdated = try request(31, amount: PaykitBitcoin.amount(sats: 1500), manualOnly: true)
        notices.onPost = { [wallet] _ in
            await wallet?.set(requests: [manualUpdated])
        }
        await readSettlingNotices([manualReq], by: service)
        XCTAssertEqual(notices.active, [], "Notice must be withdrawn if request became manual-only during async delivery")

        // 3. A pending check alone doesn't establish that a posted notice has ended.
        let pendingReq = try request(32, sats: 1500)
        notices.onPost = { _ in
            checks.withLock {
                $0 = [PaykitPaymentCheck(attemptId: "p-race", requestHash: pendingReq.id.requestHash, periodStart: nil, activity: nil)]
            }
        }
        await readSettlingNotices([pendingReq], by: service)
        XCTAssertEqual(notices.active, [pendingReq.id.key])
        checks.withLock { $0 = [] }

        // 4. User opts out of notifications during async post -> withdrawn immediately.
        let optOutReq = try request(33, sats: 1500)
        notices.onPost = { _ in
            notices.isAllowed = false
        }
        await readSettlingNotices([optOutReq], by: service)
        XCTAssertEqual(notices.active, [], "Notice must be withdrawn if notifications were opted out during async delivery")
        notices.isAllowed = true

        // 5. Contact is deleted during async post -> withdrawn immediately.
        let goneContactReq = try request(34, sats: 1500)
        let payeeBytes = try peer().bytes
        notices.onPost = { [wallet] _ in
            await wallet?.delete(peer: payeeBytes)
        }
        await readSettlingNotices([goneContactReq], by: service)
        XCTAssertEqual(notices.active, [], "Notice must be withdrawn if contact was removed during async delivery")
    }

    func testPersistBeforePostFailsClosedOnWriteErrorRollsBackRefusalAndDedupesAfterCancellation() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in true },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // 1. Key is persisted to disk BEFORE post() runs, so cancellation/crash after add never repeats on restart.
        let persistedBeforePost = OSAllocatedUnfairLock(initialState: false)
        let req1 = try request(40, sats: 1500)
        let stateFile = try XCTUnwrap(file)
        notices.onPost = { key in
            let saved = (try? stateFile.load().insufficientBalanceNotified?.contains(key)) == true
            persistedBeforePost.withLock { $0 = saved }
            // Simulate wallet close / task cancellation right as add runs.
            service.stop()
        }
        await readSettlingNotices([req1], by: service)
        XCTAssertTrue(persistedBeforePost.withLock { $0 }, "Dedup key must be durably persisted before post()")
        XCTAssertEqual(notices.posted, [req1.id.key])

        // Even after clearing active notifications and restarting, the cancelled/crashed delivery never duplicates.
        notices.onPost = nil
        notices.clearActive()
        let restarted = self.service(
            isBalanceConfirmedShort: { _ in true },
            insufficientBalanceNotifier: notices.notifier()
        )
        await readSettlingNotices([req1], by: restarted)
        XCTAssertEqual(notices.posted, [req1.id.key], "Must not repeat after cancellation/restart")

        // 2. If post() refuses without delivering, the persisted key rolls back cleanly.
        let req2 = try request(41, sats: 1500)
        notices.allowPost = false
        await readSettlingNotices([req2], by: restarted)
        XCTAssertEqual(try file.load().insufficientBalanceNotified?.contains(req2.id.key), false)
        notices.allowPost = true
        await readSettlingNotices([req2], by: restarted)
        XCTAssertTrue(notices.posted.contains(req2.id.key))

        // 3. Failed deduplication persistence fails closed (never posts an unrecorded notice), and works once writable.
        let roDir = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-ro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path)
            try? FileManager.default.removeItem(at: roDir)
        }
        let roFile = PaykitStateFile<PaykitAutomaticPaymentState>(url: roDir.appendingPathComponent("automatic-payments.json"))
        let failingService = self.service(
            file: roFile,
            isBalanceConfirmedShort: { _ in true },
            insufficientBalanceNotifier: notices.notifier()
        )
        await readSettlingNotices([], by: failingService)
        await readSettlingNotices([], by: failingService)
        let req3 = try request(42, sats: 1500)
        await wallet.set(requests: [req3])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)
        let postsBefore = notices.posted.count
        await failingService.checkInsufficientBalanceNotices()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path)
        XCTAssertEqual(notices.posted.count, postsBefore, "Failed persistence must fail closed and never post")

        await failingService.checkInsufficientBalanceNotices()
        XCTAssertTrue(notices.posted.contains(req3.id.key), "Once writable, the same eligible request posts cleanly")
    }

    func testNoticeYieldsToPaymentAndMarksAReconciliationForBackupEvenWithoutItsAnswer() async throws {
        let notices = FakeInsufficientNotifier()
        let busy = OSAllocatedUnfairLock(initialState: true)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier(),
            walletBusy: { busy.withLock { $0 } }, allowanceChecked: { changes.withLock { $0 += 1 } }
        )
        let active = try allowance()
        await wallet.set(allowances: [active])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(90)
        await readSettlingNotices([req], by: service)
        let whileBusy = await wallet.reconcileCalls
        XCTAssertEqual(whileBusy, 0)
        XCTAssertTrue(notices.posted.isEmpty)
        busy.withLock { $0 = false }
        await wallet.set(reconciledUsage: .failure(WalletError.Closed), for: active.record)
        service.resumeDeferredNotices()
        await service.waitForInsufficientBalanceNotices()
        let after = await wallet.reconcileCalls
        XCTAssertGreaterThan(after, 0)
        XCTAssertEqual(changes.withLock { $0 }, after)
        XCTAssertTrue(notices.posted.isEmpty)
        XCTAssertTrue(payer.payments.isEmpty)
    }

    func testManualAndIneligibleRequestsWithdrawNoticesButUnreadableOrPendingPaymentsWait() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier())
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let manual = try request(90)
        let pending = try request(93)
        try await readSettlingNotices([manual, request(91), request(92), pending], by: service)
        XCTAssertEqual(notices.active.count, 4)
        service.leaveToUser(manual.id)
        store.breakStore()
        try await wallet.set(requests: [manual, request(91, status: .held), request(92, status: .divergent), request(93, status: .mayBePaid)])
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [manual.id.key, pending.id.key])
        store.repairStore()
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [pending.id.key])
        XCTAssertTrue(payer.payments.isEmpty)
    }

    func testLaterNoticeCheckDistinguishesMissingEvidenceFromLostCoverage() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier())
        let active = try allowance()
        await wallet.set(allowances: [active])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(70, sats: 1500)
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.active, [req.id.key])

        try await wallet.set(allowances: [allowance(paidSats: nil)])
        await service.checkInsufficientBalanceNotices()
        await wallet.leaveOut(allowances: [1])
        await service.checkInsufficientBalanceNotices()
        await wallet.leaveOut()
        await wallet.failNextRead()
        await service.checkInsufficientBalanceNotices()
        try await wallet.set(allowances: [allowance(paidSats: 1)])
        await wallet.set(reconciledUsage: .success(nil), for: active.record)
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [req.id.key], "Unread totals, a partial list or missing usage are inconclusive")

        try await wallet.set(allowances: [allowance(consented: false)])
        await service.checkInsufficientBalanceNotices()
        XCTAssertTrue(notices.active.isEmpty)
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertTrue(payer.payments.isEmpty)
    }

    func testUncertainSpendingAndContactRefreshLeaveExistingNoticeUntilFunded() async throws {
        let notices = FakeInsufficientNotifier()
        let settled = OSAllocatedUnfairLock(initialState: true)
        let other = try request(72)
        let check = PaykitPaymentCheck(attemptId: "other", requestHash: other.id.requestHash, activity: nil)
        canPay.withLock { $0 = false }
        let service = service(
            areSpendingRailsSettled: { settled.withLock { $0 } },
            isBalanceConfirmedShort: { _ in settled.withLock { $0 } },
            paymentChecks: { [check] }, insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // A paid record still awaiting confirmation for another request cannot spend again.
        try store.save([Self.attempt("other", for: other.id, state: .paid)])
        let req = try request(71)
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.active, [req.id.key])
        settled.withLock { $0 = false }
        try await wallet.set(unclear: [peer().bytes])
        await service.checkInsufficientBalanceNotices()
        await wallet.set(unclear: [])
        await wallet.set(requests: [req, other])
        await service.checkInsufficientBalanceNotices()
        canPay.withLock { $0 = true }
        service.recheckPostedNotices()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [req.id.key], "An unconfirmed balance cannot resolve an alert")
        settled.withLock { $0 = true }
        try store.save(store.load() + [Self.attempt("in-flight", for: request(73).id, state: .submitting)])
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [req.id.key])
        try store.save([Self.attempt("other", for: other.id, state: .paid), Self.attempt("in-flight", for: request(73).id, state: .failed)])
        service.recheckPostedNotices()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertTrue(notices.active.isEmpty)
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertTrue(payer.payments.isEmpty)
    }

    func testRestrictedWalletCleansUpKnownOutcomesWithoutStartingNoticesOrReconciling() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let notices = FakeInsufficientNotifier()
        let held = OSAllocatedUnfairLock(initialState: false)
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier(),
            isOwnKeyHeldBack: { held.withLock { $0 } }
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let requests = try [request(80), request(81), request(82)]
        await readSettlingNotices(requests, by: service)
        XCTAssertEqual(notices.active.count, 3)
        let calls = await wallet.reconcileCalls
        try await wallet.set(allowances: [allowance(paidSats: 1)])
        let newRequest = try request(83)
        PaykitWalletPause.shared.set(true)
        try await wallet.set(requests: [request(80, status: .paid), requests[1], requests[2], newRequest])
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [requests[1].id.key, requests[2].id.key])
        PaykitWalletPause.shared.set(false)
        held.withLock { $0 = true }
        try await wallet.set(requests: [request(81, status: .cancelled), requests[2], newRequest])
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [requests[2].id.key])
        held.withLock { $0 = false }
        service.awaitReconciliation()
        try await wallet.set(requests: [request(82, status: .expired), newRequest])
        await service.checkInsufficientBalanceNotices()
        XCTAssertTrue(notices.active.isEmpty)
        XCTAssertEqual(notices.posted.count, 3)
        let after = await wallet.reconcileCalls
        XCTAssertEqual(after, calls)
        XCTAssertTrue(payer.payments.isEmpty)
    }

    func testOtherUsableAllowanceCannotKeepFailedRecordsNoticeAfterRestart() async throws {
        let notices = FakeInsufficientNotifier()
        let makeService = {
            self.service(
                canPay: { $0 <= 1500 }, areSpendingRailsSettled: { true }, isBalanceConfirmedShort: { $0 > 1500 },
                insufficientBalanceNotifier: notices.notifier()
            )
        }
        let service = makeService()
        try await wallet.set(allowances: [allowance(1), allowance(2)])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(74, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "first-fee", reason: "failed"))))
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.active, [req.id.key])

        let restarted = makeService()
        await readSettlingNotices([req], by: restarted)
        XCTAssertEqual(notices.active, [req.id.key])
        try await wallet.set(allowances: [allowance(1, status: .ended), allowance(2)])
        await restarted.checkInsufficientBalanceNotices()
        XCTAssertTrue(notices.active.isEmpty)
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
    }

    func testProofFlushDefersFeeNoticeOnceWithoutAnotherPayment() async throws {
        let notices = FakeInsufficientNotifier()
        let busy = OSAllocatedUnfairLock(initialState: false)
        let service = service(
            canPay: { $0 <= 1500 }, areSpendingRailsSettled: { true }, isBalanceConfirmedShort: { $0 > 1500 },
            insufficientBalanceNotifier: notices.notifier(), walletBusy: { busy.withLock { $0 } }
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(75, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "deferred-fee", reason: "failed"))))
        busy.withLock { $0 = true }
        await readSettlingNotices([req], by: service)
        service.resumeDeferredNotices()
        XCTAssertTrue(notices.posted.isEmpty)
        busy.withLock { $0 = false }
        service.resumeDeferredNotices()
        service.resumeDeferredNotices()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
    }

    /// `refused` arrives while another request is open, and its automatic payment is refused for lack of funds.
    @MainActor
    private func refuseWhileAnotherRequestIsOpen(
        _ refused: OneTimeRequest, notices: FakeInsufficientNotifier, sheets: Sheets
    ) async throws -> PaykitAutomaticPayments {
        let service = service(
            canPay: { $0 <= 1500 }, areSpendingRailsSettled: { true }, isBalanceConfirmedShort: { $0 > 1500 },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let open = try request(2, from: 4)
        sheets.openRequest = open.id
        service.requestSheetChanged(in: sheets)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "refused-while-open", reason: "failed"))))
        await readSettlingNotices([open, refused], by: service)
        service.resumeDeferredNotices()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertTrue(notices.posted.isEmpty)
        return service
    }

    @MainActor
    private func close(_ sheets: Sheets, of service: PaykitAutomaticPayments) async {
        sheets.openRequest = nil
        service.requestSheetChanged(in: sheets)
        await service.payWaiting()?.value
        await service.waitForInsufficientBalanceNotices()
    }

    @MainActor
    func testFeeRefusedWhileAnotherRequestIsOpenIsNoticedOnceAfterItCloses() async throws {
        let notices = FakeInsufficientNotifier()
        let sheets = Sheets()
        let refused = try request(81, sats: 1500)
        let service = try await refuseWhileAnotherRequestIsOpen(refused, notices: notices, sheets: sheets)

        // Closing the sheet alone has to bring the notice.
        sheets.openRequest = nil
        service.requestSheetChanged(in: sheets)
        await eventually("the notice is posted") { notices.posted == [refused.id.key] }
        await service.waitForInsufficientBalanceNotices()

        await service.payWaiting()?.value
        await service.waitForInsufficientBalanceNotices()

        XCTAssertEqual(notices.posted, [refused.id.key])
        XCTAssertEqual(payer.payments, [Payment(request: refused.id, allowance: 1, sats: 1500)])
    }

    @MainActor
    func testFeeRefusedWhileAnotherRequestIsOpenIsNoticedAfterItsSheetWentWithItsScene() async throws {
        let notices = FakeInsufficientNotifier()
        var sheets: Sheets? = Sheets()
        let refused = try request(87, sats: 1500)
        let service = try await refuseWhileAnotherRequestIsOpen(refused, notices: notices, sheets: XCTUnwrap(sheets))

        sheets = nil
        service.resumeDeferredNotices()
        await service.waitForInsufficientBalanceNotices()

        XCTAssertEqual(notices.posted, [refused.id.key])
    }

    @MainActor
    func testFeeRefusalKeptForAnOpenRequestIsDroppedOnceItsOwnRequestIsOverOrSeen() async throws {
        for (hash, end) in [(UInt8(82), "canceled"), (83, "expired"), (84, "opened")] {
            let notices = FakeInsufficientNotifier()
            let sheets = Sheets()
            var refused = try request(hash, sats: 1500)
            refused.proposalExpiresAtMs = nowMs + 60000
            let service = try await refuseWhileAnotherRequestIsOpen(refused, notices: notices, sheets: sheets)

            switch end {
            case "canceled":
                refused.status = .cancelled
                try await wallet.set(requests: [request(2, from: 4), refused])
            case "expired":
                pass(minutes: 2)
            default:
                sheets.openRequest = refused.id
                service.requestSheetChanged(in: sheets)
            }
            await close(sheets, of: service)

            XCTAssertTrue(notices.posted.isEmpty, end)
            XCTAssertEqual(payer.payments.filter { $0.request == refused.id }.count, 1, end)
            service.stop()
        }
    }

    func testNoticeIsNotAddedForARequestThatExpiredWhileIOSAnswered() async throws {
        let added = OSAllocatedUnfairLock(initialState: [String]())
        let answerTakes = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        let notifier = PaykitAutomaticPayments.InsufficientBalanceNotifier(
            isAllowed: { true },
            post: { [date] key, subjectText, identity, isCurrent, isStillShort in
                await PaykitAllowanceNotifier.postInsufficientBalance(
                    requestKey: key, subjectText: subjectText, identity: identity, isCurrent: isCurrent, isStillShort: isStillShort,
                    authorization: {
                        let seconds = answerTakes.withLock { $0 }
                        date.withLock { $0 += seconds }
                        return .authorized
                    },
                    notificationsEnabled: { true },
                    add: { _ in added.withLock { $0.append(key) } },
                    withdraw: { _ in }
                )
            },
            activeKeys: { [] },
            remove: { _ in },
            removeAll: {}
        )
        canPay.withLock { $0 = false }
        let service = service(isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notifier)
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        var inTime = try request(85, sats: 1500)
        inTime.proposalExpiresAtMs = nowMs + 60000
        await readSettlingNotices([inTime], by: service)
        XCTAssertEqual(added.withLock { $0 }, [inTime.id.key])

        var tooLate = try request(86, sats: 1500)
        tooLate.proposalExpiresAtMs = nowMs + 60000
        answerTakes.withLock { $0 = 120 }
        await readSettlingNotices([tooLate], by: service)
        XCTAssertEqual(added.withLock { $0 }, [inTime.id.key])
    }

    /// A request whose refusal was put off for a busy wallet.
    private func putOffRefusal(
        _ hash: UInt8, notices: FakeInsufficientNotifier,
        whileReadingBalance: OSAllocatedUnfairLock<(@Sendable () async -> Void)?>,
        busy: OSAllocatedUnfairLock<Bool> = OSAllocatedUnfairLock(initialState: false),
        areChannelsCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> (PaykitAutomaticPayments, OneTimeRequest) {
        let service = service(
            canPay: { $0 <= 1500 }, areSpendingRailsSettled: { true },
            isBalanceConfirmedShort: { sats in
                let change = whileReadingBalance.withLock { next in
                    defer { next = nil }
                    return next
                }
                await change?()
                return sats > 1500 && areChannelsCurrent()
            },
            insufficientBalanceNotifier: notices.notifier(), walletBusy: { busy.withLock { $0 } }
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let refused = try request(hash, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "put-off-\(hash)", reason: "failed"))))
        busy.withLock { $0 = true }
        await readSettlingNotices([refused], by: service)
        XCTAssertTrue(notices.posted.isEmpty)
        busy.withLock { $0 = false }
        return (service, refused)
    }

    @MainActor
    func testRequestOpenedWhileItsPutOffCheckReadsTheBalanceGetsNoNotice() async throws {
        let notices = FakeInsufficientNotifier()
        let whileReadingBalance = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
        let (service, refused) = try await putOffRefusal(88, notices: notices, whileReadingBalance: whileReadingBalance)
        let sheets = Sheets()
        whileReadingBalance.withLock {
            $0 = { @MainActor in
                sheets.openRequest = refused.id
                service.requestSheetChanged(in: sheets)
            }
        }

        service.resumeDeferredNotices()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertEqual(sheets.openRequest, refused.id)
        await close(sheets, of: service)

        XCTAssertTrue(notices.posted.isEmpty)
        XCTAssertEqual(payer.payments.count, 1)
    }

    @MainActor
    func testRequestOpenedAndClosedWhileItsPutOffCheckAsksForPermissionGetsNoNotice() async throws {
        let notices = FakeInsufficientNotifier()
        let (service, refused) = try await putOffRefusal(89, notices: notices, whileReadingBalance: .init(initialState: nil))
        let sheets = Sheets()
        let wasOpened = OSAllocatedUnfairLock(initialState: false)
        notices.onIsAllowed = { @MainActor in
            notices.onIsAllowed = nil
            sheets.openRequest = refused.id
            service.requestSheetChanged(in: sheets)
            sheets.openRequest = nil
            service.requestSheetChanged(in: sheets)
            // The pass the closing starts is over before the check goes on.
            await Task.yield()
            await service.payWaiting()?.value
            wasOpened.withLock { $0 = true }
        }

        service.resumeDeferredNotices()
        await service.waitForInsufficientBalanceNotices()

        XCTAssertTrue(wasOpened.withLock { $0 })
        XCTAssertTrue(notices.posted.isEmpty)
        XCTAssertEqual(payer.payments.count, 1)
    }

    func testAPutOffCheckThatIsPutOffAgainStillBringsItsNotice() async throws {
        for (hash, reason) in [(UInt8(91), "busy"), (92, "channels"), (93, "inactive")] {
            let notices = FakeInsufficientNotifier()
            let busy = OSAllocatedUnfairLock(initialState: false)
            let areChannelsCurrent = OSAllocatedUnfairLock(initialState: true)
            let whileReadingBalance = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
            let (service, refused) = try await putOffRefusal(
                hash, notices: notices, whileReadingBalance: whileReadingBalance, busy: busy,
                areChannelsCurrent: { areChannelsCurrent.withLock { $0 } }
            )
            switch reason {
            case "busy":
                whileReadingBalance.withLock { $0 = { busy.withLock { $0 = true } } }
            case "channels":
                whileReadingBalance.withLock {
                    $0 = {
                        areChannelsCurrent.withLock { $0 = false }
                        PaykitAutomaticPayments.deferNotice.get()?(.channels)
                    }
                }
            default:
                isAppActive.withLock { $0 = false }
            }
            service.resumeDeferredNotices()
            await service.waitForInsufficientBalanceNotices()
            XCTAssertTrue(notices.posted.isEmpty, reason)

            busy.withLock { $0 = false }
            areChannelsCurrent.withLock { $0 = true }
            if reason == "inactive" {
                isAppActive.withLock { $0 = true }
                await service.payWaiting()?.value
            } else {
                service.resumeDeferredNotices(channelsUpdated: reason == "channels")
            }
            await service.waitForInsufficientBalanceNotices()

            XCTAssertEqual(notices.posted, [refused.id.key], reason)
            XCTAssertEqual(payer.payments.filter { $0.request == refused.id }.count, 1, reason)
            service.stop()
        }
    }

    func testAFeeRefusalThatCameAfterAnEarlierCheckReadItsListStillGetsItsNotice() async throws {
        let notices = FakeInsufficientNotifier()
        let service = service(
            canPay: { $0 <= 1500 }, areSpendingRailsSettled: { true }, isBalanceConfirmedShort: { $0 > 1500 },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let (waiting, refused) = try (request(91, sats: 2000), request(92, sats: 1500))
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "after-the-list", reason: "failed"))))
        await wallet.set(requests: [waiting])
        // The check has its list by then, and the payment fails before it goes on.
        await wallet.setWhileAskedForContact {
            await self.read([waiting, refused], by: service)
        }
        await service.checkInsufficientBalanceNotices()
        await service.waitForInsufficientBalanceNotices()

        XCTAssertEqual(notices.posted, [waiting.id.key, refused.id.key])
        XCTAssertEqual(payer.payments, [Payment(request: refused.id, allowance: 1, sats: 1500)])
    }

    @MainActor
    func testFeeRefusalWithoutABalanceAnswerIsAskedAgainUntilItIsAnswered() async throws {
        let ends = ["short", "covered", "canceled", "paid", "expired", "declined", "gone", "opened", "partly listed", "unsettled"]
        for (index, end) in ends.enumerated() {
            let notices = FakeInsufficientNotifier()
            let isCovered = OSAllocatedUnfairLock(initialState: false)
            let isSettled = OSAllocatedUnfairLock(initialState: true)
            let balanceChecks = OSAllocatedUnfairLock(initialState: 0)
            let sheets = Sheets()
            let service = service(
                canPay: { sats in isCovered.withLock { $0 } || sats <= 1500 },
                areSpendingRailsSettled: {
                    let settled = isSettled.withLock { $0 }
                    if !settled {
                        PaykitAutomaticPayments.deferNotice.get()?(.spark)
                    }
                    return settled
                },
                isBalanceConfirmedShort: { sats in
                    balanceChecks.withLock { $0 += 1 }
                    return sats > 1500
                },
                insufficientBalanceNotifier: notices.notifier()
            )
            let checkAgain = {
                await service.payWaiting()?.value
                await service.waitForInsufficientBalanceNotices()
            }
            await wallet.set(requests: [])
            try await wallet.set(allowances: [allowance()])
            await readSettlingNotices([], by: service)
            await readSettlingNotices([], by: service)
            var req = try request(UInt8(91 + index), sats: 1500)
            req.proposalExpiresAtMs = nowMs + 60000
            payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
            payer.answer(.success(.outcome(.failed(attemptId: "unanswered-\(end)", reason: "failed"))))
            // As when the last balance check got no answer in time.
            notices.allowPost = false
            await readSettlingNotices([req], by: service)
            let asked = balanceChecks.withLock { $0 }
            await checkAgain()
            XCTAssertGreaterThan(balanceChecks.withLock { $0 }, asked, "Still unanswered, so asked again: \(end)")
            XCTAssertTrue(notices.posted.isEmpty, end)

            notices.allowPost = true
            switch end {
            case "covered":
                isCovered.withLock { $0 = true }
            case "canceled", "paid":
                req.status = end == "paid" ? .paid : .cancelled
                await wallet.set(requests: [req])
            case "expired":
                pass(minutes: 2)
            case "declined":
                service.userDeclined(req.id)
            case "gone":
                await wallet.set(requests: [])
            case "opened":
                sheets.openRequest = req.id
                service.requestSheetChanged(in: sheets)
                sheets.openRequest = nil
                service.requestSheetChanged(in: sheets)
            case "partly listed":
                await wallet.set(requests: [])
                await wallet.leaveOut(requests: 1)
                let before = balanceChecks.withLock { $0 }
                await checkAgain()
                XCTAssertEqual(balanceChecks.withLock { $0 }, before, "Not asked about while it is missing")
                await wallet.set(requests: [req])
                await wallet.leaveOut()
            case "unsettled":
                // The failure now also waits for Spark, and the answer comes at a later pass first.
                isSettled.withLock { $0 = false }
                await checkAgain()
                isSettled.withLock { $0 = true }
                isCovered.withLock { $0 = true }
            default:
                break
            }
            await checkAgain()
            let answered = balanceChecks.withLock { $0 }
            isCovered.withLock { $0 = false }
            service.sparkBalanceSettled()
            await service.waitForInsufficientBalanceNotices()
            if end == "gone" {
                await wallet.set(requests: [req])
            }
            await checkAgain()

            XCTAssertEqual(notices.posted, ["short", "partly listed"].contains(end) ? [req.id.key] : [], end)
            XCTAssertEqual(balanceChecks.withLock { $0 }, answered, "Used up: \(end)")
            XCTAssertEqual(payer.payments.filter { $0.request == req.id }.count, 1, end)
            service.stop()
        }
    }

    func testRequestWithAReceiptGetsNoNoticeAndLosesTheOneItHas() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier())
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        try await readSettlingNotices([withReceipt(request(90, sats: 1500))], by: service)
        XCTAssertTrue(notices.posted.isEmpty)

        // The receipt comes while the notice is being added.
        let duringPost = try request(91, sats: 1500)
        let paidDuringPost = withReceipt(duringPost)
        notices.onPost = { [wallet] _ in
            await wallet?.set(requests: [paidDuringPost])
        }
        await readSettlingNotices([duringPost], by: service)
        XCTAssertEqual(notices.posted, [duringPost.id.key])
        XCTAssertEqual(notices.active, [])
    }

    func testADeliveredNoticeGoesAtTheNextCheckOnceTheRequestHasAReceipt() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier())
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let later = try request(92, sats: 1500)
        await readSettlingNotices([later], by: service)
        XCTAssertEqual(notices.active, [later.id.key])
        await readSettlingNotices([withReceipt(later)], by: service)
        XCTAssertEqual(notices.active, [])
    }

    private func withReceipt(_ request: OneTimeRequest) -> OneTimeRequest {
        var paid = request
        paid.receipt = Receipt(
            record: paid.record, payee: paid.id.payee, requestHash: paid.id.requestHash, period: nil, attemptId: "a1", messageId: "m1",
            acceptedAtMs: nil, paymentReference: nil, metadataJson: nil
        )
        return paid
    }

    func testFeeMissedOnWalletReleaseWaitsForSettledSparkWithoutPayingAgain() async throws {
        let notices = FakeInsufficientNotifier()
        let busy = OSAllocatedUnfairLock(initialState: false)
        let settled = OSAllocatedUnfairLock(initialState: true)
        let service = service(
            canPay: { $0 <= 1500 },
            areSpendingRailsSettled: {
                guard settled.withLock({ $0 }) else {
                    PaykitAutomaticPayments.deferNotice.get()?(.spark)
                    return false
                }
                return true
            },
            isBalanceConfirmedShort: { $0 > 1500 },
            insufficientBalanceNotifier: notices.notifier(), walletBusy: { busy.withLock { $0 } }
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(76, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "spark-after-flush", reason: "failed"))))
        busy.withLock { $0 = true }
        await readSettlingNotices([req], by: service)
        settled.withLock { $0 = false }
        busy.withLock { $0 = false }
        service.resumeDeferredNotices()
        await service.waitForInsufficientBalanceNotices()
        settled.withLock { $0 = true }
        service.resumeDeferredNotices(channelsUpdated: true)
        await service.waitForInsufficientBalanceNotices()
        XCTAssertTrue(notices.posted.isEmpty)
        service.sparkBalanceSettled()
        service.sparkBalanceSettled()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
    }

    func testAFeeNoticeWaitsForATransferThatStartsWhileSparkSyncs() async throws {
        snapshotAppDefaults("transfers")
        UserDefaults.standard.removeObject(forKey: "transfers")
        let notices = FakeInsufficientNotifier()
        let synced = OSAllocatedUnfairLock(initialState: false)
        let service = service(
            canPay: { $0 <= 1500 },
            areSpendingRailsSettled: { @MainActor in
                if let transfers = try? Bitkit.TransferStorage.shared.getActiveTransfers(), !transfers.isEmpty {
                    return PaykitAutomaticPayments.areSpendingRailsSettledNow()
                }
                guard synced.withLock({ $0 }) else {
                    PaykitAutomaticPayments.deferNotice.get()?(.spark)
                    return false
                }
                return true
            },
            isBalanceConfirmedShort: { $0 > 1500 },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(77, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "transfer-during-sync", reason: "failed"))))
        await readSettlingNotices([req], by: service)

        try Bitkit.TransferStorage.shared.insert(Bitkit.Transfer(id: "during-sync", type: .toSavings, amountSats: 1000, createdAt: 1))
        synced.withLock { $0 = true }
        service.sparkBalanceSettled()
        await service.waitForInsufficientBalanceNotices()
        service.recheckPostedNotices()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertTrue(notices.posted.isEmpty, "The transfer is still under way")

        // What it moved is there only once Spark synced again.
        synced.withLock { $0 = false }
        try Bitkit.TransferStorage.shared.markSettled(id: "during-sync", settledAt: 2)
        service.recheckPostedNotices()
        await service.waitForInsufficientBalanceNotices()
        XCTAssertTrue(notices.posted.isEmpty, "Spark has to sync after the transfer")
        synced.withLock { $0 = true }
        service.sparkBalanceSettled()
        await service.waitForInsufficientBalanceNotices()

        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
    }

    func testFeeNoticeUsesWholeSatsWithinTheAutomaticFeeCap() async throws {
        let notices = FakeInsufficientNotifier()
        let sendable = OSAllocatedUnfairLock<UInt64>(initialState: 171)
        let service = service(
            canPay: { sats in sendable.withLock { $0 >= sats } }, areSpendingRailsSettled: { true },
            isBalanceConfirmedShort: { sats in sendable.withLock { $0 < sats } },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(75, sats: 171)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "fee-171", reason: "failed"))))
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.active, [req.id.key])
        // Spark accepts at most 1 sat under 1710 msat. Exactly 172 clears an existing notice.
        sendable.withLock { $0 = 172 }
        await service.checkInsufficientBalanceNotices()
        XCTAssertTrue(notices.active.isEmpty)

        // The same funds arriving after a refusal but before evaluation also suppress a new alert.
        sendable.withLock { $0 = 171 }
        notices.onIsAllowed = { sendable.withLock { $0 = 172 } }
        let next = try request(76, sats: 171)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "fee-172", reason: "failed"))))
        await readSettlingNotices([next], by: service)
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(payer.payments.map(\.request), [req.id, next.id])
    }

    func testSparkBalanceOfExactlyTheAmountAndFeeLimitEndsAFeeNotice() async throws {
        let notices = FakeInsufficientNotifier()
        let balance = OSAllocatedUnfairLock<UInt64>(initialState: 1504)
        let checksUntilArrival = OSAllocatedUnfairLock(initialState: 0)
        let sendable: @Sendable () -> UInt64 = {
            Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: balance.withLock { $0 })
        }
        let service = service(
            canPay: { $0 <= sendable() }, canPayWithFee: { sats in balance.withLock { sats <= $0 } },
            areSpendingRailsSettled: { true },
            isBalanceConfirmedShort: { sats in
                let isArriving = checksUntilArrival.withLock { left in
                    left -= 1
                    return left == 0
                }
                if isArriving {
                    balance.withLock { $0 = 1515 }
                }
                return sendable() < sats
            },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(77, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "fee-1504", reason: "failed"))))
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.active, [req.id.key])

        balance.withLock { $0 = 1514 }
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [req.id.key], "One sat short of the amount and its fee limit")
        balance.withLock { $0 = 1515 }
        XCTAssertLessThan(sendable(), 1515)
        await service.checkInsufficientBalanceNotices()
        XCTAssertTrue(notices.active.isEmpty)

        let next = try request(78, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "fee-1515", reason: "failed"))))
        await readSettlingNotices([next], by: service)
        XCTAssertEqual(notices.posted, [req.id.key], "Exactly enough is no shortfall")

        balance.withLock { $0 = 1514 }
        // The last check before the notice is the second one.
        checksUntilArrival.withLock { $0 = 2 }
        let last = try request(80, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "fee-rising", reason: "failed"))))
        await readSettlingNotices([last], by: service)
        XCTAssertEqual(balance.withLock { $0 }, 1515)
        XCTAssertEqual(notices.posted, [req.id.key], "The balance became enough while it was checked")
        XCTAssertEqual(payer.payments.map(\.request), [req.id, next.id, last.id])
    }

    func testAFeeNoticeWithoutAFeeLimitStillLeavesSparksFee() async throws {
        let notices = FakeInsufficientNotifier()
        let balance = OSAllocatedUnfairLock<UInt64>(initialState: 100)
        let sendable: @Sendable () -> UInt64 = {
            Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: balance.withLock { $0 })
        }
        let service = service(
            canPay: { $0 <= sendable() }, canPayWithFee: { sats in balance.withLock { sats <= $0 } },
            areSpendingRailsSettled: { true }, isBalanceConfirmedShort: { sendable() < $0 },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        // The balance covers the amount alone by the time the refused payment is looked at.
        notices.onIsAllowed = { balance.withLock { $0 = 99 } }
        let req = try request(81, sats: 99)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "fee-99", reason: "failed"))))
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(payer.payments.map(\.request), [req.id])
        XCTAssertEqual(notices.active, [req.id.key])
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.active, [req.id.key])

        notices.onIsAllowed = nil
        balance.withLock { $0 = 100 }
        await service.checkInsufficientBalanceNotices()
        XCTAssertTrue(notices.active.isEmpty)
    }

    func testANoticeWhoseShortfallEndedWhileItWaitedIsNotMarkedAsPosted() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let isShort = OSAllocatedUnfairLock(initialState: true)
        let service = service(isBalanceConfirmedShort: { _ in isShort.withLock { $0 } }, insufficientBalanceNotifier: notices.notifier())
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        // A deposit starts while the notice waits its turn.
        notices.whileQueued = { isShort.withLock { $0 = false } }
        let req = try request(84)
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.posted, [])

        notices.whileQueued = nil
        isShort.withLock { $0 = true }
        await service.checkInsufficientBalanceNotices()
        XCTAssertEqual(notices.posted, [req.id.key])
    }

    func testARequestThatTakesOnlyLnurlGetsTheFundsNotice() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let isRunning = OSAllocatedUnfairLock(initialState: true)
        let service = service(
            isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier(),
            isNodeRunning: { isRunning.withLock { $0 } }
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(79, acceptedEndpointIdentifiers: [PaykitBitcoin.lightningLnurl])
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(notices.active, [req.id.key])

        // Spark alone pays BOLT11 only.
        isRunning.withLock { $0 = false }
        await service.checkInsufficientBalanceNotices()
        let lnurl = try request(82, acceptedEndpointIdentifiers: [PaykitBitcoin.lightningLnurl])
        await readSettlingNotices([req, lnurl], by: service)
        XCTAssertEqual(notices.active, [req.id.key], "The one that is up stays, and no new one comes")
        let bolt11 = try request(83, acceptedEndpointIdentifiers: [PaykitBitcoin.lightningBolt11])
        await readSettlingNotices([req, lnurl, bolt11], by: service)
        XCTAssertEqual(notices.posted, [req.id.key, bolt11.id.key])
        XCTAssertTrue(payer.payments.isEmpty)
    }

    func testEndedAllowanceSuppressesQueuedFeeRefusal() async throws {
        let notices = FakeInsufficientNotifier()
        let service = service(
            canPay: { $0 <= 1500 }, areSpendingRailsSettled: { true }, isBalanceConfirmedShort: { $0 > 1500 },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let ended = try allowance(status: .ended)
        notices.onIsAllowed = { [wallet] in
            await wallet?.set(allowances: [ended])
        }
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "queued-fee", reason: "failed"))))
        let req = try request(52, sats: 1500)
        await readSettlingNotices([req], by: service)
        XCTAssertEqual(payer.payments, [Payment(request: req.id, allowance: 1, sats: 1500)])
        XCTAssertTrue(notices.posted.isEmpty)
    }

    func testAllowanceEndingDuringDeliveryWithdrawsOrdinaryAndFeeInclusiveNotices() async throws {
        let notices = FakeInsufficientNotifier()
        let ended = try allowance(status: .ended)
        let service = service(
            canPay: { [canPay] sats in canPay.withLock { $0 } && sats <= 1500 },
            areSpendingRailsSettled: { true },
            isBalanceConfirmedShort: { [canPay] sats in !canPay.withLock { $0 } || sats > 1500 },
            insufficientBalanceNotifier: notices.notifier()
        )
        for fee in [false, true] {
            try await wallet.set(allowances: [allowance()])
            await readSettlingNotices([], by: service)
            await readSettlingNotices([], by: service)
            canPay.withLock { $0 = fee }
            if fee {
                payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
                payer.answer(.success(.outcome(.failed(attemptId: "fee-at-post", reason: "failed"))))
            }
            let req = try request(fee ? 54 : 53, sats: 1500)
            notices.onPost = { [wallet] _ in await wallet?.set(allowances: [ended]) }
            await readSettlingNotices([req], by: service)
            XCTAssertEqual(notices.posted.last, req.id.key)
            XCTAssertTrue(notices.active.isEmpty)
        }
    }

    func testWalletCloseDoesNotWaitForBlockedNoticeRead() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(isBalanceConfirmedShort: { _ in true }, insufficientBalanceNotifier: notices.notifier())
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)
        let req = try request(55, sats: 1500)
        await wallet.set(requests: [req])
        let entered = expectation(description: "contact read started")
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await wallet.setWhileAskedForContact {
            entered.fulfill()
            // This independent read stays blocked even if the caller is cancelled.
            let read = Task { for await _ in gate {} }
            await read.value
        }
        let check = Task { await service.checkInsufficientBalanceNotices() }
        await fulfillment(of: [entered], timeout: 5)
        service.identityLeaves()
        let closed = expectation(description: "sign-out finished before contact read")
        Task {
            await service.ended()
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 2)
        service.reset()
        release.finish()
        await check.value
        XCTAssertTrue(notices.posted.isEmpty)
        XCTAssertNotEqual(try file.load().insufficientBalanceNotified?.contains(req.id.key), true)
    }

    func testFundsArrivingDuringPostWithdrawOrdinaryAndFeeInclusiveNotices() async throws {
        // 1. Ordinary shortage: funds arrive while post() is in flight -> immediately withdrawn.
        let notices = FakeInsufficientNotifier()
        let confirmedShort = OSAllocatedUnfairLock(initialState: true)
        canPay.withLock { $0 = false }
        let service = service(
            areSpendingRailsSettled: { true },
            isBalanceConfirmedShort: { _ in confirmedShort.withLock { $0 } },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        let ordinaryReq = try request(50, sats: 1500)
        notices.onPost = { [canPay] _ in
            canPay.withLock { $0 = true }
            confirmedShort.withLock { $0 = false }
        }
        await readSettlingNotices([ordinaryReq], by: service)
        XCTAssertEqual(notices.posted, [ordinaryReq.id.key])
        XCTAssertEqual(notices.active, [], "Ordinary shortage notice must be withdrawn if funds arrived during post")

        // 2. Fee-inclusive Site 3 shortage: funds above sats + fee cap arrive during post() -> immediately withdrawn.
        let feeNotices = FakeInsufficientNotifier()
        let sendable = OSAllocatedUnfairLock<UInt64>(initialState: 1500)
        let feeService = self.service(
            canPay: { sats in sendable.withLock { $0 >= sats } },
            areSpendingRailsSettled: { true },
            isBalanceConfirmedShort: { sats in sendable.withLock { $0 < sats } },
            insufficientBalanceNotifier: feeNotices.notifier()
        )
        let feeReq = try request(51, sats: 1500)
        payer.setNextJournalFailureReason(PaykitWalletPaymentMethod.balanceTooLow)
        payer.answer(.success(.outcome(.failed(attemptId: "f-arrive", reason: "the payment method reported a failure"))))
        feeNotices.onPost = { _ in
            sendable.withLock { $0 = 1520 }
        }
        await readSettlingNotices([feeReq], by: feeService)
        XCTAssertEqual(feeNotices.posted, [feeReq.id.key])
        XCTAssertEqual(feeNotices.active, [], "Fee-inclusive notice must be withdrawn if funds arrived during post")
    }

    func testSparkAndOrdinaryNoticeChecksSerializeAndRecheckEpochAfterNotificationAwaits() async throws {
        let notices = FakeInsufficientNotifier()
        canPay.withLock { $0 = false }
        let service = service(
            isBalanceConfirmedShort: { _ in true },
            insufficientBalanceNotifier: notices.notifier()
        )
        try await wallet.set(allowances: [allowance()])
        await readSettlingNotices([], by: service)
        await readSettlingNotices([], by: service)

        // 1. Block the Spark-triggered check inside isAllowed while the wallet is initially empty; meanwhile a new
        // covered request arrives and an ordinary pass runs. Serialization ensures the Spark check runs before the
        // ordinary check, or refreshes after it, so an old empty snapshot can never cancel the newer alert.
        let (gate, release) = AsyncStream<Void>.makeStream()
        let blockedOnce = OSAllocatedUnfairLock(initialState: false)
        let enteredIsAllowed = expectation(description: "Spark check entered isAllowed")
        defer { release.finish() }
        notices.onIsAllowed = {
            let shouldBlock = blockedOnce.withLock { already in
                guard !already else { return false }
                already = true
                return true
            }
            if shouldBlock {
                enteredIsAllowed.fulfill()
                for await _ in gate {}
            }
        }

        let sparkCheckTask = Task {
            await service.checkInsufficientBalanceNotices()
        }
        await fulfillment(of: [enteredIsAllowed], timeout: 5)

        let req = try request(60, sats: 1500)
        await read([req], by: service)
        release.finish()
        await sparkCheckTask.value
        await service.waitForInsufficientBalanceNotices()
        XCTAssertEqual(notices.posted, [req.id.key])
        XCTAssertEqual(notices.active, [req.id.key], "Older Spark check must not cancel newer alert")

        // 2. If wallet stops (epoch changes) while a notice check is suspended in isAllowed, the stale task must NOT
        // call removeAll() against alerts after the epoch change.
        let (epochGate, epochRelease) = AsyncStream<Void>.makeStream()
        let epochEntered = expectation(description: "Notice check entered isAllowed before stop")
        defer { epochRelease.finish() }
        let removeAllBefore = notices.removedAllCount
        notices.isAllowed = false
        notices.onIsAllowed = {
            epochEntered.fulfill()
            for await _ in epochGate {}
        }
        let staleTask = Task {
            await service.checkInsufficientBalanceNotices()
        }
        await fulfillment(of: [epochEntered], timeout: 5)
        service.stop()
        epochRelease.finish()
        await staleTask.value
        XCTAssertEqual(notices.removedAllCount, removeAllBefore, "Stale-epoch check must not remove alerts after stop")
    }
}
