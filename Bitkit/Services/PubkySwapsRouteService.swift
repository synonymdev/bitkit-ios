import BitkitCore
import Foundation
import LDKNode
import os

/// A Paykit payment routed through a Pubky Swaps provider: the endpoint, the route once quoted, and its provider.
struct PaykitSwapRoute: Equatable {
    let endpoint: BitkitCore.PaykitEndpoint
    var quote: PubkySwapRouteQuote?
    var providerName: String?

    /// The most the quoted swap can cost, its hold invoice's routing included: the fee the user reviews and the payment
    /// keeps to.
    var reviewedFeeSats: UInt64? {
        quote.map { PubkySwapsRouteService.reviewedFeeSats(sats: $0.deliveredSat, debitSats: $0.debitSat) }
    }

    /// The route as `quote` pays it, its provider named when it is one of `contacts`.
    func quoted(_ quote: PubkySwapRouteQuote, contacts: [PubkyContact]) -> PaykitSwapRoute {
        PaykitSwapRoute(
            endpoint: endpoint, quote: quote,
            providerName: contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, quote.providerPubky) }?.displayName
        )
    }
}

/// How a swap's claim wait ended without a claim: bitkit-core failed the swap, or the wait ran out with the outcome
/// still open, when the provider may yet settle the hold invoice.
enum PubkySwapClaimError: Error {
    case failed(String)
    case timedOut(Error)
}

/// Routes a Paykit payment through a Pubky Swaps provider when no balance the wallet holds reaches the payee's on-chain
/// endpoint. bitkit-core picks the provider and checks its quote, contract and hold invoice; the wallet pays the hold
/// invoice from spending and bitkit-core claims the provider's lockup straight to the payee's address.
enum PubkySwapsRouteService {
    private static let claimFeeRateSatVb: UInt64 = 2
    private static let pollInterval: Duration = .seconds(2)
    private static let claimTimeout: TimeInterval = 10 * 60
    /// How often a broadcast claim is advanced, so bitkit-core rebroadcasts it until it confirms.
    private static let confirmationPollInterval: Duration = .seconds(30)
    /// How long a swap is advanced in the background, after its claim broadcast or claim wait, before polling stops.
    private static let confirmationTimeout: TimeInterval = 60 * 60

    static var isEnabled: Bool {
        Env.isPubkySwapsRouteEnabled
    }

    /// A contact whose only endpoints are on-chain, paid when savings cannot cover it but spending can.
    static func route(for context: ContactPaymentContext, address: String, onchainBalanceSats: UInt64,
                      lightningBalanceSats: UInt64) -> PaykitSwapRoute?
    {
        guard isEnabled, context.incomingPaymentRequest == nil, !address.isEmpty,
              context.destinations.allSatisfy({ $0.kind == .onchain }),
              onchainBalanceSats <= UInt64(Env.dustLimit), lightningBalanceSats > 0,
              let endpoint = context.destinations.first?.endpoint
        else { return nil }
        return PaykitSwapRoute(endpoint: BitkitCore.PaykitEndpoint(methodId: endpoint, value: address))
    }

    /// The fee the user reviews for a swap that delivers `sats` for a hold invoice of `debitSats`: the swap's own fee
    /// and the most the hold invoice's routing may cost, which a send's own limit allows.
    static func reviewedFeeSats(sats: UInt64, debitSats: UInt64) -> UInt64 {
        (debitSats - sats).saturatingAdd(LightningService.defaultMaxFeeSats(amountSats: debitSats))
    }

    /// Route parameters that keep the hold invoice's routing within `maxFeeSats`, what the reviewed fee leaves after
    /// the swap's own fee.
    static func routeParameters(maxFeeSats: UInt64) -> RouteParametersConfig {
        RouteParametersConfig(
            maxTotalRoutingFeeMsat: min(maxFeeSats, UInt64.max / 1000) * 1000,
            maxTotalCltvExpiryDelta: 1008,
            maxPathCount: 10,
            maxChannelSaturationPowerOfHalf: 2
        )
    }

    /// Quotes a swap by any of the user's providers, or only by `provider`.
    static func quote(
        amountSats: UInt64,
        endpoint: BitkitCore.PaykitEndpoint,
        lightningSpendableSats: UInt64,
        onchainSpendableSats: UInt64,
        contacts: [String],
        provider: String? = nil,
        serviceLegs: [ServiceRouteLeg] = []
    ) async throws -> BitkitCore.PaykitRoute {
        let candidates = provider.map { [$0] } ?? Self.candidates(contacts: contacts)
        Logger.debug("Routing Paykit payment via \(candidates.map(PubkyPublicKeyFormat.redacted))", context: "PubkySwapsRoute")
        let (mnemonic, passphrase) = try secrets()
        return try await pubkySwapsRoutePaykitPayment(
            request: PaykitRouteRequest(
                amount: .sats(amountSats),
                contactEndpoints: [endpoint],
                balances: PaykitBalance.sats(lightning: lightningSpendableSats, onchain: onchainSpendableSats, network: Env.bitkitCoreNetwork),
                serviceLegs: serviceLegs,
                providers: candidates,
                feeRateSatVb: claimFeeRateSatVb
            ),
            network: Env.bitkitCoreNetwork,
            mnemonic: mnemonic,
            bip39Passphrase: passphrase
        )
    }

    /// Rebuilds the swaps this wallet started from each provider's listing, after a restore from the seed. The listing
    /// does not carry the payee's address, so a restored swap claims to a fresh Savings address. bitkit-core checks
    /// each listed lockup against the Lightning payment this node sent for its hash. Swaps already on record keep the
    /// destination they were committed with.
    static func restoreSwaps(providers: [String], payoutAddress: () async throws -> String) async throws -> PubkySwapRestoreReport {
        let (mnemonic, passphrase) = try secrets()
        // Read first: a restore Spark isn't ready for fails here, before it takes an address.
        let payments = try await sentPayments()
        let report = try await pubkySwapsRestore(
            providers: providers,
            sentPayments: payments,
            electrumUrl: Env.electrumServerUrl,
            payoutAddress: payoutAddress(),
            feeRateSatVb: claimFeeRateSatVb,
            network: Env.bitkitCoreNetwork,
            mnemonic: mnemonic,
            bip39Passphrase: passphrase
        )
        if !report.incompleteProviders.isEmpty {
            Logger.warn(
                "Swap lists incomplete from \(report.incompleteProviders.map(PubkyPublicKeyFormat.redacted))", context: "PubkySwapsRoute"
            )
        }
        return report
    }

    /// The saved contacts, each asked for its swap offer; none when the wallet can't list them.
    static func savedContacts() async -> [String] {
        await (try? PaykitWalletContacts.shared.contacts())?.map(\.publicKey) ?? []
    }

    /// Providers come from the user's own graph: every contact is asked for its swap offer. bitkit-core caps the
    /// candidates, so configured providers go first and each key is asked once.
    static func candidates(contacts: [String], providers: [String] = Env.pubkySwapsProviders) -> [String] {
        var seen = Set<String>()
        return (providers + contacts).filter { seen.insert(PubkyPublicKeyFormat.normalized($0) ?? $0).inserted }
    }

    /// The Lightning payments this node and Spark sent, pending or settled, by hash and the amount paid to the payee.
    private static func sentPayments() async throws -> [PubkySwapSentPayment] {
        // A hold invoice goes over Spark when the node has no channel, so its swap is listed there. A send Spark doesn't
        // list yet carries no amount, so it proves nothing about a swap.
        let rail = try await LightningService.shared.channelFreeRailPayments().compactMap { payment in
            payment.direction == .outbound && payment.status != .failed && payment.amountSats > 0
                ? PubkySwapSentPayment(paymentHashHex: payment.paymentHash, amountSat: payment.amountSats, settled: payment.status == .succeeded)
                : nil
        }
        // Without the node's payments no listed swap can be checked, so restore nothing rather than nothing silently.
        guard let payments = await LightningService.shared.listPayments() else {
            throw AppError(message: "Lightning node not running", debugMessage: "listPayments returned nil")
        }
        return rail + payments.compactMap { payment in
            guard payment.direction == .outbound, payment.status != .failed,
                  case let .bolt11(hash, _, _, _, _) = payment.kind,
                  let amountMsat = payment.amountMsat
            else { return nil }
            return PubkySwapSentPayment(
                paymentHashHex: hash,
                amountSat: amountMsat / 1000,
                settled: payment.status == .succeeded
            )
        }
    }

    static func commit(quoteId: String) async throws -> PubkySwapRoutePayment {
        try await registered {
            let (mnemonic, passphrase) = try secrets()
            return try await pubkySwapsCommitRoute(
                quoteId: quoteId,
                electrumUrl: Env.electrumServerUrl,
                mnemonic: mnemonic,
                bip39Passphrase: passphrase
            )
        }
    }

    /// Advance the swap until bitkit-core broadcasts the claim to the payee, returning the claim txid. The provider
    /// settles the hold invoice once it sees the claim, so the payment is done; the claim is still advanced in the
    /// background so bitkit-core rebroadcasts it until it confirms.
    /// A wait that runs out keeps advancing the swap in the background too, so it can still claim and settle the hold
    /// payment, and throws `PubkySwapClaimError.timedOut`.
    static func awaitClaim(swapId: String) async throws -> String {
        let wallet = try walletFingerprint()
        do {
            let txid = try await pollClaim(swapId: swapId, wallet: wallet, interval: pollInterval, timeout: claimTimeout, untilConfirmed: false)
            // A wait a wipe or sign-out cancelled leaves the swap to the next status check.
            if !Task.isCancelled {
                advanceInBackground(swapId: swapId, wallet: wallet)
            }
            return txid
        } catch let PubkySwapClaimError.timedOut(lastFailure) {
            if !Task.isCancelled {
                advanceInBackground(swapId: swapId, wallet: wallet)
            }
            throw PubkySwapClaimError.timedOut(lastFailure)
        }
    }

    /// The claim txid once bitkit-core broadcast it, after advancing the swap once; nil while it isn't claimed yet.
    /// Throws `PubkySwapClaimError.failed` for a swap bitkit-core failed.
    static func claimTxid(swapId: String) async throws -> String? {
        try await registered { try await advancedClaimTxid(swapId: swapId) }
    }

    private static func advancedClaimTxid(swapId: String) async throws -> String? {
        let (mnemonic, passphrase) = try secrets()
        // The wallet these secrets are of, so a wallet restored while the advance runs stops the background polling.
        let wallet = fingerprint(mnemonic, passphrase)
        let state = try await pubkySwapsAdvance(swapId: swapId, mnemonic: mnemonic, bip39Passphrase: passphrase).state
        // A wallet wiped or replaced while it advanced has nothing to report for the old one.
        guard (try? walletFingerprint()) == wallet else { throw CancellationError() }
        switch state {
        case let .claimed(txid):
            return txid
        case let .claimBroadcast(txid):
            // Not confirmed yet: it keeps advancing, so bitkit-core rebroadcasts the claim until it confirms, also when
            // nothing awaited it since a relaunch.
            advanceInBackground(swapId: swapId, wallet: wallet)
            return txid
        case let .failed(reason):
            throw PubkySwapClaimError.failed(reason)
        default:
            return nil
        }
    }

    /// The swaps advancing in the background in this process, each once.
    private static let advancing = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    /// The swaps whose hold payment failed in this process: the provider never funds them, so nothing advances them.
    private static let dropped = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// Stops the claim of a swap whose hold payment failed: its polling ends at its next step and no new one starts.
    static func dropFailedSwap(swapId: String) {
        dropped.withLock { _ = $0.insert(swapId) }
    }

    static func isDropped(swapId: String) -> Bool {
        dropped.withLock { $0.contains(swapId) }
    }

    /// Swap work polling in the background, which a wipe or sign-out cancels and waits for, the `registered` calls it waits for, and
    /// the stops under way, during which no new work starts.
    private struct BackgroundWork {
        var tasks: [UUID: Task<Void, Never>] = [:]
        var stops = 0
    }

    private static let backgroundWork = OSAllocatedUnfairLock(initialState: BackgroundWork())

    /// Runs `body` in the background until it ends or `stopBackgroundWork` cancels it; refused, returning false, while a
    /// stop is under way or `allowsWork` says no.
    @discardableResult
    static func inBackground(allowsWork: @escaping @Sendable () -> Bool = { true }, _ body: @escaping @Sendable () async -> Void) -> Bool {
        let id = UUID()
        return backgroundWork.withLock { work in
            guard work.stops == 0, allowsWork() else { return false }
            work.tasks[id] = Task.detached {
                await body()
                backgroundWork.withLock { _ = $0.tasks.removeValue(forKey: id) }
            }
            return true
        }
    }

    /// Runs `call`, which reads the wallet's keys, listed with the background work, so that a wipe or sign-out that begins meanwhile
    /// waits for it. One that began before refuses it.
    static func registered<T>(_ call: () async throws -> T) async throws -> T {
        let wipe = await MainActor.run { WipeCoordinator.shared }
        let (running, end) = AsyncStream<Void>.makeStream()
        // A task of its own, as the cancelled one wouldn't wait.
        let isListed = inBackground(allowsWork: { wipe.allowsWalletWork }) {
            await Task { for await _ in running {} }.value
        }
        guard isListed else { throw CancellationError() }
        defer { end.finish() }
        return try await call()
    }

    /// Cancels the swap work polling in the background and waits for it, also for work it started meanwhile, so none
    /// advances a swap across a wipe or a sign-out. The next payment status check, or the restore of a wallet, advances a
    /// swap still in flight again.
    static func stopBackgroundWork() async {
        backgroundWork.withLock { $0.stops += 1 }
        defer { backgroundWork.withLock { $0.stops -= 1 } }
        while let work = backgroundWork.withLock({ $0.tasks.isEmpty ? nil : Array($0.tasks.values) }) {
            work.forEach { $0.cancel() }
            for task in work {
                await task.value
            }
        }
    }

    private static func advanceInBackground(swapId: String, wallet: Int) {
        guard !isDropped(swapId: swapId), advancing.withLock({ $0.insert(swapId).inserted }) else { return }
        let started = inBackground {
            defer { advancing.withLock { _ = $0.remove(swapId) } }
            do {
                // Background time lets it finish a step after the app leaves the foreground; once iOS suspends the app, the
                // payment's next status check advances the swap again (`PaykitLivePaymentRails.swapStatus`).
                let confirmed = try await BackgroundTime.during("pubky swap advance") {
                    try await pollClaim(
                        swapId: swapId, wallet: wallet, interval: confirmationPollInterval, timeout: confirmationTimeout, untilConfirmed: true
                    )
                }
                Logger.info("Confirmed Pubky Swaps claim \(confirmed) for \(swapId)", context: "PubkySwapsRoute")
            } catch {
                Logger.warn("Failed to confirm Pubky Swaps claim for \(swapId): \(error)", context: "PubkySwapsRoute")
            }
        }
        if !started {
            advancing.withLock { _ = $0.remove(swapId) }
        }
    }

    private static func pollClaim(
        swapId: String,
        wallet: Int,
        interval: Duration,
        timeout: TimeInterval,
        untilConfirmed: Bool
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var lastFailure: Error = AppError(message: "Swap \(swapId) not claimed yet", debugMessage: nil)
        while true {
            try Task.checkCancellation()
            guard !isDropped(swapId: swapId) else { throw CancellationError() }
            // A wipe, or a restore of another wallet, ends the polling: the swap is that earlier wallet's.
            let (mnemonic, passphrase) = try secrets()
            guard Self.fingerprint(mnemonic, passphrase) == wallet else { throw CancellationError() }
            let state: PubkySwapRouteState?
            do {
                state = try await pubkySwapsAdvance(swapId: swapId, mnemonic: mnemonic, bip39Passphrase: passphrase).state
            } catch {
                // A failed advance, such as a transient Electrum error, is retried: the swap is already funded.
                Logger.warn("Failed to advance Pubky Swaps route \(swapId): \(error)", context: "PubkySwapsRoute")
                lastFailure = error
                state = nil
            }
            guard try walletFingerprint() == wallet else { throw CancellationError() }
            switch state {
            case let .claimed(txid)?:
                return txid
            case let .claimBroadcast(txid)? where !untilConfirmed:
                return txid
            case let .failed(reason)?:
                throw PubkySwapClaimError.failed(reason)
            case let state?:
                Logger.debug("Pubky Swaps route \(swapId): \(state)", context: "PubkySwapsRoute")
                lastFailure = AppError(message: "Swap \(swapId) not claimed yet", debugMessage: "\(state)")
            case nil:
                break
            }
            guard Date() < deadline else { throw PubkySwapClaimError.timedOut(lastFailure) }
            try await Task.sleep(for: interval)
        }
    }

    /// Tells wallets apart in this process by mnemonic and passphrase together, without keeping either.
    private static func walletFingerprint() throws -> Int {
        let (mnemonic, passphrase) = try secrets()
        return fingerprint(mnemonic, passphrase)
    }

    private static func fingerprint(_ mnemonic: String, _ passphrase: String?) -> Int {
        var hasher = Hasher()
        hasher.combine(mnemonic)
        hasher.combine(passphrase)
        return hasher.finalize()
    }

    private static func secrets() throws -> (String, String?) {
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: 0)) else {
            throw AppError(message: "Mnemonic not found", debugMessage: nil)
        }
        // A failed read fails the swap; a missing passphrase reads as nil, so no read error derives other keys.
        return try (mnemonic, Keychain.loadString(key: .bip39Passphrase(index: 0)))
    }
}
