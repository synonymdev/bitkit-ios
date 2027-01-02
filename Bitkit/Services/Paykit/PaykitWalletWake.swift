import BitkitCore
import Foundation
import Paykit
import UserNotifications

/// What a push wake does with the wallet: it reads the feed and lists the requests. No payment resumes and no Allowance pays.
protocol PaykitWakeWallet: Sendable {
    /// One bounded receive.
    func receive() async throws -> PaykitWakeRead
    /// Returns once the contacts whose messages wait were looked up, or after a limit. It also sends what waits.
    func lookUpContacts() async
    func requests() async throws -> [OneTimeRequest]
    /// Takes the reminders away of subscriptions that ended.
    func removeEndedReminders() async
    /// What contacts offer this identity, for an alert.
    func offers() async throws -> (subscriptions: [RecurringRequest], allowances: [AllowanceView])
    func shutdown() async
}

/// What a wake found in the wallet.
struct PaykitWakeList {
    let requests: [PaykitIncomingRequest]
    /// Read only for a notification.
    var offers: [PaykitPushOffer] = []

    /// Whose alerts go.
    func settled(at date: Date) -> Set<PaykitPushSubject> {
        PaykitPushContext.settled(requests).union(offers.filter { !$0.isOpen(at: date) }.map(\.subject))
    }
}

struct PaykitWakeRead {
    /// More waits to be read at once.
    let more: Bool
    /// A contact's message waits until Paykit has looked them up.
    let awaitsContacts: Bool
    let isKeyRotated: Bool
    var incomplete = false
}

/// A notification may expire even while the SDK is loading or waiting on a network call.
/// Revoke its store before handing the alert back to iOS, and refuse any subsequent retry.
final class PaykitNotificationStore: @unchecked Sendable {
    private let lock = NSLock()
    private var store: PaykitWalletStore?
    private var ended = false

    func open(in directory: URL) throws -> PaykitWalletStore {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            store?.revoke()
            let opened = try PaykitWalletStore(directory: directory)
            store = opened
            return opened
        }
    }

    func end() {
        lock.withLock {
            ended = true
            store?.revoke()
            store = nil
        }
    }
}

/// Opens the installed Paykit wallet for a push wake, from the app or the notification extension, through the app group
/// store: it reads the feed, lists the requests and shuts down. It pays nothing: its payment method refuses every pay,
/// and the payments a restart cut short and an Allowance's due payments wait for the next start in the app. Built only on
/// files the extension compiles, never on the payment rails.
struct PaykitWalletWake {
    /// How many receives a wake reads at most before it lists the requests.
    static let maxReceives = 5

    /// How long the offers may take, and by when after its start a wake is done with them. iOS gives a notification about 30 seconds.
    var offersLimit: Duration = .seconds(5)
    var offersEnd: Duration = .seconds(20)
    private let forNotification: Bool

    /// The wake reads without the app's pre-read Allowance check. One mark covers all reads while it owns the wallet.
    static func missedAllowanceCheck(in directory: URL) -> URL {
        directory.appendingPathComponent("allowance-check-needed")
    }

    /// The extension may acquire the wallet while the app finishes a read whose store was revoked.
    /// Keep the comparison and removal together so that a later wake cannot lose its own check.
    private static func withMarkerLock(at url: URL, _ body: () throws -> Void) throws {
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EAGAIN) }
        defer { flock(fd, LOCK_UN) }
        try body()
    }

    static func markWake(at url: URL) throws {
        try withMarkerLock(at: url) {
            try Data(UUID().uuidString.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func clearWake(at url: URL, checked: Data) {
        try? withMarkerLock(at: url) {
            guard try Data(contentsOf: url) == checked else { return }
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Whether Paykit may open at all: the flag is on and the network has a Dispatch.
    var isEnabled: () -> Bool = { PaykitFeatureFlags.isUIEnabled && Env.paykitDispatchOrigin != nil }
    /// The public key of the identity whose wallet is installed on this device, nil when none is.
    var identity: () -> String? = Self.storedIdentity
    /// The scopes the installed wallet must have been enrolled with, when the caller knows them: a wallet enrolled with
    /// others is not woken.
    var scopes: String?
    var directory: URL = Env.paykitStorage
    var enrollment: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    /// Loads the installed wallet under its App ID; throws `StorageError.InUse` while another process holds the store.
    var load: (_ directory: URL, _ appId: Data) async throws -> PaykitWakeWallet

    /// `includesUsdt` is the app's own `Env.isUsdtEnabled`, passed in since a notification extension's bundle lacks the
    /// USDT settings it reads.
    init(homeserver: @escaping () -> WalletHomeserver, includesUsdt: Bool, notificationStore: PaykitNotificationStore? = nil) {
        forNotification = notificationStore != nil
        load = { directory, appId in
            let host = try WalletHost(
                store: notificationStore?.open(in: directory) ?? PaykitWalletStore(directory: directory),
                homeserver: homeserver(),
                method: PaykitWakePaymentMethod(),
                declaration: PaykitWakePaymentMethod.declaration,
                endpoints: PaykitWakePaymentMethod.endpoints(includesUsdt: includesUsdt),
                // As in the app: a receive under a host that doesn't publish signs the public endpoints away.
                config: WalletConfig(publishesRecord: true)
            )
            return try await PaykitWakeNativeWallet(wallet: host.load(appId: appId), notificationAppId: notificationStore == nil ? nil : appId)
        }
    }

    init(
        isEnabled: @escaping () -> Bool, identity: @escaping () -> String?, directory: URL, enrollment: PaykitEnrollmentStateStore,
        forNotification: Bool = false, load: @escaping (URL, Data) async throws -> PaykitWakeWallet
    ) {
        self.forNotification = forNotification
        self.isEnabled = isEnabled
        self.identity = identity
        self.directory = directory
        self.enrollment = enrollment
        self.load = load
    }

    /// The installed wallet's App ID: nil unless the enrollment marker names the identity (and the scopes, when given), whose signer
    /// didn't remove the app, and its store is on disk.
    func installedAppId() -> Data? {
        guard let identity = identity(), let state = try? enrollment.load(), PubkyPublicKeyFormat.matches(state.identity, identity),
              !state.isRemoved, scopes.map({ state.matches(identity: identity, scopes: $0) }) ?? true, let appId = state.appId,
              FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: directory).path)
        else { return nil }
        return appId
    }

    /// The payable requests. A notification needs all states to clear settled alerts, and only after a full read, and the offers too.
    /// Nil when Paykit is off, the wallet isn't installed for the identity, another process holds
    /// it (`InUse`), or it fails to open or read. The wallet is shut down before this returns, unless a notification's offers take too
    /// long: its store then ends with the alert.
    /// Stops early, shut down and with nil, once `isCurrent` turns false, as at a wipe or shutdown in the app.
    func openForWake(isCurrent: @Sendable () -> Bool = { true }) async -> PaykitWakeList? {
        let wakeEnd = ContinuousClock.now.advanced(by: offersEnd)
        guard isCurrent(), isEnabled(), let appId = installedAppId() else { return nil }
        let wallet: PaykitWakeWallet
        do {
            wallet = try await load(directory, appId)
        } catch {
            Logger.info("Paykit wallet not opened for a wake: \(Self.describe(error))", context: "PaykitWalletWake")
            return nil
        }
        do {
            // Fail closed before receive can judge a request. Another wake, or a crash, must not erase the missed check.
            try Self.markWake(at: Self.missedAllowanceCheck(in: directory))
            var hasLookedUp = false
            var complete = false
            for round in 1 ... Self.maxReceives {
                guard isCurrent(), !Task.isCancelled else { break }
                let read = try await wallet.receive()
                if read.isKeyRotated {
                    // The app may not run now, so its next opening finds the store not backed up.
                    try? FileManager.default.removeItem(at: PaykitWalletStore.backedUpUrl(in: directory))
                }
                complete = !read.more && !read.incomplete
                guard !read.more else { continue }
                // The message the wake is for can be one that waits. Only another read takes it.
                guard read.awaitsContacts, !hasLookedUp, round < Self.maxReceives else { break }
                hasLookedUp = true
                await wallet.lookUpContacts()
            }
            guard !forNotification || complete, isCurrent(), !Task.isCancelled else {
                await wallet.shutdown()
                return nil
            }
            if forNotification {
                await wallet.removeEndedReminders()
            }
            let requests = try await wallet.requests().compactMap { request -> PaykitIncomingRequest? in
                guard let payee = try? Self.publicKey(request.id.payee) else { return nil }
                return PaykitIncomingRequest(request, payee: payee)
            }
            guard forNotification else {
                await wallet.shutdown()
                return PaykitWakeList(requests: requests.filter { $0.status == .payable })
            }
            // Offers that can't be read, or not in time, hold no request's alert up.
            let deadline = min(wakeEnd, .now.advanced(by: offersLimit))
            let offers: [PaykitPushOffer]? = deadline <= .now ? [] : await withDeadline(deadline) {
                await (try? wallet.offers()).map(Self.offers) ?? []
            }
            if offers == nil {
                // It ends only once the offers were read.
                Task { await wallet.shutdown() }
            } else {
                await wallet.shutdown()
            }
            return PaykitWakeList(requests: requests, offers: offers ?? [])
        } catch {
            Logger.warn("Paykit wake read failed: \(Self.describe(error))", context: "PaykitWalletWake")
            await wallet.shutdown()
            return nil
        }
    }

    private static func offers(_ listed: (subscriptions: [RecurringRequest], allowances: [AllowanceView])) -> [PaykitPushOffer] {
        let subscriptions = listed.subscriptions.compactMap { request in
            (try? publicKey(request.id.payee)).flatMap { PaykitPushOffer(request, contact: $0) }
        }
        let allowances = listed.allowances.compactMap { allowance in
            (try? publicKey(allowance.counterparty)).flatMap { PaykitPushOffer(allowance, contact: $0) }
        }
        return subscriptions + allowances
    }

    /// The extension cannot decide which requests to pay automatically. Leave those to the app.
    static func notificationRequests(_ requests: [OneTimeRequest], allowances: AllowanceList) -> [OneTimeRequest] {
        let known = allowances.complete && allowances.leftOut == allowances.neverOpen
        let peers = Set(allowances.entries.filter {
            $0.role != .allowee && ![.rejected, .ended, .conflicted].contains($0.status)
        }.map(\.counterparty))
        return requests.filter {
            $0.status != .open || $0.manualOnly || PaykitBitcoin.sats($0.amount) == nil || (known && !peers.contains($0.id.payee))
        }
    }

    static func isInUse(_ error: Error) -> Bool {
        if case .InUse = error as? StorageError {
            return true
        }
        if case let .Storage(failure) = error as? WalletError, case .InUse = failure {
            return true
        }
        return false
    }

    private static func describe(_ error: Error) -> String {
        isInUse(error) ? "in use" : String(describing: type(of: error))
    }

    /// The public key of the identity whose secret key this device keeps, nil when it keeps none.
    static func storedIdentity() -> String? {
        guard let key = try? Keychain.loadString(key: .pubkySecretKey), !key.isEmpty else { return nil }
        return (try? BitkitCore.normalizePubkyPublicKey(value: BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: key)))
            .flatMap(PubkyPublicKeyFormat.normalized)
    }

    private static func publicKey(_ peer: Data) throws -> String {
        try BitkitCore.normalizePubkyPublicKey(value: BitkitCore.pubkyPublicKeyFromBytes(bytes: peer))
    }
}

extension WalletReceiveReport {
    /// Whether the read registered a new receive key.
    var isKeyRotated: Bool {
        events.contains {
            if case .key(event: .rotated) = $0.data {
                true
            } else {
                false
            }
        }
    }
}

struct PaykitWakeNativeWallet: PaykitWakeWallet, @unchecked Sendable {
    /// iOS gives a wake about 30 seconds, and a contact who never answers takes longer.
    private static let lookUpLimit: Duration = .seconds(10)

    let wallet: NativeWallet
    let notificationAppId: Data?

    func receive() async throws -> PaykitWakeRead {
        let report = try await wallet.receive()
        return PaykitWakeRead(
            more: report.more && !report.stopped, awaitsContacts: report.sendersAwaited > 0, isKeyRotated: report.isKeyRotated,
            incomplete: report.stopped || report.accountGone || report.recordsUnlisted != nil || report.scopeKeysAwaited
                || report.sendersAwaited > 0 || report.events.contains {
                    switch $0.data {
                    case .delivery(.keptBatchesWaiting), .inbox(.protocolDeferred): true
                    default: false
                    }
                }
        )
    }

    func lookUpContacts() async {
        _ = await withDeadline(Self.lookUpLimit) {
            do {
                try await wallet.flush()
            } catch {
                Logger.warn("Paykit wake looked up no contacts", context: "PaykitWalletWake")
            }
        }
    }

    private struct NotListed: Error {}

    /// A list that isn't complete tells nothing, as in the app. One that lacks some still tells of the others: an alert goes only once its
    /// request is listed as over.
    func requests() async throws -> [OneTimeRequest] {
        let list = try await wallet.requests()
        guard list.complete else { throw NotListed() }
        guard let notificationAppId else { return list.entries }
        guard try await wallet.paused() == nil else { throw NotListed() }
        // A restored request may not itself carry the blocked status.
        let blocked = try await Set(wallet.blockedCounterparties())
        if !blocked.isEmpty, let context = PaykitPushContext.load(), context.appId == notificationAppId {
            await PaykitPushWake.clearDelivered(for: context.identity, blocked: blocked)
        }
        let visible = list.entries.filter { !blocked.contains($0.id.payee) }
        guard visible.contains(where: { $0.status == .open && !$0.manualOnly }) else { return visible }
        return try await PaykitWalletWake.notificationRequests(visible, allowances: wallet.allowances())
    }

    func offers() async throws -> (subscriptions: [RecurringRequest], allowances: [AllowanceView]) {
        let blocked = try await Set(wallet.blockedCounterparties())
        let subscriptions = try await wallet.recurringRequests()
        let allowances = try await wallet.allowances()
        guard subscriptions.complete, allowances.complete else { throw NotListed() }
        return (
            subscriptions.entries.filter { !blocked.contains($0.id.payee) },
            allowances.entries.filter { !blocked.contains($0.counterparty) }
        )
    }

    func removeEndedReminders() async {
        let center = UNUserNotificationCenter.current()
        let planned = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(PaykitPushWake.reminderIdPrefix) }
        guard !planned.isEmpty, let subscriptions = try? await wallet.recurringRequests(), subscriptions.complete else { return }
        center.removePendingNotificationRequests(withIdentifiers: PaykitPushWake.endedReminders(planned, subscriptions: subscriptions.entries))
    }

    func shutdown() async {
        do {
            try await wallet.shutdown()
        } catch {
            Logger.warn("Paykit wake shutdown failed", context: "PaykitWalletWake")
        }
    }
}

/// The wake's payment method: it pays nothing and judges no proof, so a receive in the wake changes no payment. A proof
/// waits as not yet verified, and a lookup as not known yet, until the app's own method answers them.
final class PaykitWakePaymentMethod: PaymentMethod, @unchecked Sendable {
    static let reason = "paykit wake pays nothing"

    /// The app's own declaration and endpoints, so the installed wallet sees the same method.
    static let declaration = MethodDeclaration(
        idempotent: true,
        idempotencyRetentionMs: nil,
        history: true,
        historyRetentionMs: nil,
        historySurvivesRestore: false,
        longestCompletionMs: 24 * 60 * 60 * 1000,
        paymentTimeToleranceMs: 2 * 60 * 60 * 1000
    )

    static func endpoints(includesUsdt: Bool) -> [EndpointSupport] {
        PaykitBitcoin.endpointSupport() + (includesUsdt ? [PaykitUsdt.endpointSupport] : [])
    }

    func selectEndpoints(candidates: [EndpointCandidate], requestedAmount _: Amount?) throws -> SelectedEndpoints {
        SelectedEndpoints(payable: [], undecided: candidates.map { UndecidedEndpoint(id: $0.id, error: .NotSubmitted(reason: Self.reason)) })
    }

    func transfer(endpoint _: String, payload _: String, amount _: Amount) throws -> MethodTransfer {
        throw MethodError.NotSubmitted(reason: Self.reason)
    }

    func pay(payment _: MethodPayment) async throws -> MethodOutcome {
        throw MethodError.NotSubmitted(reason: Self.reason)
    }

    /// Never nil, which would let a payment be made again.
    func payment(attemptId _: String) async throws -> MethodOutcome? {
        throw MethodError.Unknown(reason: Self.reason)
    }

    func allowanceHistory(payer _: Data) async throws -> [MethodHandoff]? {
        nil
    }

    func verify(proof _: MethodProof) async throws -> UInt64? {
        throw MethodError.Unknown(reason: Self.reason)
    }

    /// Never false, which would drop a proof for good.
    func paidBy(proof _: MethodProof, sender _: Data) async throws -> Bool {
        throw MethodError.Unknown(reason: Self.reason)
    }

    /// The app method's rule, read from the proof alone: a failure here would drop a proof for good.
    func settlementId(endpoint: String, proofJson: Data) throws -> Data? {
        Self.settlementId(endpoint: endpoint, proofJson: proofJson)
    }

    static func settlementId(endpoint: String, proofJson: Data) -> Data? {
        if endpoint == PaykitUsdt.identifier {
            return PaykitUsdt.Proof(json: proofJson)?.settlementId
        }
        guard let proof = PaykitBitcoin.Proof(json: proofJson), proof.isForEndpoint(endpoint) else { return nil }
        return proof.settlementId
    }
}
