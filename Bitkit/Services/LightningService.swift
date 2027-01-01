import BitkitCore
import Combine
import Foundation
import os

// TODO: catch all errors and pass a readable error message to the UI

/// A Lightning rail that needs no channels (Breez SDK on Spark). The main app sets it; the notification
/// extension leaves it unset.
protocol ChannelFreeLightningRail: AnyObject {
    @MainActor var isReady: Bool { get }
    @MainActor var balanceSats: UInt64 { get }
    func receive(amountSats: UInt64?, description: String, expirySecs: UInt32) async throws -> String
    /// Refuses before sending when the prepared fee is above `maxFeeSats`, runs `recheckBeforeSubmission` after its last
    /// await before the payment goes out, and `beforeSubmission` right before it does.
    func send(
        bolt11: String,
        sats: UInt64?,
        maxFeeSats: UInt64?,
        recheckBeforeSubmission: @escaping () async throws -> Void,
        beforeSubmission: @escaping () throws -> Void
    ) async throws -> String
    func estimateRoutingFees(bolt11: String, amountSats: UInt64?) async throws -> UInt64
    /// Throws when the rail could not list its payments, so a duplicate-payment check can tell that from none.
    func lightningPayments() async throws -> [ChannelFreeRailPayment]
    /// Whether the rail's last wallet sync reached it, and started after `seconds` since 1970 when given. The rail
    /// finishes an interrupted send only on such a sync, so before one its list can lack a send that went out.
    func hasSynced(after seconds: UInt64?) async -> Bool
    /// What the operators show of this wallet's Lightning sends of `bolt11`, nil when they show none. Throws when they
    /// can't be asked or the answer can't be read.
    func lightningSendStatus(bolt11: String) async throws -> LightningPaymentStatus?
    /// Whether this app would have paid `bolt11` by a direct Spark transfer, which `lightningSendStatus` can't see.
    func mayPayBySparkTransfer(bolt11: String, sats: UInt64?) async throws -> Bool
    /// Whether this build sent the invoice with `paymentHash` under a derived key, so a retry under that key can't pay twice.
    func hasKeyedSend(paymentHash: String) -> Bool
    /// Whether `bolt11` carries this wallet's own Spark address, false while the rail isn't connected.
    func carriesOwnSparkAddress(bolt11: String) async -> Bool
    /// Whether `bolt11` names a channel to reach its payee through, false while the rail isn't connected.
    func hasRouteHints(bolt11: String) async -> Bool
}

@MainActor
extension ChannelFreeLightningRail {
    /// The most the rail can send once its fee is paid, so a payment near the full balance isn't offered and then refused.
    var sendableSats: UInt64 {
        ChannelFreeRailFees.sendableSats(balanceSats: balanceSats)
    }
}

enum ChannelFreeRailFees {
    /// Spark keeps 0.25% of a Lightning send as its service fee, on top of routing.
    static let serviceFeePpm: UInt64 = 2500

    static func sendableSats(balanceSats: UInt64) -> UInt64 {
        // The fee on the sent amount, rounded up, must fit beside it: amount + ceil(amount * ppm / 1e6) <= balance.
        let scaled = balanceSats.multipliedFullWidth(by: 1_000_000)
        let sendable = (1_000_000 + serviceFeePpm).dividingFullWidth((scaled.high, scaled.low)).quotient
        let fee = sendable / 1_000_000 * serviceFeePpm + (sendable % 1_000_000 * serviceFeePpm + 999_999) / 1_000_000
        return sendable + fee <= balanceSats || sendable == 0 ? sendable : sendable - 1
    }
}

/// The channel-free rail refused a payment before anything left the wallet: the rail was not connected, could not
/// prepare the payment, or its fee was over the caller's limit. A Paykit request or allowance can then end as failed.
/// The rail runs here but isn't connected, so its payments are unknown rather than none.
struct ChannelFreeRailUnavailable: Error {}

/// A caller's `beforeSubmission` check stopped a send before it was submitted, so nothing left the wallet.
struct SendStoppedBeforeSubmission: Error {}

struct ChannelFreeRailSendRefused: LocalizedError {
    let reason: String
    var underlying: Error?
    /// A still-valid invoice created before the restore, as Spark can't show it didn't pay it then.
    var isRestoredInvoiceUnverified = false

    static func restoredInvoiceUnverified() -> ChannelFreeRailSendRefused {
        ChannelFreeRailSendRefused(reason: t("wallet__payment_restored_invoice"), isRestoredInvoiceUnverified: true)
    }

    /// Always the user copy in `reason`; the underlying error is for logs.
    var errorDescription: String? {
        reason
    }
}

/// A Lightning payment the channel-free rail sent or received.
struct ChannelFreeRailPayment: Equatable {
    let paymentHash: String
    let direction: LightningPaymentDirection
    let status: LightningPaymentStatus
    let preimage: String?
    var timestamp: UInt64 = 0
    var feeSats: UInt64 = 0
    /// Without the fee; nil for a send Spark doesn't list yet.
    var amountSats: UInt64?

    /// The attempt that decides an outbound payment of `paymentHash`: a retried invoice is listed once per attempt,
    /// so a pending or settled one wins over failed ones, then the newest.
    static func latestOutboundAttempt(_ payments: [ChannelFreeRailPayment], paymentHash: String) -> ChannelFreeRailPayment? {
        payments
            .filter { $0.direction == .outbound && $0.paymentHash.caseInsensitiveCompare(paymentHash) == .orderedSame }
            .max { ($0.status == .failed ? 0 : 1, $0.timestamp) < ($1.status == .failed ? 0 : 1, $1.timestamp) }
    }
}

class LightningService {
    var currentWalletIndex: Int = 0

    /// Guards the event callback and the rail events waiting for it, which are set from different threads.
    private let eventCallbackLock = NSLock()
    private var storedEventCallback: (@MainActor (PaymentEvent) -> Void)?
    /// Rail events that arrived before the event callback was set, delivered once it is.
    private var pendingChannelFreeRailEvents: [PaymentEvent] = []
    /// Payment hashes inside a rail send, which Spark lists only once it returns.
    private var railSendsInFlight: Set<String> = []
    /// How many rail sends of each invoice started, so a check can tell one started since it read.
    private var railSendStarts: [String: Int] = [:]
    /// Per payment hash, the latest time Spark dated a failed attempt of it, from its list or its events, so a send's
    /// start is saved after it and that failure never reads as the send's own.
    private var railFailureCreatedAt: [String: UInt64] = [:]
    /// Counts attempts recorded in this run, so a listing drops a hash just when the hash was recorded before the
    /// listing was read, never a retry recorded while it was read.
    private var attemptRecords = 0
    /// The `attemptRecords` count at each hash's latest record.
    private var attemptRecordedAt: [String: Int] = [:]
    weak var channelFreeRail: ChannelFreeLightningRail?
    /// The rail whose payments the duplicate-payment check reads, kept while an emergency exit takes Spark off
    /// Lightning: an invoice Spark paid or is paying is not reported unpaid.
    weak var channelFreePaymentHistory: ChannelFreeLightningRail?
    /// Writes the Activity row of a rail send Spark never settled once its invoice expired: from Spark's own attempt of it
    /// when listed, otherwise by failing the stored pending row. Returns the status saved, nil when the row wasn't.
    var railSendExpired: ((String) async -> LightningPaymentStatus?)?

    static var shared = LightningService()

    private init() {}

    func wipeStorage(walletIndex: Int) async throws {
        let directory = Env.ldkStorage(walletIndex: walletIndex)
        // Before the directory, which a wallet made without the node does not have
        forgetNodeSends()
        guard FileManager.default.fileExists(atPath: directory.path) else {
            Logger.info("No directory of ldk-node to wipe", context: "LightningService")
            return
        }

        Logger.warn("Wiping on lighting wallet...")
        try FileManager.default.removeItem(at: directory)

        Logger.info("Lightning wallet wiped")
    }

    /// Derives the account xpub from the wallet mnemonic. It must equal the one ldk-node of earlier versions exported, as saved
    /// accounts are compared with it as a string; see `WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor:network:)`.
    func exportWatchOnlyAccountXpub(accountIndex: UInt32, addressType: AddressType) async throws -> String {
        guard addressType == .nativeSegwit else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }
        let walletIndex = currentWalletIndex
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }
        let passphraseRaw = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))
        let passphrase = passphraseRaw?.isEmpty == true ? nil : passphraseRaw

        let descriptor = try await ServiceQueue.background(.core) {
            try BitkitCore.deriveOnchainDescriptor(
                mnemonicPhrase: mnemonic,
                network: Env.bitkitCoreNetwork,
                bip39Passphrase: passphrase,
                accountType: .nativeSegwit,
                accountIndex: accountIndex
            )
        }
        return try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: descriptor, network: Env.network)
    }

    func receive(amountSats: UInt64? = nil, description: String, expirySecs: UInt32 = 3600) async throws -> String {
        try await receiveMsats(amountMsats: amountSats.map { $0 * 1000 }, description: description, expirySecs: expirySecs)
    }

    private var ownInvoices: SparkOwnInvoices {
        SparkOwnInvoices(store: railAttemptsStore)
    }

    /// Whether this wallet's Spark made `bolt11`, and it has not expired. A list that can't be read doesn't show it did.
    func isRailInvoice(_ bolt11: String) async -> Bool {
        guard let hash = try? await Bolt11.parse(bolt11).paymentHash else { return false }
        return ownInvoices.contains(paymentHash: hash, now: Int(now().timeIntervalSince1970)) ?? false
    }

    /// Whether paying `bolt11` would pay this wallet itself. A list that can't be read counts as holding it.
    func isOwnInvoice(_ bolt11: String) async -> Bool {
        await isOwnInvoice(bolt11, paymentHash: try? Bolt11.parse(bolt11).paymentHash)
    }

    private func isOwnInvoice(_ bolt11: String, paymentHash: String?) async -> Bool {
        if let paymentHash,
           ownInvoices.contains(paymentHash: paymentHash, now: Int(now().timeIntervalSince1970)) ?? true
        {
            return true
        }
        return await channelFreeRail?.carriesOwnSparkAddress(bolt11: bolt11) ?? false
    }

    /// Spark makes the invoice, or this throws. It is remembered as the wallet's own before it is handed out.
    func receiveMsats(amountMsats: UInt64? = nil, description: String, expirySecs: UInt32 = 3600) async throws -> String {
        // Spark's invoices are whole sats, so any other amount is refused rather than invoiced for less than asked.
        guard (amountMsats ?? 0) % 1000 == 0 else {
            throw AppError(
                message: t("other__lnurl_withdr_error_no_capacity"),
                debugMessage: "Spark invoices are whole sats, not \(amountMsats ?? 0) msat"
            )
        }
        guard let rail = channelFreeRail, await rail.isReady else { throw ChannelFreeRailUnavailable() }
        let amountSats = amountMsats.flatMap { $0 > 0 ? $0 / 1000 : nil }
        let bolt11 = try await rail.receive(amountSats: amountSats, description: description, expirySecs: expirySecs)
        let invoice = try await Bolt11.parse(bolt11)
        ownInvoices.add(paymentHash: invoice.paymentHash, expiresAt: invoice.expiresAt, now: Int(now().timeIntervalSince1970))
        return bolt11
    }

    /// Whether a payer finds a route to `bolt11`, an invoice Spark just made: it names the provider's channel.
    func hasRouteHints(_ bolt11: String) async -> Bool {
        await channelFreeRail?.hasRouteHints(bolt11: bolt11) ?? false
    }

    /// The routing fee limit when a caller sets none: 1% + 50 sats.
    private static func defaultMaxFeeSats(amountSats: UInt64) -> UInt64 {
        amountSats / 100 + 50
    }

    /// Whether Spark can pay the amount and its fee. An amountless invoice still needs funds there.
    @MainActor
    func canSend(amountSats: UInt64) -> Bool {
        guard let rail = channelFreeRail, rail.isReady else { return false }
        return rail.sendableSats >= max(1, amountSats)
    }

    func send(
        bolt11: String,
        sats: UInt64? = nil,
        maxRoutingFeeMsat: UInt64? = nil,
        recheckBeforeSubmission: @escaping () async throws -> Void = {},
        beforeSubmission: @escaping () throws -> Void = {}
    ) async throws -> String {
        // Read once, before the mark below, so a send recorded meanwhile is seen by the checks
        let invoice = try? await Bolt11.parse(bolt11)
        let paymentHash = invoice?.paymentHash
        let expiresAt = invoice?.expiresAt
        if await isOwnInvoice(bolt11, paymentHash: paymentHash) {
            throw ChannelFreeRailSendRefused(reason: t("other__pay_self_invoice_description"))
        }
        // Without its hash no check can tell whether an earlier send paid it
        guard invoice != nil else { throw Self.pendingDuplicate(paymentHash: nil) }
        // Read before the checks, so another send of the invoice admitted after them refuses this one at submission.
        let mark = attemptMark
        if let paid = try await settledEarlierAttempt(
            paymentHash: paymentHash,
            bolt11: bolt11,
            sats: sats,
            invoiceCreatedAt: invoice?.createdAt,
            invoiceExpiresAt: expiresAt
        ) {
            return paid
        }
        guard let rail = channelFreeRail, await rail.isReady else {
            try throwPendingIfInDoubt(paymentHash: paymentHash)
            throw ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"), underlying: ChannelFreeRailUnavailable())
        }
        guard beginRailSend(paymentHash: paymentHash) else { throw Self.pendingDuplicate(paymentHash: paymentHash) }
        var isRailSendEnded = false
        defer {
            if !isRailSendEnded {
                endRailSend(paymentHash: paymentHash)
            }
        }
        // Spark takes no route parameters, so a caller's routing fee cap is checked against its estimate instead.
        if let maxFeeMsat = maxRoutingFeeMsat {
            let feeSats: UInt64
            do {
                feeSats = try await rail.estimateRoutingFees(bolt11: bolt11, amountSats: sats)
            } catch {
                Logger.warn("Spark fee estimate failed: \(error)", context: "LightningService")
                try throwPendingIfInDoubt(paymentHash: paymentHash)
                throw error as? ChannelFreeRailSendRefused ?? ChannelFreeRailSendRefused(
                    reason: t("wallet__payment_failed_description"),
                    underlying: error
                )
            }
            guard feeSats * 1000 <= maxFeeMsat else {
                Logger.info("Spark routing fee of \(feeSats) sats exceeds the limit of \(maxFeeMsat / 1000) sats", context: "LightningService")
                try throwPendingIfInDoubt(paymentHash: paymentHash)
                throw ChannelFreeRailSendRefused(reason: t("wallet__max_possible_fee_rate"))
            }
        }
        var isRefusedAtAdmission = false
        var didRecordAttempt = false
        do {
            return try await rail.send(
                bolt11: bolt11,
                sats: sats,
                maxFeeSats: maxRoutingFeeMsat.map { $0 / 1000 }
                    ?? (sats ?? invoice?.amountMsat.map { $0 / 1000 }).map(Self.defaultMaxFeeSats),
                recheckBeforeSubmission: recheckBeforeSubmission,
                beforeSubmission: { [weak self] in
                    try beforeSubmission()
                    // Spark checks again before it retries the same attempt, which is already admitted.
                    guard !didRecordAttempt else { return }
                    do {
                        try self?.admitSend(paymentHash: paymentHash, since: mark)
                    } catch {
                        isRefusedAtAdmission = true
                        throw error
                    }
                    // Noted once admitted, so a refused attempt never takes the place of the one that went out.
                    self?.recordRailAttempt(paymentHash: paymentHash, expiresAt: expiresAt)
                    didRecordAttempt = true
                    // Kept until Spark settles the attempt, so no retry of the invoice starts meanwhile, also after a
                    // relaunch.
                    if let paymentHash {
                        self?.markRailSendUncertain(paymentHash: paymentHash, since: mark)
                    }
                }
            )
        } catch let refusal as ChannelFreeRailSendRefused {
            // Nothing left the wallet. Refused before submission, this send recorded nothing, so another send's
            // attempt and hold of the invoice stay.
            if let paymentHash, didRecordAttempt {
                endRailSendUncertainty(paymentHash: paymentHash)
                releaseRailAttempt(paymentHash: paymentHash, unlessInFlight: false)
            }
            try throwPendingIfInDoubt(paymentHash: paymentHash)
            throw refusal
        } catch where isRefusedAtAdmission {
            // Nothing of this send left. Refused for a Spark send recorded since the checks, its caller gets that
            // send's outcome, as it may miss its completion.
            guard let paymentHash, eventCallbackLock.withLock({
                attemptsRecorded(since: mark.records).contains(paymentHash.lowercased())
            }) else { throw error }
            endRailSend(paymentHash: paymentHash)
            isRailSendEnded = true
            guard let paid = try await settledRecordedRailSend(paymentHash: paymentHash, since: mark) else { throw error }
            return paid
        } catch {
            // A send that failed once submitted may still go out, so its outcome waits for a later sync. One that
            // failed before it recorded its attempt never reached Spark.
            if let paymentHash, didRecordAttempt {
                markRailSendUncertain(paymentHash: paymentHash, since: mark)
            } else {
                try throwPendingIfInDoubt(paymentHash: paymentHash)
            }
            throw error
        }
    }

    /// Reads a stored activity; tests replace it.
    var storedActivity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }

    var storedPayments: StoredLightningPayments {
        StoredLightningPayments(store: railAttemptsStore, activity: storedActivity)
    }

    /// Whether this build runs the channel-free rail, so a rail that isn't connected may still hold payments; the app
    /// sets it, as extensions build this service without the rail.
    var channelFreeRailSupported: () async -> Bool = { false }

    /// Payment hashes sent over the rail, kept across launches: while the rail can't list its payments, only these may
    /// have an attempt there that another send would repeat.
    var railAttemptsStore: UserDefaults = .standard
    /// The clock a trim checks invoice expiries against; tests set it.
    var now: () -> Date = Date.init
    private static let railAttemptsKey = "channelFreeRailAttemptedPaymentHashes"
    private static let railAttemptExpiriesKey = railAttemptsKey + "Expiries"
    /// Rail sends Spark hasn't settled yet, from submission until Spark reports or lists their attempt succeeded or failed,
    /// or their invoice expired, by hash, with the time they were submitted in seconds since 1970. No other
    /// send of the invoice starts meanwhile. Kept across launches, as Spark may still resume one after a relaunch.
    private static let uncertainRailSendsKey = "channelFreeRailUncertainSendFailedAt"
    /// A listing drops the hashes it shows failed only, or paid once the invoice has expired, so the other rail can't
    /// pay it again, and ones it doesn't show once the invoice expired `unlistedAttemptSettleSeconds` ago. Paid or
    /// unlisted hashes with no known expiry (kept before expiries were, or whose invoice can't be parsed) are dropped
    /// oldest first only past this many per key. A hash whose payment may still be pending always stays.
    private static let railAttemptsLimit = 500
    /// No send starts after its invoice expires, and one settles within its HTLC timeout, which LDK, the usual node, caps at 1008
    /// blocks (about a week). Spark's routes are shorter, so twice that cap leaves room for slow blocks.
    private static let unlistedAttemptSettleSeconds = 14 * 24 * 60 * 60

    /// When the wallet was restored, in seconds since 1970, until Spark lists its sends after a sync since. No backup
    /// keeps `railAttemptsKey`, so that listing fills it, and the sends Spark listed hold their invoices after a relaunch.
    static let sparkHistoryUnseededSinceKey = "sparkHistoryUnseededSince"

    /// Called as a wallet is restored, before Spark starts.
    func markSparkHistoryUnseeded() {
        let since = Int(now().timeIntervalSince1970)
        eventCallbackLock.withLock {
            railAttemptsStore.set(since, forKey: Self.sparkHistoryUnseededSinceKey)
            railAttemptsStore.set(since, forKey: Self.sparkRestoredAtKey)
        }
    }

    /// When the wallet was restored, in seconds since 1970. Spark can report a sync while its payment history failed to
    /// sync, so its list can lack a send it made before then, and a still-valid invoice created before it that Spark
    /// hasn't listed as pending or paid is refused on either rail until it expires, unless Spark's operators show no
    /// live or paid send of it.
    static let sparkRestoredAtKey = "sparkRestoredAt"

    var sparkRestoredAt: Int? {
        eventCallbackLock.withLock { railAttemptsStore.object(forKey: Self.sparkRestoredAtKey) as? Int }
    }

    /// Called when a restore fails before the wallet exists, so nothing stays held for it.
    func clearSparkRestore() {
        clearSparkHistoryUnseeded()
        eventCallbackLock.withLock { railAttemptsStore.removeObject(forKey: Self.sparkRestoredAtKey) }
    }

    func clearSparkHistoryUnseeded() {
        eventCallbackLock.withLock { railAttemptsStore.removeObject(forKey: Self.sparkHistoryUnseededSinceKey) }
    }

    var sparkHistoryUnseededSince: Int? {
        eventCallbackLock.withLock { railAttemptsStore.object(forKey: Self.sparkHistoryUnseededSinceKey) as? Int }
    }

    /// Reads Spark's sends after its sync, which keeps the ones made before a restore in `railAttemptsKey`.
    func listRailSendsIfUnseeded() async {
        guard sparkHistoryUnseededSince != nil else { return }
        _ = try? await channelFreeRailPayments()
    }

    /// `expiresAt` is the invoice's expiry in seconds since 1970, kept beside the hashes.
    /// A retry of a kept hash moves it to the newest end, so a trim working from a listing read before the retry
    /// drops older hashes first.
    func recordRailAttempt(paymentHash: String?, expiresAt: Int? = nil) {
        guard let paymentHash = paymentHash?.lowercased() else { return }
        eventCallbackLock.withLock {
            var hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
            hashes.removeAll { $0 == paymentHash }
            hashes.append(paymentHash)
            railAttemptsStore.set(hashes, forKey: Self.railAttemptsKey)
            attemptRecords += 1
            attemptRecordedAt[paymentHash] = attemptRecords
            var expiries = attemptExpiries()
            expiries[paymentHash] = expiresAt
            railAttemptsStore.set(expiries, forKey: Self.railAttemptExpiriesKey)
        }
    }

    /// Callers hold `eventCallbackLock`.
    private func attemptExpiries() -> [String: Int] {
        railAttemptsStore.dictionary(forKey: Self.railAttemptExpiriesKey) as? [String: Int] ?? [:]
    }

    /// Drops the hashes a listing showed as `failed` only, or as `paid` with an expired invoice, ones it didn't show
    /// (`listed` is every hash it shows) whose invoice expired past `unlistedAttemptSettleSeconds`, and past the limit
    /// the oldest paid or unlisted ones with no known expiry. A hash whose payment may still be pending (`live`) keeps
    /// holding the other rail, as does a paid one whose invoice can still be paid. Callers hold `eventCallbackLock`.
    private func trimSettledAttempts(paid: Set<String>, failed: Set<String>, listed: Set<String>, live: Set<String>) {
        guard let hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) else { return }
        let expiries = attemptExpiries()
        let nowSeconds = Int(now().timeIntervalSince1970)
        // Against now minus the window, as an invoice that never expires is kept at Int.max.
        let isExpired = { (hash: String, settleSeconds: Int) in expiries[hash].map { $0 <= nowSeconds - settleSeconds } == true }
        let live = live.union(uncertainRailSendFailedAt().keys)
        let unsettled = hashes.filter { hash in
            live.contains(hash) || !(failed.contains(hash) || paid.contains(hash) && isExpired(hash, 0)
                || !listed.contains(hash) && isExpired(hash, Self.unlistedAttemptSettleSeconds))
        }
        var excess = unsettled.count - Self.railAttemptsLimit
        var kept: [String] = []
        for hash in unsettled {
            if excess > 0, !live.contains(hash), expiries[hash] == nil, paid.contains(hash) || !listed.contains(hash) {
                excess -= 1
            } else {
                kept.append(hash)
            }
        }
        guard kept.count < hashes.count else { return }
        let keptSet = Set(kept)
        railAttemptsStore.set(kept, forKey: Self.railAttemptsKey)
        railAttemptsStore.set(expiries.filter { keptSet.contains($0.key) }, forKey: Self.railAttemptExpiriesKey)
        attemptRecordedAt = attemptRecordedAt.filter { keptSet.contains($0.key) }
    }

    /// Called once the rail reports the attempt failed or lists none, so a channel retry isn't held while it can't list.
    /// With `unlessInFlight`, skipped while a rail send of the invoice is in flight, as that retry holds it again.
    /// With `since`, skipped too when the hash was in flight when `attemptMark` was read, or recorded after it, as a
    /// retry that ended or was recorded while a listing was read holds it again.
    func releaseRailAttempt(paymentHash: String, unlessInFlight: Bool = true, since mark: AttemptMark? = nil) {
        let hash = paymentHash.lowercased()
        eventCallbackLock.withLock {
            guard !unlessInFlight || !railSendsInFlight.contains(hash) else { return }
            // A send whose outcome is unknown may still go out, whatever an earlier attempt's state.
            guard uncertainRailSendFailedAt()[hash] == nil else { return }
            if let mark, attemptsLive(since: mark).contains(hash) {
                return
            }
            removeAttempts([hash])
        }
    }

    /// The attempts recorded so far and the sends in flight, read before a listing so a trim or release from it skips
    /// the retries recorded since, and the ones in flight then that ended while it was read.
    var attemptMark: AttemptMark {
        eventCallbackLock.withLock { AttemptMark(records: attemptRecords, railInFlight: railSendsInFlight) }
    }

    /// Callers hold `eventCallbackLock`.
    private func removeAttempts(_ removed: Set<String>) {
        guard var hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey), hashes.contains(where: removed.contains) else { return }
        hashes.removeAll { removed.contains($0) }
        railAttemptsStore.set(hashes, forKey: Self.railAttemptsKey)
        railAttemptsStore.set(attemptExpiries().filter { !removed.contains($0.key) }, forKey: Self.railAttemptExpiriesKey)
        removed.forEach { attemptRecordedAt[$0] = nil }
    }

    /// The hashes recorded after `attemptRecords` read `records`. Callers hold `eventCallbackLock`.
    private func attemptsRecorded(since records: Int) -> Set<String> {
        Set(attemptRecordedAt.filter { $0.value > records }.keys)
    }

    /// The hashes that may still be pending since `mark`: in flight now or then, or recorded after it.
    /// Callers hold `eventCallbackLock`.
    private func attemptsLive(since mark: AttemptMark) -> Set<String> {
        railSendsInFlight.union(mark.railInFlight).union(attemptsRecorded(since: mark.records))
    }

    private func hasRailAttempt(paymentHash: String) -> Bool {
        eventCallbackLock.withLock {
            railAttemptsStore.stringArray(forKey: Self.railAttemptsKey)?.contains(paymentHash.lowercased()) ?? false
        }
    }

    /// Called when the rail's wallet is wiped, as its payments and invoices go with it.
    func forgetRailAttempts() {
        eventCallbackLock.withLock {
            railAttemptsStore.removeObject(forKey: Self.uncertainRailSendsKey)
            railAttemptsStore.removeObject(forKey: Self.railAttemptsKey)
            railAttemptsStore.removeObject(forKey: Self.railAttemptExpiriesKey)
            attemptRecordedAt = [:]
            railFailureCreatedAt = [:]
        }
        ownInvoices.clear()
    }

    /// Called when the node's wallet is wiped, as its payments go with it.
    func forgetNodeSends() {
        railAttemptsStore.removeObject(forKey: StoredLightningPayments.nodeSendsKey)
        railAttemptsStore.removeObject(forKey: StoredLightningPayments.nodeSendsKey + "Expiries")
    }

    /// Trims the rail's settled hashes, so a payment that may still be pending, a send in flight when the listing was
    /// read (`mark`) or since, or one recorded after it keeps holding its invoice. Returns those live hashes.
    private func keepRailAttempts(from payments: [ChannelFreeRailPayment], since mark: AttemptMark) -> Set<String> {
        let outbound = payments.filter { $0.direction == .outbound }
        let hashes = { (status: LightningPaymentStatus) in Set(outbound.filter { $0.status == status }.map { $0.paymentHash.lowercased() }) }
        return eventCallbackLock.withLock {
            // A send Spark hasn't settled keeps its record and expiry, whatever its earlier attempts show.
            let live = hashes(.pending).union(attemptsLive(since: mark))
                .union(uncertainRailSendFailedAt().keys)
            let paid = hashes(.succeeded).subtracting(live)
            let listed = Set(outbound.map { $0.paymentHash.lowercased() })
            trimSettledAttempts(
                paid: paid, failed: hashes(.failed).subtracting(paid).subtracting(live), listed: listed, live: live
            )
            return live
        }
    }

    /// An invoice must never be paid twice. One the app's stored payments or Spark's list show paid returns its hash. One
    /// that may have gone out refuses the payment as a duplicate: a send of the node while the invoice is valid, or one of Spark
    /// by its list, or by its record while it can't list. A stored pending row counts only when Spark doesn't know the
    /// payment, as Spark's own checks decide its sends. A failed or unknown one lets the payment go.
    /// After a restore, a still-valid invoice created (`invoiceCreatedAt`) before it that Spark's list doesn't show
    /// pending or paid is refused unless Spark's operators show no live or paid send of it
    /// (`refuseUnverifiedRestoredInvoice`).
    private func settledEarlierAttempt(
        paymentHash: String?,
        bolt11: String,
        sats: UInt64?,
        invoiceCreatedAt: UInt64?,
        invoiceExpiresAt: Int?
    ) async throws -> String? {
        guard let paymentHash else { return nil }
        let stored = await storedPayments.sendCheck(
            paymentHash: paymentHash, expiresAt: invoiceExpiresAt, now: Int(now().timeIntervalSince1970)
        )
        if case .paid = stored {
            Logger.info("Skipped paying '\(paymentHash)', its stored payment is paid", context: "LightningService")
            return paymentHash
        }
        let mark = attemptMark
        let payments = await readableRailPayments()
        let live = payments.map { keepRailAttempts(from: $0, since: mark) } ?? []
        let payment = payments.flatMap { ChannelFreeRailPayment.latestOutboundAttempt($0, paymentHash: paymentHash) }
        if payment?.status == .succeeded {
            Logger.info("Skipped paying '\(paymentHash)', an earlier attempt already paid it", context: "LightningService")
            // Only a settled row ends the unknown send: a pending one may be the synthetic row it is listed as.
            endRailSendUncertainty(paymentHash: paymentHash)
            return paymentHash
        }
        if case .pending = stored {
            Logger.warn("Refused paying '\(paymentHash)', the node may have sent it", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: paymentHash)
        }
        guard payments != nil else {
            if hasRailAttempt(paymentHash: paymentHash) || isRailSendInFlight(paymentHash: paymentHash) || stored.isPendingRow {
                Logger.warn("Refused paying '\(paymentHash)', Spark can't list the earlier attempt now", context: "LightningService")
                throw Self.pendingDuplicate(paymentHash: paymentHash)
            }
            let restoredSends = try await refuseUnverifiedRestoredInvoice(
                paymentHash: paymentHash, bolt11: bolt11, sats: sats,
                invoiceCreatedAt: invoiceCreatedAt, invoiceExpiresAt: invoiceExpiresAt
            )
            // A Spark send's start must come after every failure Spark dated for the invoice, which only its list
            // shows after a relaunch, so it doesn't go out unlisted, unless Spark's operators show no send of it.
            guard restoredSends == .noSend else {
                Logger.warn("Refused paying '\(paymentHash)' over Spark, Spark can't list its payments now", context: "LightningService")
                throw restoredSends == .allFailed
                    ? ChannelFreeRailSendRefused.restoredInvoiceUnverified()
                    : ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"))
            }
            return nil
        }
        // A send in doubt under its derived key goes out again under that key, which can't pay twice: the operators
        // return the transfer it committed, if any.
        if isKeyedRailSendInDoubt(paymentHash: paymentHash) {
            Logger.info("Retrying '\(paymentHash)' over Spark under its earlier key", context: "LightningService")
            return nil
        }
        var isPending = payment?.status == .pending || live.contains(paymentHash.lowercased())
            || isRailSendInFlight(paymentHash: paymentHash) || payment == nil && stored.isPendingRow
        if !isPending, await !railSyncedSinceUncertainSend(paymentHash: paymentHash) {
            Logger.info("Held '\(paymentHash)' until Spark syncs after its unknown send", context: "LightningService")
            isPending = true
        }
        if isPending {
            Logger.info("Refused paying '\(paymentHash)', an earlier attempt is still pending", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: paymentHash)
        }
        // A retry recorded while Spark synced keeps its attempt.
        releaseRailAttempt(paymentHash: paymentHash, since: mark)
        try await refuseUnverifiedRestoredInvoice(
            paymentHash: paymentHash, bolt11: bolt11, sats: sats,
            invoiceCreatedAt: invoiceCreatedAt, invoiceExpiresAt: invoiceExpiresAt
        )
        return nil
    }

    /// After a restore, refuses a still-valid invoice created before it, as Spark's list can lack a send it made then,
    /// unless Spark's operators show no live or paid Lightning send of it and it can't have been paid by a direct Spark
    /// transfer, which they can't see. A send they show sent or pending, or no answer, refuses it until it expires. A
    /// failed one counts as unsent, as they show it failed only once every attempt at the hash was returned. Returns
    /// what they show of a pre-restore invoice's sends, nil for any other invoice.
    @discardableResult
    private func refuseUnverifiedRestoredInvoice(
        paymentHash: String,
        bolt11: String,
        sats: UInt64?,
        invoiceCreatedAt: UInt64?,
        invoiceExpiresAt: Int?
    ) async throws -> RestoredInvoiceSends? {
        guard let restoredAt = sparkRestoredAt, Self.holdsRestoredInvoice(
            restoredAt: restoredAt,
            invoiceCreatedAt: invoiceCreatedAt,
            invoiceExpiresAt: invoiceExpiresAt,
            now: Int(now().timeIntervalSince1970)
        ) else { return nil }
        let rail = channelFreeRail ?? channelFreePaymentHistory
        let sparkRuns = rail != nil ? true : await channelFreeRailSupported()
        guard sparkRuns else { return nil }
        do {
            guard let rail else { throw ChannelFreeRailUnavailable() }
            let status = try await rail.lightningSendStatus(bolt11: bolt11)
            if let status, status != .failed {
                Logger.warn("Refused paying '\(paymentHash)', a pre-restore invoice Spark shows as '\(status)'", context: "LightningService")
                throw ChannelFreeRailSendRefused.restoredInvoiceUnverified()
            }
            if try await rail.mayPayBySparkTransfer(bolt11: bolt11, sats: sats) {
                Logger.warn("Refused paying '\(paymentHash)', a pre-restore invoice Spark may have paid by transfer", context: "LightningService")
                throw ChannelFreeRailSendRefused.restoredInvoiceUnverified()
            }
            Logger.info("Found no live or paid Spark operator send of pre-restore invoice '\(paymentHash)'", context: "LightningService")
            return status == nil ? .noSend : .allFailed
        } catch let refusal as ChannelFreeRailSendRefused {
            throw refusal
        } catch {
            Logger.warn(
                "Refused paying '\(paymentHash)', Spark couldn't show its sends of a pre-restore invoice: \(error)",
                context: "LightningService"
            )
            throw ChannelFreeRailSendRefused.restoredInvoiceUnverified()
        }
    }

    /// What Spark's operators show of a pre-restore invoice's sends that leaves it payable.
    enum RestoredInvoiceSends {
        /// No send of it.
        case noSend
        /// Sends that all failed.
        case allFailed
    }

    /// An unknown time counts as before the restore and never expiring.
    static func holdsRestoredInvoice(restoredAt: Int, invoiceCreatedAt: UInt64?, invoiceExpiresAt: Int?, now: Int) -> Bool {
        Int(clamping: invoiceCreatedAt ?? 0) < restoredAt && invoiceExpiresAt.map { now < $0 } ?? true
    }

    /// Whether a send of `paymentHash` this build made under a derived key is in doubt and none is in flight, so a send
    /// over Spark may go out again under that key.
    private func isKeyedRailSendInDoubt(paymentHash: String) -> Bool {
        guard !isRailSendInFlight(paymentHash: paymentHash),
              channelFreeRail?.hasKeyedSend(paymentHash: paymentHash) == true
        else { return false }
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock { uncertainRailSendFailedAt()[hash] != nil }
    }

    /// Nil while the rail's payments can't be read: listing them failed, or the rail runs here but isn't connected.
    private func readableRailPayments() async -> [ChannelFreeRailPayment]? {
        try? await channelFreeRailPayments()
    }

    /// Callers hold `eventCallbackLock`.
    private func uncertainRailSendFailedAt() -> [String: Int] {
        railAttemptsStore.dictionary(forKey: Self.uncertainRailSendsKey) as? [String: Int] ?? [:]
    }

    /// A rail send about to be submitted, or that failed after it was, until Spark settles its attempt or a sync after its
    /// invoice's expiry settles it. The expiry is the one kept beside the hash, and the time the one it was submitted at,
    /// which a later failure of its call leaves as it is. That time is past the clock margin after any failed attempt
    /// Spark dated for the hash so far, so that failure reads as an earlier attempt's, also after a relaunch.
    private func markRailSendUncertain(paymentHash: String, since mark: AttemptMark) {
        let hash = paymentHash.lowercased()
        let now = Int64(max(0, now().timeIntervalSince1970))
        eventCallbackLock.withLock {
            guard attemptsRecorded(since: mark.records).contains(hash) else { return }
            var uncertain = uncertainRailSendFailedAt()
            guard uncertain[hash] == nil else { return }
            let afterKnownFailure = railFailureCreatedAt[hash].map { Int64(clamping: $0) + Self.railClockSkewSeconds + 1 } ?? 0
            uncertain[hash] = Int(clamping: max(now, afterKnownFailure))
            railAttemptsStore.set(uncertain, forKey: Self.uncertainRailSendsKey)
        }
    }

    /// How far before a send's start, by this device's clock, Spark may date the send's own attempt.
    static let railClockSkewSeconds: Int64 = 10

    /// Whether a Spark attempt of `paymentHash` created at `createdAt`, in seconds since 1970, came before the send of it
    /// Spark hasn't settled yet: Spark dates an attempt at its start, and a retry starts only once the attempts before it
    /// failed. Its failure settles nothing of that send, so it is ignored.
    func isEarlierRailAttempt(paymentHash: String, createdAt: UInt64?) -> Bool {
        guard let createdAt else { return false }
        return eventCallbackLock.withLock {
            uncertainRailSendFailedAt()[paymentHash.lowercased()].map { !Self.isOwnRailAttempt(createdAt: createdAt, startedAt: $0) } ?? false
        }
    }

    /// Whether Spark dated an attempt at or after a send's start, less the clock margin: that send's own.
    private static func isOwnRailAttempt(createdAt: UInt64, startedAt: Int) -> Bool {
        Int64(clamping: createdAt) >= Int64(startedAt) - railClockSkewSeconds
    }

    private static func listsResult(_ payments: [ChannelFreeRailPayment], paymentHash: String, startedAt: Int?) -> Bool {
        payments.contains { payment in
            guard payment.direction == .outbound, payment.paymentHash.lowercased() == paymentHash.lowercased() else { return false }
            if payment.status == .succeeded {
                return true
            }
            guard payment.status == .failed, let startedAt else { return false }
            return isOwnRailAttempt(createdAt: payment.timestamp, startedAt: startedAt)
        }
    }

    /// The held rail sends and when each started, read before a listing so it settles only those.
    var railSendHolds: [String: Int] {
        eventCallbackLock.withLock { uncertainRailSendFailedAt() }
    }

    /// Ends the sends Spark lists a settled attempt of: a success, or a failure of the send's own attempt. Only the holds
    /// in `heldBefore`, read before the listing, as one taken since started after Spark's list was read.
    func settleListedRailSends(_ payments: [ChannelFreeRailPayment], heldBefore: [String: Int]) {
        let settled = eventCallbackLock.withLock {
            for payment in payments where payment.direction == .outbound && payment.status == .failed {
                noteRailFailure(paymentHash: payment.paymentHash, createdAt: payment.timestamp)
            }
            let uncertain = uncertainRailSendFailedAt()
            return payments.reduce(into: [String: Int]()) { settled, payment in
                let hash = payment.paymentHash.lowercased()
                guard payment.direction == .outbound, payment.status != .pending, let startedAt = uncertain[hash],
                      heldBefore[hash] == startedAt,
                      payment.status == .succeeded || Self.isOwnRailAttempt(createdAt: payment.timestamp, startedAt: startedAt)
                else { return }
                settled[hash] = startedAt
            }
        }
        for (hash, startedAt) in settled {
            endRailSendUncertainty(paymentHash: hash, startedAt: startedAt)
        }
    }

    /// Rail sends whose outcome stayed unknown, listed as pending until a sync after them reaches the rail: Spark may
    /// still finish one, while its own list shows only an earlier attempt, or nothing.
    private func unsettledUncertainRailSends() async -> [ChannelFreeRailPayment] {
        let hashes = eventCallbackLock.withLock { Array(uncertainRailSendFailedAt().keys) }
        var pending: [ChannelFreeRailPayment] = []
        for hash in hashes {
            if await !railSyncedSinceUncertainSend(paymentHash: hash) {
                pending.append(ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .pending, preimage: nil))
            }
        }
        return pending
    }

    /// Spark's kept sends whose invoice is unexpired. A sync can still resume one Spark committed but lists no row for,
    /// also after a relaunch, so it is pending until its invoice expires, the rule `railSyncedSinceUncertainSend` holds.
    private func unexpiredRailAttempts() -> Set<String> {
        let seconds = Int(now().timeIntervalSince1970)
        return eventCallbackLock.withLock {
            let expiries = attemptExpiries()
            let hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
            return Set(hashes.filter { hash in expiries[hash].map { $0 > seconds } ?? false })
        }
    }

    private func endRailSendUncertainty(paymentHash: String) {
        endRailSendUncertainty(paymentHash: paymentHash) { _ in true }
    }

    /// Ends the send held since `startedAt` only: once it ended, a retry may hold the invoice again, and that retry stays
    /// held.
    @discardableResult
    private func endRailSendUncertainty(paymentHash: String, startedAt: Int) -> Bool {
        endRailSendUncertainty(paymentHash: paymentHash) { $0 == startedAt }
    }

    /// Returns whether it ended a hold.
    @discardableResult
    private func endRailSendUncertainty(paymentHash: String, where isEnded: (Int) -> Bool) -> Bool {
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock {
            var uncertain = uncertainRailSendFailedAt()
            guard let startedAt = uncertain[hash], isEnded(startedAt) else { return false }
            uncertain.removeValue(forKey: hash)
            railAttemptsStore.set(uncertain, forKey: Self.uncertainRailSendsKey)
            return true
        }
    }

    /// Callers hold `eventCallbackLock`.
    private func noteRailFailure(paymentHash: String, createdAt: UInt64) {
        let hash = paymentHash.lowercased()
        railFailureCreatedAt[hash] = max(railFailureCreatedAt[hash] ?? 0, createdAt)
    }

    /// Whether a Spark failure, of an attempt created at `createdAt`, is the failure of the invoice's send, ending its hold
    /// if it has one, in one step, so a retry that holds the invoice meanwhile is judged by its own hold. Not when Spark
    /// dated it before the send Spark hasn't settled yet, or while a send in Spark's send call wasn't submitted yet, as
    /// nothing of it reached Spark: an earlier attempt's, while that send may still pay.
    private func endRailSendByFailure(paymentHash: String, createdAt: UInt64?) -> Bool {
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock {
            if let createdAt {
                noteRailFailure(paymentHash: hash, createdAt: createdAt)
            }
            var uncertain = uncertainRailSendFailedAt()
            guard let startedAt = uncertain[hash] else { return !railSendsInFlight.contains(hash) }
            if let createdAt, !Self.isOwnRailAttempt(createdAt: createdAt, startedAt: startedAt) {
                return false
            }
            uncertain.removeValue(forKey: hash)
            railAttemptsStore.set(uncertain, forKey: Self.uncertainRailSendsKey)
            return true
        }
    }

    /// True unless the hash's last rail send failed after it was submitted and may still go out: its invoice hasn't
    /// expired, or no sync has reached the rail since it did.
    private func railSyncedSinceUncertainSend(paymentHash: String) async -> Bool {
        let hash = paymentHash.lowercased()
        let uncertain = eventCallbackLock.withLock {
            uncertainRailSendFailedAt()[hash].map { (startedAt: $0, expiresAt: attemptExpiries()[hash]) }
        }
        guard let uncertain else { return true }
        // Spark keeps a send it committed but didn't finish in a cache no call exposes, and a sync that reached Spark
        // can still fail to resume it, so only an expired invoice shows a missing send will never go out.
        guard let expiresAt = uncertain.expiresAt, Int(now().timeIntervalSince1970) >= expiresAt else { return false }
        // During an exit Spark no longer sends but still syncs its history, which settles the send the same way.
        guard let rail = channelFreeRail ?? channelFreePaymentHistory, await rail.hasSynced(after: UInt64(max(uncertain.startedAt, expiresAt))) else {
            return false
        }
        // A retry under the send's key, in flight or started since, settles it by its own outcome, or leaves the hold to
        // a later sync.
        let starts = eventCallbackLock.withLock { railSendsInFlight.contains(hash) ? nil : railSendStarts[hash] ?? 0 }
        guard let starts else { return false }
        // Its Activity row is written first, so a stop in between finds the send held and writes it again.
        var status = LightningPaymentStatus.failed
        if let record = railSendExpired {
            guard let recorded = await record(hash) else { return false }
            status = recorded
        }
        let didEnd = endRailSendUncertainty(paymentHash: hash) {
            $0 == uncertain.startedAt && !railSendsInFlight.contains(hash) && railSendStarts[hash] ?? 0 == starts
        }
        // Reported as failed, so a send screen left on Pending resolves; a retry in flight reports its own outcome, and
        // a send Spark lists paid or pending reports by Spark's own event.
        if didEnd, status == .failed, !isRailSendInFlight(paymentHash: hash) {
            deliverChannelFreeRailEvent(.failed(paymentId: hash, paymentHash: hash, reason: nil))
        }
        // A hold kept for a retry, or a retry's own, still holds the invoice.
        return didEnd || eventCallbackLock.withLock { uncertainRailSendFailedAt()[hash] == nil }
    }

    /// Ends the sends Spark never settled whose invoice expired since, once a sync after the grace reached Spark.
    func endExpiredRailSendUncertainties() async {
        let hashes = eventCallbackLock.withLock { Array(uncertainRailSendFailedAt().keys) }
        for hash in hashes {
            _ = await railSyncedSinceUncertainSend(paymentHash: hash)
        }
    }

    /// A retry of a send still in doubt that never went out leaves that send pending, not failed, as it may have paid:
    /// a failure would release its Paykit proof, allowance and QuickPay charge.
    private func throwPendingIfInDoubt(paymentHash: String?) throws {
        guard let paymentHash, eventCallbackLock.withLock({ uncertainRailSendFailedAt()[paymentHash.lowercased()] != nil }) else { return }
        throw Self.pendingDuplicate(paymentHash: paymentHash)
    }

    private static func pendingDuplicate(paymentHash: String?) -> DuplicateLightningPayment {
        DuplicateLightningPayment(paymentHash: paymentHash)
    }

    func beginRailSend(paymentHash: String?) -> Bool {
        guard let paymentHash else { return true }
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock {
            guard railSendsInFlight.insert(hash).inserted else { return false }
            railSendStarts[hash, default: 0] += 1
            return true
        }
    }

    /// The last check before a send leaves, as Spark doesn't refuse a repeat: of two sends of one invoice only the first
    /// recorded since `mark` goes out.
    func admitSend(paymentHash: String?, since mark: AttemptMark) throws {
        guard let hash = paymentHash?.lowercased() else { return }
        try eventCallbackLock.withLock {
            guard attemptsRecorded(since: mark.records).contains(hash) else { return }
            Logger.warn("Refused paying '\(hash)', Spark sent it meanwhile", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: hash)
        }
    }

    /// The outcome of the Spark send of `paymentHash` recorded since `mark` that refused this one at admission: its hash
    /// once Spark lists it paid, the failure once it lists it failed with no send of the invoice live before or after
    /// the listing is read and none recorded while it is, otherwise nil, as it may still pay.
    func settledRecordedRailSend(paymentHash: String, since mark: AttemptMark) async throws -> String? {
        let hash = paymentHash.lowercased()
        // Read before the liveness check, so a send recorded right after that check still counts as recorded meanwhile.
        let listingMark = attemptMark
        let wasLive = isRailSendInFlight(paymentHash: hash)
        guard let payments = await readableRailPayments(),
              let send = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: hash)
        else { return nil }
        let isLive = wasLive || isRailSendInFlight(paymentHash: hash) || eventCallbackLock.withLock {
            attemptsRecorded(since: listingMark.records).contains(hash)
        }
        switch send.status {
        case .succeeded:
            Logger.info("Settled the refused Spark send '\(hash)' as paid", context: "LightningService")
            return paymentHash
        case .failed where !isLive:
            Logger.info("Settled the refused Spark send '\(hash)' as failed", context: "LightningService")
            throw ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"))
        default:
            return nil
        }
    }

    func endRailSend(paymentHash: String?) {
        guard let paymentHash else { return }
        _ = eventCallbackLock.withLock { railSendsInFlight.remove(paymentHash.lowercased()) }
    }

    private func isRailSendInFlight(paymentHash: String) -> Bool {
        eventCallbackLock.withLock { railSendsInFlight.contains(paymentHash.lowercased()) }
    }
}

// MARK: Address types

extension LightningService {
    /// Reads selected and monitored address types from UserDefaults and keeps native SegWit enabled
    /// so delayed Blocktank refund payments remain detectable.
    static func addressTypeStateFromUserDefaults(_ defaults: UserDefaults = .standard)
        -> (selectedType: AddressType, monitoredTypes: [AddressType])
    {
        let selectedType = AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
        let monitoredString = defaults.string(forKey: "addressTypesToMonitor") ?? "nativeSegwit"
        var monitoredTypes = AddressType.parseCommaSeparated(monitoredString)
        if !monitoredTypes.contains(.nativeSegwit) {
            monitoredTypes.append(.nativeSegwit)
            defaults.set(monitoredTypes.map(\.stringValue).joined(separator: ","), forKey: "addressTypesToMonitor")
        }
        return (selectedType, monitoredTypes)
    }
}

// MARK: Events

extension LightningService {
    /// Sets the callback rail events are delivered to, and delivers those that arrived before it.
    func setEventCallback(_ onEvent: @escaping @MainActor (PaymentEvent) -> Void) {
        let pending = eventCallbackLock.withLock {
            storedEventCallback = onEvent
            defer { pendingChannelFreeRailEvents = [] }
            return pendingChannelFreeRailEvents
        }
        Self.deliverOnMainActor(pending, to: onEvent)
    }

    /// The event callback runs on the main actor; rail events from elsewhere hop there, in order.
    private static func deliverOnMainActor(_ events: [PaymentEvent], to callback: @escaping @MainActor (PaymentEvent) -> Void) {
        guard !events.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { events.forEach { callback($0) } }
        } else {
            Task { @MainActor in events.forEach { callback($0) } }
        }
    }

    /// Drops the event callback and the rail events waiting for it.
    func clearEventCallback() {
        eventCallbackLock.withLock {
            storedEventCallback = nil
            pendingChannelFreeRailEvents = []
        }
    }

    /// Spark can start before the event callback is set, so its events wait for it rather than being lost.
    /// `paymentCreatedAt` is when Spark created the payment the event is about, in seconds since 1970.
    func emitChannelFreeRailEvent(_ event: PaymentEvent, paymentCreatedAt: UInt64? = nil) {
        switch event {
        case let .failed(_, paymentHash?, _):
            // An attempt before the send Spark hasn't settled yet ended: that send may still pay, so nothing changes.
            // Otherwise the event settles a send whose outcome was unknown, so retries of its invoice are no longer held.
            guard endRailSendByFailure(paymentHash: paymentHash, createdAt: paymentCreatedAt) else {
                Logger.info("Ignored a Spark failure of an attempt before an unsettled send: \(event)", context: "LightningService")
                return
            }
            // The failure of the send itself, which may arrive while its send call is still returning.
            releaseRailAttempt(paymentHash: paymentHash, unlessInFlight: false)
        case let .successful(_, paymentHash, _, _):
            endRailSendUncertainty(paymentHash: paymentHash)
        default:
            break
        }
        let callback = eventCallbackLock.withLock {
            if storedEventCallback == nil {
                pendingChannelFreeRailEvents.append(event)
            }
            return storedEventCallback
        }
        if let callback {
            Self.deliverOnMainActor([event], to: callback)
        }
    }

    /// Passes `event` to the app without settling any hold, as for a send whose hold already ended.
    private func deliverChannelFreeRailEvent(_ event: PaymentEvent) {
        let callback = eventCallbackLock.withLock {
            if storedEventCallback == nil {
                pendingChannelFreeRailEvents.append(event)
            }
            return storedEventCallback
        }
        if let callback {
            Self.deliverOnMainActor([event], to: callback)
        }
    }

    /// The rail's Lightning payments, none where the rail doesn't run; throws when the rail could not list them, runs
    /// here but isn't connected, or no sync has reached it yet, so a payment it may hold is never read as one it never
    /// made.
    func channelFreeRailPayments() async throws -> [ChannelFreeRailPayment] {
        // During an emergency exit Spark is off the rail but still lists the payments it made.
        if let rail = channelFreeRail ?? channelFreePaymentHistory {
            // A restored wallet fills its list on its first sync, so before a sync reaches Spark a missing send proves
            // nothing.
            guard await rail.hasSynced(after: nil) else { throw ChannelFreeRailUnavailable() }
            // Read before the listing, so a sync that ends while it is read can't settle a send the listing predates,
            // and a hold taken meanwhile reads as taken during the read.
            let mark = attemptMark
            let heldBefore = railSendHolds
            let unsettledBefore = await unsettledUncertainRailSends()
            let kept = unexpiredRailAttempts()
            let payments = try await rail.lightningPayments()
            // A send Spark lists a settled attempt of is no longer held; the others read pending until then.
            settleListedRailSends(payments, heldBefore: heldBefore)
            let holdsAfter = eventCallbackLock.withLock { uncertainRailSendFailedAt() }
            let stillUnsettled = Set(holdsAfter.keys)
            // A hold that ended during the read without its result in the list (a success Spark lists later) stays
            // pending, so it never reads as an earlier attempt's failure.
            let unsettled = unsettledBefore.filter {
                stillUnsettled.contains($0.paymentHash)
                    || !Self.listsResult(payments, paymentHash: $0.paymentHash, startedAt: heldBefore[$0.paymentHash])
            }
            // A retry in flight during the read, or that took a hold or recorded its attempt meanwhile, is one this list
            // predates, so it reads pending until a later list shows its result, also when it already ended.
            let unsettledHashes = Set(unsettled.map { $0.paymentHash.lowercased() })
            let recordedDuringRead = eventCallbackLock.withLock { attemptsLive(since: mark) }
            let paidHashes = Set(payments.filter { $0.direction == .outbound && $0.status == .succeeded }.map { $0.paymentHash.lowercased() })
            let heldDuringRead = Set(holdsAfter.filter { heldBefore[$0.key] != $0.value }.keys)
                .union(recordedDuringRead.subtracting(paidHashes))
                .subtracting(unsettledHashes).sorted()
                .map { ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .pending, preimage: nil) }
            if let since = sparkHistoryUnseededSince, await rail.hasSynced(after: UInt64(clamping: since)) {
                // Kept, so after a relaunch the sends Spark listed hold their invoices until Spark syncs again.
                let seeded = payments.filter { $0.direction == .outbound && $0.status != .failed }.map { $0.paymentHash.lowercased() }
                eventCallbackLock.withLock {
                    let hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
                    let added = Array(Set(seeded).subtracting(hashes)).sorted()
                    railAttemptsStore.set(added + hashes, forKey: Self.railAttemptsKey)
                }
                clearSparkHistoryUnseeded()
            }
            let listed = Set((payments + unsettled + heldDuringRead).filter { $0.direction == .outbound }.map { $0.paymentHash.lowercased() })
            let unlisted = kept.subtracting(listed).sorted()
                .map { ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .pending, preimage: nil) }
            return payments + unsettled + heldDuringRead + unlisted
        }
        if await channelFreeRailSupported() {
            throw ChannelFreeRailUnavailable()
        }
        return []
    }
}

// MARK: Fees

extension LightningService {
    func estimateRoutingFees(bolt11: String, amountSats: UInt64? = nil) async throws -> UInt64 {
        guard let rail = channelFreeRail, await rail.isReady else { throw ChannelFreeRailUnavailable() }
        return try await rail.estimateRoutingFees(bolt11: bolt11, amountSats: amountSats)
    }
}

// The attempts recorded and the sends in flight on each rail when a listing was about to be read.

struct AttemptMark {
    let records: Int
    let railInFlight: Set<String>
}
