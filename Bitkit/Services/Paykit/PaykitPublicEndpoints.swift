import BitkitCore
import Foundation
import LDKNode
import Paykit

/// The wallet calls public endpoints need (Paykit host guide, "Publish a public endpoint").
protocol PaykitPublicEndpointsWallet: Sendable {
    func identity() async throws -> Data
    func appId() async throws -> Data
    func ownPublicEndpoints() async throws -> [PublicEndpoint]
    func setPublicEndpoints(endpoints: [PublicEndpoint], expiresAtMs: UInt64?) async throws -> PublicationState
    /// Sets none, also on a wallet that is open for that alone and never read the feed.
    func withdrawPublicEndpoints() async throws -> PublicationState
    func removePublicEndpoint(identifier: String) async throws -> PublicationState
    func notices() async throws -> [WalletNotice]
    func acknowledgeNotice(id: String) async throws
    func catchUp() async throws -> PaykitFeedReadEnd
}

extension NativeWallet: PaykitPublicEndpointsWallet {
    func withdrawPublicEndpoints() async throws -> PublicationState {
        try await PaykitAutomaticPayments.shared.editingRecord(of: self) {
            try await setPublicEndpoints(endpoints: [], expiresAtMs: nil)
        }
    }
}

/// The wallet's public Paykit endpoints, signed into its app record (`publishesRecord`): an amountless invoice, a
/// reserved on-chain address and, with USDT on, the USDT address, as 3.2.0 published them. They follow the Paykit UI:
/// with it off they are withdrawn. The invoice rotates once paid, after channel changes and before it expires; the address
/// once used. Paykit v0.1's endpoint files are removed at launch for the identity this device held before the update
/// (`PaykitV01Endpoints.removeOnce`).
actor PaykitPublicEndpoints {
    static let shared = PaykitPublicEndpoints()

    static let invoiceKey = "paykitPublicInvoice"
    static let invoiceExpirySecs: UInt32 = 86400
    /// An invoice with less left is replaced, so a payer never reads one about to expire.
    static let invoiceRefreshBufferSecs: UInt64 = 30 * 60
    private static let withdrawalPause: Duration = .milliseconds(500)

    struct StoredInvoice: Codable, Equatable {
        let bolt11: String
        let paymentHash: String
        let expiresAt: UInt64
        /// Made on the channel-free rail; nil for an invoice kept before this was recorded.
        var isRail: Bool?
        /// The short channel ids its route hints name; nil for an invoice kept before these were recorded.
        var hintChannels: [UInt64]? = nil
        /// The pubky it was published for.
        var identity: String? = nil
    }

    struct Sources: Sendable {
        var isPublishing: @Sendable () -> Bool
        var includesUsdt: @Sendable () -> Bool
        /// A new amountless invoice for the endpoint, nil when the wallet can't take one.
        var invoice: @Sendable () async throws -> StoredInvoice?
        /// Whether this wallet received a payment to the hash, on either Lightning rail. One paid while the app was closed
        /// never raised `paymentReceived`, so the kept invoice is checked before each reuse; a failed read throws.
        var isInvoicePaid: @Sendable (_ paymentHash: String) async throws -> Bool = { _ in false }
        var address: @Sendable (_ identity: String, _ isCurrent: @escaping @Sendable () -> Bool) async throws -> String
        var usdtAddress: @Sendable () async throws -> String
        var now: @Sendable () -> UInt64
        var publicKey: @Sendable (Data) throws -> String = { try pubkyPublicKeyFromBytes(bytes: $0) }

        static let live = Sources(
            isPublishing: { PaykitPublicEndpoints.isPublishing() },
            includesUsdt: { Env.isUsdtEnabled && UsdtPreference.isEnabled() },
            invoice: { try await PaykitPublicEndpoints.newInvoice() },
            isInvoicePaid: { try await PaykitLivePaymentRails.shared.receivedLightning(paymentHash: $0, msats: 0) != nil },
            address: { try await ReceiveAddressReservationStore.shared.publicAddress(for: $0, isCurrent: $1) },
            usdtAddress: { try await PaykitUsdtLiveRail.shared.ownAddress() },
            now: { UInt64(Date().timeIntervalSince1970) }
        )
    }

    /// A pubky without a profile publishes nothing: its owner hasn't saved one yet, or deleted it. Nor does one that is still
    /// signing in through Pubky Ring, until its profile is found.
    static func isPublishing(isEnabled: Bool = PaykitFeatureFlags.isUIEnabled) -> Bool {
        isEnabled && !PubkyProfileManager.isAwaitingProfile
    }

    private static let context = "PaykitPublicEndpoints"

    private let sources: Sources
    private let defaults: UserDefaults
    /// Set by anything that changes what should be published; cleared once a sync published it.
    private var isStale = true
    /// Counts those changes, so a sync that one overtook leaves the set stale.
    private var changes = 0
    /// The wallet's own copy changes at once, the homeserver's only with `published`. Until then the next `receive` asks
    /// for the publication again.
    private var isPublicationOwed = false
    /// Counts dropped invoices and asked refreshes, so an invoice made across one isn't kept.
    private var invoiceDrops = 0
    /// The kept invoice is to be replaced, but stays published until its replacement exists.
    private var isInvoiceRefreshOwed = false
    private var publishedUsdt: Bool?
    private var publishedIsPublishing: Bool?
    /// Ends when the last queued step finishes, or when its caller stopped waiting for it.
    private var running: AsyncStream<Void>?
    /// What cancels each step queued or under way.
    private var queuedTasks: [Int: @Sendable () -> Void] = [:]
    /// Steps queued or running now.
    var queuedStepCount: Int {
        queuedTasks.count
    }

    private var nextTaskId = 0
    /// Each sync and withdrawal runs under the generation it started in, and stops at the first check after a later
    /// withdrawal ended it. Checked after every await, before each Paykit call and each write.
    private var generation = PaykitOpenAttempt()
    /// Set from a withdrawal until the feed of a wallet opened later resumes: the closing wallet's feed publishes nothing.
    private var isStopped = false
    /// The app record whose withdrawal the homeserver took last, while nothing was published since.
    private var takenDown: (identity: String, appId: Data)?

    init(sources: Sources = .live, defaults: UserDefaults = .standard) {
        self.sources = sources
        self.defaults = defaults
    }

    /// After each `receive` of the feed: withdraws again what a change not published before a restart withdrew, then
    /// publishes when something changed or the invoice nears its expiry.
    func afterReceive(_ wallet: PaykitPublicEndpointsWallet, in attempt: PaykitOpenAttempt? = nil) async {
        guard !isStopped, attempt?.isCurrent ?? true else { return }
        let generation = generation
        await queued { await self.withdrawUnpublishedChanges(wallet, generation: generation, attempt: attempt) }
        guard (try? Self.check(generation, attempt)) != nil else { return }
        let isInvoiceDue = storedInvoice.map { $0.expiresAt <= sources.now() + Self.invoiceRefreshBufferSecs } ?? false
        let isPublishing = sources.isPublishing()
        let isUsdtChanged = publishedUsdt != (isPublishing && sources.includesUsdt())
        guard isStale || isInvoiceDue || publishedIsPublishing != isPublishing || isUsdtChanged else { return }
        await queued { await self.syncNow(wallet, generation: generation, attempt: attempt) }
    }

    /// Something the endpoints show changed (a channel, an on-chain receive); the next sync publishes it.
    func markStale() {
        isStale = true
        changes += 1
    }

    /// An invoice is kept only while it can still be paid. A change that leaves it payable (a channel ready or usable
    /// again, the rail reattached, a refresh) calls this: the next sync publishes a new one, and the kept one stays
    /// published until that replacement exists. A change that makes it unpayable calls `forgetInvoice()`.
    func dropInvoice() {
        isInvoiceRefreshOwed = true
        invoiceDrops += 1
        markStale()
    }

    /// An invoice is kept only while it can still be paid. A change that makes it unpayable (paid, its identity gone, its
    /// rail detached, its channels closed) calls this: it is withdrawn now, even when no replacement can be made, and the
    /// next sync makes a new one. A change that leaves it payable calls `dropInvoice()`.
    func forgetInvoice() {
        defaults.removeObject(forKey: Self.invoiceKey)
        invoiceDrops += 1
        markStale()
    }

    /// Spark left the rail for an emergency exit: an invoice on it can't be paid any more, so it is withdrawn, while
    /// one on the node's channels still can be and stays as it is. One kept before its side was recorded is taken as on
    /// the rail. An invoice a sync is making now is discarded, as one made on the rail can't be paid. True when it
    /// withdrew one, so the endpoints sync now.
    @discardableResult
    func railDetached() -> Bool {
        invoiceDrops += 1
        guard let stored = storedInvoice, stored.isRail != false else { return false }
        forgetInvoice()
        return true
    }

    /// A channel closed: an invoice on the node's channels can be paid only while a channel its route hints name is still
    /// open (`openChannels` holds their short channel ids and inbound aliases). One kept before its hints were recorded is
    /// payable while any channel is open. One on the rail still can be. With `openChannels` nil the node stopped meanwhile, and
    /// its next start tells whether the invoice can be paid. True when it was withdrawn, so the endpoints sync now.
    @discardableResult
    func channelClosed(openChannels: Set<UInt64>?) -> Bool {
        if let openChannels, forgetInvoice(unlessPayableWith: openChannels) {
            return true
        }
        dropInvoice()
        return false
    }

    /// Drops an invoice whose channels are all closed, so the next sync withdraws it. True when it did.
    @discardableResult
    func forgetInvoice(unlessPayableWith openChannels: Set<UInt64>) -> Bool {
        guard let stored = storedInvoice, stored.isRail != true,
              stored.hintChannels.map({ openChannels.isDisjoint(with: $0) }) ?? openChannels.isEmpty
        else { return false }
        forgetInvoice()
        return true
    }

    /// Spark left the rail for an emergency exit, or an exit found at launch keeps it off: the published invoice is
    /// withdrawn now when it is on the rail. Safe at any time, as with no wallet open the sync only marks it stale.
    static func railDetachedForExit() {
        Task.detached {
            guard await shared.railDetached() else { return }
            await PaykitWalletService.shared.syncPublicEndpoints()
        }
    }

    /// The Lightning rail changed under the published invoice, so a new one is published now.
    static func republishInvoice() {
        Task.detached {
            await shared.dropInvoice()
            await PaykitWalletService.shared.syncPublicEndpoints()
        }
    }

    /// The channel-free rail became ready, or the node started (`LightningService.nodeStarted`, after every restart too):
    /// only a running node's channels say where the endpoint goes. The kept invoice is replaced only when it is on the
    /// other side from where the endpoint now goes, so a launch that finds the rail ready again keeps a valid invoice.
    static func railBecameReady() {
        Task.detached {
            let (goesToRail, openChannels) = await MainActor.run {
                (LightningService.shared.paykitEndpointGoesToRail(), LightningService.shared.runningNodesChannelIds())
            }
            // A channel can have closed while the app wasn't running.
            if let openChannels {
                await shared.forgetInvoice(unlessPayableWith: openChannels)
            }
            guard await shared.invoiceNeedsRail(goesToRail: goesToRail) else { return }
            await PaykitWalletService.shared.syncPublicEndpoints()
        }
    }

    /// True when the endpoints should sync now, with the kept invoice due for a replacement: none is kept, as when the
    /// first sync ran while Spark was connecting and made none; the kept one is due for replacing; or it is on the other
    /// side from where the endpoint now goes: off the rail while the rail takes it, or on the rail, issued while the node
    /// was stopped, now that the channels take it. A still-valid invoice stays published until its replacement exists, and
    /// an invoice a sync is making now, made before the rail changed, is discarded. `goesToRail` is nil while that can't be
    /// judged, which keeps a valid invoice. A side decided, whichever it is, discards an invoice a sync is making now,
    /// which may have been made on the other side.
    func invoiceNeedsRail(goesToRail: Bool?) -> Bool {
        if goesToRail != nil {
            invoiceDrops += 1
        }
        if let stored = storedInvoice, stored.expiresAt > sources.now() + Self.invoiceRefreshBufferSecs {
            guard let goesToRail, goesToRail != (stored.isRail == true) else { return false }
        }
        dropInvoice()
        return true
    }

    /// A payment to the published invoice spends it, so the next sync publishes a new one. True when it was that invoice.
    @discardableResult
    func paymentReceived(paymentHash: String) -> Bool {
        guard storedInvoice?.paymentHash.lowercased() == paymentHash.lowercased() else { return false }
        forgetInvoice()
        return true
    }

    /// Publishes the endpoints the wallet should show, or withdraws them all with the Paykit UI off. A failure leaves
    /// the sync stale for the next `receive`, also an edit refused with `record_read_owed`. Syncs run one at a time.
    func sync(_ wallet: PaykitPublicEndpointsWallet, in attempt: PaykitOpenAttempt? = nil) async {
        guard !isStopped, attempt?.isCurrent ?? true else { return }
        let generation = generation
        await queued { await self.syncNow(wallet, generation: generation, attempt: attempt) }
    }

    /// The feed of a wallet opened in `attempt` publishes again; nothing once a sign-out or wipe ended that attempt.
    func resume(_ attempt: PaykitOpenAttempt) {
        guard attempt.isCurrent else { return }
        isStopped = false
        takenDown = nil
        // The first receive checks the kept invoice, which may have been paid while the wallet was closed. A sync that
        // finds nothing changed writes nothing.
        markStale()
    }

    /// A caller that stops waiting cancels its operation, so a withdrawal past its deadline doesn't hold later syncs.
    private func queued<T: Sendable>(releasingOnCancel: Bool = false, _ operation: @escaping @Sendable () async -> T) async -> T {
        let id = nextTaskId
        nextTaskId += 1
        let previous = running
        let (end, ended) = AsyncStream<Void>.makeStream()
        let task = Task {
            // A step cancelled by a withdrawal still waits its turn, so no write of an older step lands after the
            // withdrawal's.
            if let previous {
                await Task { for await _ in previous {} }.value
            }
            defer { ended.finish() }
            return await operation()
        }
        running = end
        queuedTasks[id] = { task.cancel() }
        // A Paykit call ignores cancellation, so a cancelled step still ends before the next starts. Only a withdrawal
        // past its deadline holds nothing behind it: its generation already ended, and no write it starts after a check
        // lands.
        defer { queuedTasks[id] = nil }
        return await withTaskCancellationHandler { await task.value } onCancel: {
            task.cancel()
            if releasingOnCancel {
                ended.finish()
            }
        }
    }

    /// `attempt`: the wallet's open attempt, which a shutdown or wipe ends, so a sync for a closed wallet stops.
    private static func check(_ generation: PaykitOpenAttempt, _ attempt: PaykitOpenAttempt? = nil) throws {
        try Task.checkCancellation()
        try generation.check()
        try attempt?.check()
    }

    private func syncNow(_ wallet: PaykitPublicEndpointsWallet, generation: PaykitOpenAttempt, attempt: PaykitOpenAttempt?) async {
        let changesAtStart = changes
        do {
            try Self.check(generation, attempt)
            let key = try await sources.publicKey(wallet.identity())
            try Self.check(generation, attempt)
            let identity = PubkyPublicKeyFormat.normalized(key) ?? key
            var isPublishing: Bool
            var wanted: [PublicEndpoint]
            var own: [PublicEndpoint]
            // Only a kept invoice is published: one dropped while the rest was read is made again. So is all of it when Paykit
            // or USDT was turned on or off meanwhile.
            repeat {
                isPublishing = sources.isPublishing()
                let includesUsdt = isPublishing && sources.includesUsdt()
                if !isPublishing || storedInvoice?.identity != identity {
                    defaults.removeObject(forKey: Self.invoiceKey)
                }
                let drops = invoiceDrops
                wanted = isPublishing ? try await endpoints(
                    wallet, identity: identity, includesUsdt: includesUsdt, generation: generation, attempt: attempt
                ) : []
                try Self.check(generation, attempt)
                own = try await wallet.ownPublicEndpoints()
                try Self.check(generation, attempt)
                if invoiceDrops == drops, isPublishing == sources.isPublishing(), includesUsdt == (isPublishing && sources.includesUsdt()) {
                    break
                }
            } while true
            if isPublicationOwed || Set(wanted) != Set(own) {
                isPublicationOwed = true
                let state = try await wallet.setPublicEndpoints(endpoints: wanted, expiresAtMs: nil)
                try Self.check(generation, attempt)
                isPublicationOwed = state != .published
                Logger.info("Asked to publish \(wanted.count) public Paykit endpoints: \(state)", context: Self.context)
            }
            isStale = isPublicationOwed || changes != changesAtStart
            publishedIsPublishing = isPublishing
            publishedUsdt = wanted.contains { $0.identifier == PaykitUsdt.identifier }
        } catch {
            guard (try? Self.check(generation, attempt)) != nil else { return }
            isStale = true
            Logger.warn("Public Paykit endpoints not published: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Withdraws every public endpoint, before the wallet signs out or is wiped, and asks again until the homeserver holds
    /// that or the caller stops waiting. Publishing stops first: the withdrawal starts a new generation, so every sync
    /// queued or in flight stops at its next check, and none starts until the feed of a wallet opened later resumes.
    func withdraw(_ wallet: PaykitPublicEndpointsWallet) async {
        _ = await withdraw(wallet, endsOffline: false)
    }

    /// With `endsOffline`, as in a wipe, the first call that finds no connection to the wallet's server ends it. Answers whether more can
    /// be taken back after it: not without that connection, nor once another phone goes on with the wallet.
    func withdraw(_ wallet: PaykitPublicEndpointsWallet, endsOffline: Bool) async -> Bool {
        generation.end()
        let generation = PaykitOpenAttempt()
        self.generation = generation
        isStopped = true
        takenDown = nil
        for cancel in queuedTasks.values {
            cancel()
        }
        defaults.removeObject(forKey: Self.invoiceKey)
        markStale()
        publishedUsdt = nil
        publishedIsPublishing = nil
        return await queued(releasingOnCancel: true) { await self.withdrawNow(wallet, generation: generation, endsOffline: endsOffline) }
    }

    /// Whether the endpoints this app of `identity` published are down, so nothing is left to withdraw.
    func isTakenDown(identity: String, appId: Data) -> Bool {
        guard let takenDown else { return false }
        return takenDown.appId == appId && PubkyPublicKeyFormat.matches(takenDown.identity, identity)
    }

    /// The refusal of an edit until the feed is read to its end.
    private static let readOwed = "record_read_owed"
    /// The refusals of an edit that no other try ends, only what a later read of the feed brings.
    private static let waitsForRead: Set<String> = [readOwed, "record_renewal_refused"]

    private func withdrawNow(_ wallet: PaykitPublicEndpointsWallet, generation: PaykitOpenAttempt, endsOffline: Bool) async -> Bool {
        var hasRead = false
        while (try? Self.check(generation)) != nil {
            let version = PaykitWalletPause.shared.version
            do {
                // The empty set also when the own copy is empty already: that one only says that a withdrawal was
                // signed, and the edit may first read a newer record that offers endpoints again.
                let state = try await wallet.withdrawPublicEndpoints()
                Logger.info("Asked to withdraw the public Paykit endpoints: \(state)", context: Self.context)
                switch state {
                case .published:
                    isPublicationOwed = false
                    let record = try? await (identity: sources.publicKey(wallet.identity()), appId: wallet.appId())
                    // A withdrawal that a later one overtook says nothing about it.
                    if generation.isCurrent {
                        takenDown = record
                    }
                    return true
                // No further attempt here can help. None of these answers confirms a withdrawal on the homeserver.
                case .nothingAccepted, .notPublishing, .superseded: return true
                case .awaitingRecord, .awaitingRead, .owed, .unchecked, .other: break
                }
            } catch {
                guard (try? Self.check(generation)) != nil else { return false }
                Logger.warn("Public Paykit endpoints not withdrawn: \(PaykitWalletService.describe(error))", context: Self.context)
                // Told apart first, so the pause is noted: the endpoints are the other phone's now.
                if PaykitWalletPause.shared.isTold(by: error, at: version) || endsOffline && PaykitWalletService.lacksConnection(error) {
                    return false
                }
                // Those of an app that its signer took off the identity went with it.
                if PaykitWalletService.isRemoved(error) || Self.isFinal(error) {
                    return true
                }
                // Paykit read the feed for it and isn't at its end yet, or its signer has to renew the app first. One read of its own
                // can get to the end; else the feed of a wallet opened later makes the edit.
                if case let WalletError.RetryLater(failure) = error, Self.waitsForRead.contains(failure.code()) {
                    guard failure.code() == Self.readOwed, !hasRead else { return true }
                    do {
                        _ = try await wallet.catchUp()
                    } catch {
                        return !PaykitWalletPause.isRefusal(error) && !PaykitWalletService.lacksConnection(error)
                    }
                    hasRead = true
                    continue
                }
            }
            try? await Task.sleep(for: Self.withdrawalPause)
        }
        return false
    }

    /// Whether asking for a withdrawal again soon would get the same answer.
    private static func isFinal(_ error: Error) -> Bool {
        switch error as? WalletError {
        case .Permanent, .Recovery, .Closed, .NotJoined, .InvalidInput: true
        default: false
        }
    }

    /// Runs a read of the node or a rail, which ignores cancellation, and stops waiting for it once this sync is
    /// cancelled: a withdrawal runs after the sync and has only so long.
    private static func untilCancelled<T: Sendable>(
        _ read: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let result = await withDeadline(until: { throw CancellationError() }) { () -> Result<T, Error> in
            do {
                return try await .success(read())
            } catch {
                return .failure(error)
            }
        }
        guard let result else { throw CancellationError() }
        return try result.get()
    }

    /// Each option fails on its own, so a paid invoice or an option turned off goes down whatever the others do.
    private func endpoints(
        _ wallet: PaykitPublicEndpointsWallet, identity: String, includesUsdt: Bool, generation: PaykitOpenAttempt,
        attempt: PaykitOpenAttempt?
    ) async throws -> [PublicEndpoint] {
        let sources = sources
        var endpoints: [PublicEndpoint] = []
        if let bolt11 = try await invoice(for: identity, generation: generation, attempt: attempt) {
            endpoints.append(PublicEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: bolt11))
        }
        try Self.check(generation, attempt)
        do {
            let address = try await Self.untilCancelled {
                try await sources.address(identity) { generation.isCurrent && attempt?.isCurrent ?? true }
            }
            try Self.check(generation, attempt)
            if let identifier = PaykitBitcoin.onchainIdentifier(address: address) {
                endpoints.append(PublicEndpoint(identifier: identifier, payload: address))
            }
        } catch {
            try Self.check(generation, attempt)
            // The published address stays until it can be checked, which the next receive tries again.
            Logger.warn("Public address not checked: \(error)", context: Self.context)
            markStale()
            endpoints += try await wallet.ownPublicEndpoints().filter { PaykitBitcoin.isOnchain($0.identifier) }
            try Self.check(generation, attempt)
        }
        if includesUsdt {
            do {
                let usdtAddress = try await Self.untilCancelled { try await sources.usdtAddress() }
                try Self.check(generation, attempt)
                endpoints.append(PublicEndpoint(identifier: PaykitUsdt.identifier, payload: usdtAddress))
            } catch {
                try Self.check(generation, attempt)
                // As in 3.2.0, an unready USDT wallet doesn't hold back the Bitcoin endpoints. A published address stays until
                // it can be read again, which the next receive tries.
                Logger.warn("USDT public endpoint deferred: \(error)", context: Self.context)
                markStale()
                endpoints += try await wallet.ownPublicEndpoints().filter { $0.identifier == PaykitUsdt.identifier }
                try Self.check(generation, attempt)
            }
        }
        return endpoints
    }

    /// A still-valid, unpaid invoice stays published until a replacement exists: only a new invoice, its expiry or its
    /// payment removes it. A replacement that fails or finds none leaves it published and the set stale, so a later sync
    /// tries again.
    private func invoice(for identity: String, generation: PaykitOpenAttempt, attempt: PaykitOpenAttempt?) async throws -> String? {
        let sources = sources
        if let stored = storedInvoice, stored.expiresAt > sources.now() {
            var isPaid = false
            do {
                isPaid = try await Self.untilCancelled { try await sources.isInvoicePaid(stored.paymentHash) }
            } catch {
                // The node or the rail isn't readable yet: the invoice stays published and the next receive checks again.
                try Self.check(generation, attempt)
                markStale()
            }
            try Self.check(generation, attempt)
            if isPaid {
                defaults.removeObject(forKey: Self.invoiceKey)
            } else if !isInvoiceRefreshOwed, stored.expiresAt > sources.now() + Self.invoiceRefreshBufferSecs {
                return stored.bolt11
            }
        }
        while true {
            let dropsAtStart = invoiceDrops
            let invoice: StoredInvoice?
            do {
                invoice = try await Self.untilCancelled { try await sources.invoice() }
            } catch {
                try Self.check(generation, attempt)
                // A failure that may pass keeps the invoice published while it is valid, and the next receive tries again.
                Logger.warn("Public Lightning invoice not made: \(error)", context: Self.context)
                markStale()
                return storedInvoice.flatMap { $0.expiresAt > sources.now() ? $0.bolt11 : nil }
            }
            try Self.check(generation, attempt)
            // A channel change while it was made dropped it, so a new one carries the current route hints. Only a kept
            // invoice is published, so a payment to it is always seen.
            guard invoiceDrops == dropsAtStart else { continue }
            guard var invoice else {
                if let kept = storedInvoice, kept.expiresAt > sources.now() {
                    markStale()
                    return kept.bolt11
                }
                isInvoiceRefreshOwed = false
                defaults.removeObject(forKey: Self.invoiceKey)
                return nil
            }
            isInvoiceRefreshOwed = false
            invoice.identity = identity
            try defaults.set(JSONEncoder().encode(invoice), forKey: Self.invoiceKey)
            return invoice.bolt11
        }
    }

    /// Nil when the invoice has no route hints, which a payer needs to reach this wallet's private channels. Throws when
    /// the wallet couldn't make one.
    static func newInvoice() async throws -> StoredInvoice? {
        let bolt11 = try await LightningService.shared.receive(description: "", expirySecs: invoiceExpirySecs, isPaykitEndpoint: true)
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
        // The channel-free rail's invoice needs none; the node's private channels can't be reached without them.
        guard LightningService.shared.isRailInvoice(bolt11) || invoice.routeHints().contains(where: { !$0.isEmpty }) else {
            Logger.info("No public Lightning endpoint: the invoice has no route hints", context: context)
            return nil
        }
        return StoredInvoice(
            bolt11: bolt11, paymentHash: invoice.paymentHash(), expiresAt: invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds(),
            isRail: LightningService.shared.isRailInvoice(bolt11),
            hintChannels: invoice.routeHints().flatMap { $0 }.map(\.shortChannelId)
        )
    }

    private var storedInvoice: StoredInvoice? {
        defaults.data(forKey: Self.invoiceKey).flatMap { try? JSONDecoder().decode(StoredInvoice.self, from: $0) }
    }

    /// A change saved before a restart and never published is held aside; its withdrawals go again without asking,
    /// since the user already asked, and the offers come back with the next sync (Paykit host guide).
    private func withdrawUnpublishedChanges(
        _ wallet: PaykitPublicEndpointsWallet, generation: PaykitOpenAttempt, attempt: PaykitOpenAttempt?
    ) async {
        do {
            try Self.check(generation, attempt)
            let notices = try await wallet.notices()
            for notice in notices where notice.kind == .publicEndpointChangeNotPublished {
                for identifier in notice.endpointsWithdrawn {
                    try Self.check(generation, attempt)
                    if try await wallet.removePublicEndpoint(identifier: identifier) != .published {
                        isPublicationOwed = true
                    }
                }
                try Self.check(generation, attempt)
                try await wallet.acknowledgeNotice(id: notice.id)
                try Self.check(generation, attempt)
                markStale()
            }
        } catch {
            guard (try? Self.check(generation)) != nil else { return }
            Logger.warn("Unpublished public endpoint change not withdrawn: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }
}
