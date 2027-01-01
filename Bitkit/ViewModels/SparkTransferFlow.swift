import Foundation
import Observation

/// How fast Spark adds a transfer to the spending balance.
enum SparkTransferSpeed: Equatable {
    /// The provider adds it before confirmations, for a fee up to `SparkClaimFees.instantMaxSats`.
    case instant
    /// Spark adds it after 3 confirmations for about `SparkClaimFees.laterSats`.
    case later
}

/// What a transfer to spending costs, priced for the amount on the confirm screen.
struct SparkTransferQuote: Equatable {
    let address: String
    let satsPerVbyte: UInt32
    let networkFeeSats: UInt64
    /// What reaches the deposit address: the amount, or for a max transfer the balance less the network fee.
    let depositSats: UInt64
    let claimFees: SparkClaimFees

    func claimFeeSats(for speed: SparkTransferSpeed) -> UInt64 {
        switch speed {
        case .instant: claimFees.instantMaxSats
        case .later: claimFees.laterSats
        }
    }

    /// What reaches the spending balance once Spark claims the deposit.
    func toSpendingSats(for speed: SparkTransferSpeed) -> UInt64 {
        depositSats.saturatingSub(claimFeeSats(for: speed))
    }

    /// What leaves savings.
    var totalSats: UInt64 {
        depositSats.saturatingAdd(networkFeeSats)
    }

    /// How much more this fresh quote asks than the approved one at `speed`, 0 when it asks no more, so a rise needs
    /// another swipe: the larger of the rise in the Total leaving savings and the fall in what reaches spending. A lower
    /// fee on one side doesn't offset a higher one on the other.
    func increase(over approved: SparkTransferQuote, speed: SparkTransferSpeed) -> UInt64 {
        max(
            totalSats.saturatingSub(approved.totalSats),
            approved.toSpendingSats(for: speed).saturatingSub(toSpendingSats(for: speed))
        )
    }

    /// Whether the deposit stays claimable at the most Spark may charge to claim it, at either speed: the mature claim
    /// runs at that hour's rate under the same cap, so a deposit at or below `instantMaxSats` could be left unclaimed.
    var coversClaimFee: Bool {
        depositSats > claimFees.instantMaxSats
    }

    /// The minimum transfer, for a quote that doesn't cover the claim fee.
    var belowClaimFeeMessage: String {
        t(
            "lightning__spending_amount__error_min__description",
            variables: ["amount": CurrencyFormatter.formatSats(claimFees.instantMaxSats.saturatingAdd(1))]
        )
    }
}

extension AppViewModel {
    /// The toast for a transfer below the claim minimum, shown wherever the transfer is priced, as on Android.
    func toastBelowClaimFee(_ quote: SparkTransferQuote) {
        toast(
            type: .warning,
            title: t("lightning__spending_amount__error_min__title"),
            description: quote.belowClaimFeeMessage
        )
    }
}

/// What pricing a hardware transfer as a Retry of its wallet's retained transfer found.
enum SparkRetainedRetryPricing: Equatable {
    /// No retained transfer to retry, or one whose fee rate can't be shown, so the transfer is priced anew.
    case priceAnew
    /// A Retry at the fee its signed bytes fixed, or nil when its claim fee couldn't be priced.
    case retry(SparkTransferQuote?)
    /// A later quote request started meanwhile, so this one wrote nothing.
    case superseded
}

/// Where a transfer to spending stands once its deposit is broadcast.
private struct KeptClaim {
    var state: SparkClaimState
    var isFeeApproved: Bool
    var hasWaited: Bool
}

enum SparkClaimState: Codable, Equatable {
    /// Instant was chosen and Spark has not listed the deposit yet.
    case looking
    /// Accepting the early claim.
    case claiming
    /// The early claim is submitted, so Spark is adding the deposit to the spending balance.
    case adding
    /// The deposit reached the spending balance.
    case added
    /// The early claim now costs more than the user accepted.
    case repriced(feeSats: UInt64)
    /// No early claim is offered for this deposit, so Spark adds it after 3 confirmations.
    case unavailable
    /// Later was chosen (or the user chose to wait), so Spark adds it after 3 confirmations.
    case later
    /// Spark did not list the deposit within the polling window.
    case notSeen

    var isDone: Bool {
        self == .added
    }
}

/// A deposit the transfer flow sent, kept until Spark claims it, so a relaunch shows and follows its claim as before: its
/// amount for the transfer banner, the fee ceiling the user approved, and where its claim stood with the user's choice
/// over a changed fee.
struct SparkSentDeposit: Codable, Equatable {
    var amountSats: UInt64
    var sentAt: Date
    /// The wallet that sent it, whose activity says when a fee bump replaced it; nil for the app's own wallet.
    var walletId: String?
    var ceilingSats: UInt64 = 0
    /// Nil until the transfer flow saves its claim: such a deposit shows in the banner but its claim is not resumed.
    var state: SparkClaimState?
    var isFeeApproved = false
    var hasWaited = false
    /// The offer an early claim was attempted for, whose fee cap Wait clears.
    var claimedOffer: SparkClaimOffer?
    /// Every transaction of the funding, oldest first, when there is more than one. At most one confirms. The deposit is
    /// kept under the one that is followed.
    var versions: [String]?

    func versions(followed txid: String) -> [String] {
        let known = versions ?? []
        return known.contains { $0.caseInsensitiveCompare(txid) == .orderedSame } ? known : known + [txid]
    }

    func isExpired(at now: Date) -> Bool {
        now.timeIntervalSince(sentAt) >= SparkSentDeposits.lifetime
    }
}

/// The sent deposits kept across launches, by the txid each is followed as.
struct SparkSentDeposits {
    /// A deposit Spark never claimed is kept this long, and longer while the wallet still lists one of its transactions
    /// as not confirmed (`SparkSentDepositChanges`): a mempool drops a transaction after 2 weeks.
    static let lifetime: TimeInterval = 14 * 24 * 60 * 60
    static let key = "sparkSentDeposits"

    /// The transactions handed on in this run and not known to have failed, in lower case. bitkit-core lists one only from
    /// its broadcast on. After a relaunch, one it does not list never went out.
    @MainActor private(set) static var goingOut: Set<String> = []

    var defaults: UserDefaults = .standard

    func load() -> [String: SparkSentDeposit] {
        (try? read()) ?? [:]
    }

    private func read() throws -> [String: SparkSentDeposit] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return try JSONDecoder().decode([String: SparkSentDeposit].self, from: data)
    }

    /// Keeps the deposit Spark was handed in `txid` with its amount. `versions` are all transactions of its payment.
    func record(txid: String, amountSats: UInt64, walletId: String? = nil, versions: [String] = []) {
        update(txid: txid) {
            $0.amountSats = amountSats
            $0.walletId = walletId
            if versions.count > 1 {
                $0.versions = versions
            }
        }
    }

    /// The transaction the deposit with one of `txids` is followed as.
    func followedTxid(of txids: [String]) -> String? {
        Self.followedTxid(of: txids, in: load())
    }

    private static func followedTxid(of txids: [String], in deposits: [String: SparkSentDeposit]) -> String? {
        deposits.first { key, deposit in
            deposit.versions(followed: key).contains { version in txids.contains { $0.caseInsensitiveCompare(version) == .orderedSame } }
        }?.key
    }

    /// Saves the new transaction of a sent deposit beside its earlier ones, before it goes out. The deposit is followed as
    /// before until the wallet or Spark knows the new one. Nil when the payment is no sent deposit; throws when that cannot
    /// be read or saved. On the main actor like every other change of the stored deposits. It waits for nothing.
    @MainActor
    static func handOn(_ replacement: OnchainReplacement, deposits: SparkSentDeposits = SparkSentDeposits()) throws -> OnchainHandedOn? {
        guard try deposits.addVersion(replacement.txid, to: replacement.earlierTxids) else { return nil }
        let txid = replacement.txid.lowercased()
        goingOut.insert(txid)
        return OnchainHandedOn(
            onNotSent: {
                await MainActor.run {
                    _ = goingOut.remove(txid)
                    deposits.removeVersion(txid)
                }
            },
            onRefused: { await MainActor.run { _ = goingOut.remove(txid) } }
        )
    }

    /// False when none of `earlier` is a sent deposit's.
    func addVersion(_ txid: String, to earlier: [String]) throws -> Bool {
        var all = try read()
        guard let key = Self.followedTxid(of: earlier, in: all), var deposit = all[key] else { return false }
        let versions = deposit.versions(followed: key)
        guard !versions.contains(where: { $0.caseInsensitiveCompare(txid) == .orderedSame }) else { return true }
        deposit.versions = versions + [txid]
        all[key] = deposit
        try defaults.set(JSONEncoder().encode(all), forKey: Self.key)
        return true
    }

    func removeVersion(_ txid: String) {
        update(txid: txid, isNew: false) {
            let versions = ($0.versions ?? []).filter { $0.caseInsensitiveCompare(txid) != .orderedSame }
            $0.versions = versions.count > 1 ? versions : nil
        }
    }

    func replaceAll(_ deposits: [String: SparkSentDeposit]) {
        save(deposits)
    }

    /// Changes the kept deposit in `txid`. One not kept, as once Spark claimed it, is kept from now only when `isNew`.
    func update(txid: String, isNew: Bool = true, _ change: (inout SparkSentDeposit) -> Void) {
        var all = load()
        let key = Self.followedTxid(of: [txid], in: all) ?? txid
        guard var deposit = all[key] ?? (isNew ? SparkSentDeposit(amountSats: 0, sentAt: Date()) : nil) else { return }
        change(&deposit)
        all[key] = deposit
        save(all)
    }

    /// Stops keeping the deposits in `txids`, as once Spark claimed them.
    func remove(txids: [String]) {
        let settled = Set(txids.map { $0.lowercased() })
        let all = load()
        let kept = all.filter { key, deposit in !deposit.versions(followed: key).contains { settled.contains($0.lowercased()) } }
        guard kept.count != all.count else { return }
        save(kept)
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }

    private func save(_ deposits: [String: SparkSentDeposit]) {
        guard !deposits.isEmpty else { return clear() }
        guard let data = try? JSONEncoder().encode(deposits) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

/// The claim decision after a broadcast, kept free of the SDK so it can be tested.
enum SparkClaimDecision {
    /// What to do once Spark lists the deposit. `.claiming` means accept the early claim now.
    static func onOffer(_ kind: SparkClaimOffer.Kind, speed: SparkTransferSpeed, ceilingSats: UInt64) -> SparkClaimState {
        guard speed == .instant else { return .later }
        switch kind {
        case .automatic:
            // Spark claims it by itself; success shows once it lists the deposit as claimed (`noteSettled`).
            return .adding
        case .standard:
            return .unavailable
        case let .choice(earlyFeeSats, _, _, _):
            return earlyFeeSats <= ceilingSats ? .claiming : .repriced(feeSats: earlyFeeSats)
        }
    }

    /// What accepting the early claim did; nil keeps polling, since the offer comes with a later confirmation.
    static func onClaim(_ claim: SparkEarlyClaim) -> SparkClaimState? {
        switch claim {
        case .claimed: .added
        case .submitted: .adding
        case let .repriced(requiredFeeSats): .repriced(feeSats: requiredFeeSats)
        case .declined: .unavailable
        case .waiting: nil
        }
    }
}

/// The Spark calls the deposit claim makes, injectable so the polling can be tested without the SDK.
struct SparkClaimOperations {
    var offer: (String) async throws -> SparkClaimOffer?
    /// Accepts the early claim of an offer, capped at the fee the user approved.
    var claimEarly: (SparkClaimOffer, _ ceilingSats: UInt64) async throws -> SparkEarlyClaim
    /// Whether Spark still lists the deposit as unclaimed, without asking the provider for a quote.
    var isUnclaimed: (String) async throws -> Bool
    var refresh: () async -> Void
    /// Reads Spark and the wallet again and answers from that read whether a deposit no longer unclaimed was claimed.
    var isClaimed: (String) async -> Bool
    var sleep: (Duration) async -> Void
    /// Clears the early-claim fee cap `claimEarly` left on the deposit, so only the claim at maturity is made. False when
    /// the cap may still be there, as while another claim of the deposit is running.
    var releaseEarlyClaim: (SparkClaimOffer) async -> Bool = { _ in true }

    static var live: SparkClaimOperations {
        SparkClaimOperations(
            offer: { try await SparkManager.shared.depositClaimOffer(txid: $0) },
            claimEarly: { try await SparkManager.shared.claimEarly($0, ceilingSats: $1) },
            isUnclaimed: { try await SparkManager.shared.isDepositUnclaimed(txid: $0) },
            refresh: { await SparkManager.shared.refreshState() },
            isClaimed: { await SparkManager.shared.isDepositClaimed(txid: $0) },
            sleep: { try? await Task.sleep(for: $0) },
            releaseEarlyClaim: { await SparkManager.shared.releaseEarlyClaim($0) }
        )
    }
}

/// Savings to Spending through Spark: the amount, speed and quote of the confirm screen, and the deposit's claim on the
/// setting-up screen. Lives for the navigation stack so the claim goes on after the user leaves the setting-up screen.
@Observable
@MainActor
final class SparkTransferFlow {
    /// Looks for the deposit for 5 minutes, after which Spark still adds it after 3 confirmations.
    nonisolated static let pollAttempts = 60
    static let pollInterval: Duration = .seconds(5)
    /// Confirmations before Spark claims a deposit by itself, and roughly how long they take.
    static let matureConfirmations = 3
    static let matureMinutes = 30
    /// Previews show the state they set up, so screens skip the SDK calls there.
    static var isRunningInPreview: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    var amountSats: UInt64 = 0
    var isMaxAmount = false
    /// The paired hardware wallet that funds the transfer, or nil for savings.
    private(set) var walletId: String?
    /// Signs and broadcasts a transfer funded from a hardware wallet.
    let hwSend: HwSendCoordinator
    var speed: SparkTransferSpeed = .instant

    var quote: SparkTransferQuote?
    var isQuoting = false
    var quoteError: String?

    private(set) var txid: String?
    /// The deposit Spark listed. Spark drops a deposit from its list while claiming it, so it stays seen.
    private(set) var seenTxid: String?
    var claimState: SparkClaimState = .looking
    /// Whether the user approved the changed fast transfer fee, kept here so a reopened status screen keeps its step.
    private(set) var isFeeApproved = false
    /// Whether the user chose Wait over the changed fast transfer fee, kept here so a reopened status screen keeps its step.
    private(set) var hasWaited = false
    /// Each broadcast deposit keeps its own claim: a later transfer neither stops an earlier one's early claim nor takes
    /// its results, which only the current transfer's screen shows.
    @ObservationIgnored private var offers: [String: SparkClaimOffer] = [:]
    /// Offers whose early claim was attempted, so the fee cap it left on the deposit can be cleared on Wait.
    @ObservationIgnored private var claimedOffers: [String: SparkClaimOffer] = [:]
    @ObservationIgnored private var ceilings: [String: UInt64] = [:]
    @ObservationIgnored private var approved: (ceilingSats: UInt64, speed: SparkTransferSpeed)?
    @ObservationIgnored private var approvals: [UUID: (ceilingSats: UInt64, speed: SparkTransferSpeed)] = [:]
    @ObservationIgnored private var watchTasks: [String: Task<Void, Never>] = [:]
    /// The claim of each deposit not on screen, by lowercased txid, so the banner reopens it at its step and fee choice.
    @ObservationIgnored private var keptClaims: [String: KeptClaim] = [:]
    @ObservationIgnored private var quoteRequestId = 0
    /// The mining fee a refused fixed-amount funding needed, which this transfer's quotes show at least.
    @ObservationIgnored private(set) var fixedFeeFloorSats: UInt64?
    @ObservationIgnored private let operations: SparkClaimOperations
    @ObservationIgnored private let pollAttempts: Int
    @ObservationIgnored private let sentDeposits: SparkSentDeposits
    /// Deposits whose claim a relaunch took back, until Spark is ready to follow them again.
    @ObservationIgnored private var restoredTxids: [String] = []

    init(
        amountSats: UInt64 = 0,
        isMaxAmount: Bool = false,
        speed: SparkTransferSpeed = .instant,
        quote: SparkTransferQuote? = nil,
        claimState: SparkClaimState = .looking,
        operations: SparkClaimOperations = .live,
        pollAttempts: Int = SparkTransferFlow.pollAttempts,
        hwSend: HwSendCoordinator? = nil,
        sentDeposits: SparkSentDeposits = SparkSentDeposits()
    ) {
        self.hwSend = hwSend ?? HwSendCoordinator()
        self.operations = operations
        self.pollAttempts = pollAttempts
        self.sentDeposits = sentDeposits
        self.amountSats = amountSats
        self.isMaxAmount = isMaxAmount
        self.speed = speed
        self.quote = quote
        self.claimState = claimState
        guard !Self.isRunningInPreview else { return }
        for (txid, sent) in sentDeposits.load() {
            guard let state = sent.state else { continue }
            keptClaims[txid.lowercased()] = KeptClaim(state: state, isFeeApproved: sent.isFeeApproved, hasWaited: sent.hasWaited)
            ceilings[txid] = sent.ceilingSats
            claimedOffers[txid] = sent.claimedOffer
            restoredTxids.append(txid)
        }
    }

    /// Starts again the Instant claims a relaunch cut short, at the fee ceiling the user approved, once Spark is ready, and
    /// clears again the early claim caps of those left to the claim at 3 confirmations.
    func resumeSentDeposits() {
        let txids = restoredTxids
        restoredTxids = []
        // Spark's first refresh drops the deposits it claimed meanwhile.
        let kept = sentDeposits.load().keys.map { $0.lowercased() }
        for txid in txids where watchTasks[txid] == nil && kept.contains(txid.lowercased()) {
            switch self.txid == txid ? claimState : keptClaims[txid.lowercased()]?.state {
            case .looking, .claiming: watch(txid: txid)
            case .later, .unavailable, .notSeen: releaseEarlyClaimCap(txid: txid)
            default: break
            }
        }
    }

    func start(amountSats: UInt64, isMaxAmount: Bool, walletId: String? = nil) {
        if self.amountSats != amountSats || self.isMaxAmount != isMaxAmount || self.walletId != walletId {
            quote = nil
            fixedFeeFloorSats = nil
            // A funding followed for the earlier transfer never stands in for this one's swipe.
            keepCurrentClaim()
            txid = nil
        }
        self.amountSats = amountSats
        self.isMaxAmount = isMaxAmount
        self.walletId = walletId
        quoteError = nil
    }

    /// A new transfer after a broadcast one starts from Instant with nothing priced; the earlier claim goes on.
    func beginIfBroadcast() {
        guard txid != nil else { return }
        keepCurrentClaim()
        txid = nil
        amountSats = 0
        isMaxAmount = false
        speed = .instant
        quote = nil
        quoteError = nil
        fixedFeeFloorSats = nil
    }

    // MARK: Quote

    /// Prices the transfer at the fast rate with fresh fee estimates, so the confirm screen never shows a stale fee.
    @discardableResult
    func refreshQuote(
        wallet: WalletViewModel,
        feeEstimatesManager: FeeEstimatesManager,
        hwWalletManager: HwWalletManager? = nil,
        depositAddress: () async throws -> String = { try await SparkManager.shared.depositAddress() },
        claimFees: (UInt64) async throws -> SparkClaimFees = { try await SparkManager.shared.depositClaimFees(amountSats: $0) }
    ) async -> SparkTransferQuote? {
        quoteRequestId += 1
        let requestId = quoteRequestId
        let amountSats = amountSats
        let isMaxAmount = isMaxAmount
        let walletId = walletId
        let fixedFeeFloorSats = fixedFeeFloorSats ?? 0
        isQuoting = true
        defer {
            if requestId == quoteRequestId {
                isQuoting = false
            }
        }
        do {
            let address = try await depositAddress()
            guard let feeRates = await feeEstimatesManager.getEstimates(refresh: true) else {
                throw AppError(message: t("lightning__spending_confirm__error_quote"), debugMessage: "No fee estimates")
            }
            let rate = TransactionSpeed.fast.getFeeRate(from: feeRates)
            let networkFeeSats: UInt64
            let depositSats: UInt64
            if let walletId, let hwWalletManager {
                networkFeeSats = try await hwWalletManager.estimateOfflineFundingMiningFee(
                    walletId: walletId,
                    address: address,
                    sats: amountSats,
                    satsPerVByte: UInt64(rate)
                )
                depositSats = amountSats
            } else if isMaxAmount {
                let maximum = try await wallet.quoteSendAll(address: address, satsPerVByte: rate)
                networkFeeSats = maximum.feeSats
                depositSats = maximum.recipientAmountSats
            } else {
                // A fixed amount's coin selection can need more fee than its quote, so after a refusal it shows at least that.
                networkFeeSats = try await max(
                    wallet.calculateTotalFee(address: address, amountSats: amountSats, satsPerVByte: rate),
                    fixedFeeFloorSats
                )
                // bitkit-core prices an amount that lacks only its fee as a send of everything, which delivers less
                guard await wallet.maximumOfPricedPayment(address: address, satsPerVByte: rate) >= amountSats else {
                    throw AppError(message: t("lightning__spending_confirm__error_quote"), debugMessage: "Savings do not cover the fee")
                }
                depositSats = amountSats
            }
            let claimFees = try await claimFees(depositSats)
            let fresh = SparkTransferQuote(
                address: address,
                satsPerVbyte: rate,
                networkFeeSats: networkFeeSats,
                depositSats: depositSats,
                claimFees: claimFees
            )
            guard requestId == quoteRequestId else { return nil }
            quote = fresh
            quoteError = nil
            return fresh
        } catch {
            Logger.error("Failed to price the transfer to spending: \(error)", context: "SparkTransferFlow")
            guard requestId == quoteRequestId else { return nil }
            quote = nil
            quoteError = t("lightning__spending_confirm__error_quote")
            return nil
        }
    }

    /// Prices a Retry of the hardware wallet's retained transfer from its signed bytes, so a fee rise that puts its amount above
    /// today's maximum can't fail its quote. It shares `refreshQuote`'s request id, so a later quote request of either kind
    /// supersedes it, and a delayed result never replaces the quote of a later transfer.
    func refreshRetainedRetryQuote(
        depositAddress: () async throws -> String = { try await SparkManager.shared.depositAddress() },
        claimFees: (UInt64) async throws -> SparkClaimFees = { try await SparkManager.shared.depositClaimFees(amountSats: $0) }
    ) async -> SparkRetainedRetryPricing {
        quoteRequestId += 1
        let requestId = quoteRequestId
        let amountSats = amountSats
        let walletId = walletId
        // Busy before the first lookup, so Retry can't sign the shown quote while this one may still replace it.
        isQuoting = true
        defer {
            if requestId == quoteRequestId {
                isQuoting = false
            }
        }
        guard walletId != nil, let address = try? await depositAddress(),
              let signedTx = await hwSend.retainedSendStatus(address: address, sats: amountSats, hasIncomingRequest: false).retrySignedTx
        else {
            return isCurrentQuoteRequest(requestId, amountSats: amountSats, walletId: walletId) ? .priceAnew : .superseded
        }
        guard isCurrentQuoteRequest(requestId, amountSats: amountSats, walletId: walletId) else { return .superseded }
        do {
            let claimFees = try await claimFees(amountSats)
            guard isCurrentQuoteRequest(requestId, amountSats: amountSats, walletId: walletId) else { return .superseded }
            guard let retryQuote = SpendingHwSign.retainedRetryQuote(
                address: address,
                depositSats: amountSats,
                signedTx: signedTx,
                claimFees: claimFees
            ) else { return .priceAnew }
            quote = retryQuote
            quoteError = nil
            return .retry(retryQuote)
        } catch {
            Logger.error("Failed to price the retry of a retained transfer to spending: \(error)", context: "SparkTransferFlow")
            guard isCurrentQuoteRequest(requestId, amountSats: amountSats, walletId: walletId) else { return .superseded }
            quote = nil
            quoteError = t("lightning__spending_confirm__error_quote")
            return .retry(nil)
        }
    }

    private func isCurrentQuoteRequest(_ requestId: Int, amountSats: UInt64, walletId: String?) -> Bool {
        requestId == quoteRequestId && self.amountSats == amountSats && self.walletId == walletId
    }

    // MARK: Versions

    /// Follows the sent deposits as Spark's last refresh found them. Instant is looked for again within the fee the user
    /// approved; a deposit left to 3 confirmations stays so.
    func apply(_ changes: SparkSentDepositChanges) {
        restoredTxids = restoredTxids.map { changes.moved[$0] ?? $0 }.filter { !changes.stopped.contains($0) }
        for txid in changes.stopped {
            offers[txid] = nil
            watchTasks[txid]?.cancel()
            watchTasks[txid] = nil
        }
        for (from, to) in changes.moved {
            ceilings[to] = ceilings[to] ?? ceilings.removeValue(forKey: from)
            claimedOffers[to] = claimedOffers[to] ?? claimedOffers.removeValue(forKey: from)
            if let kept = keptClaims.removeValue(forKey: from.lowercased()) {
                keptClaims[to.lowercased()] = kept
            }
            if txid == from {
                txid = to
            }
        }
        for txid in changes.claimed where claim(of: txid) != nil {
            watchTasks[txid]?.cancel()
            watchTasks[txid] = nil
            setClaim(.added, of: txid)
        }
        for txid in changes.dropped where isLookedFor(txid) {
            // Saved as looking, so a relaunch looks again once the deposit is back
            setClaim(.looking, of: txid)
            saveClaim(of: txid)
        }
        for txid in changes.followed where isLookedFor(txid) {
            setClaim(.looking, of: txid)
            saveClaim(of: txid)
            watch(txid: txid)
        }
    }

    private func claim(of txid: String) -> SparkClaimState? {
        self.txid == txid ? claimState : keptClaims[txid.lowercased()]?.state
    }

    private func setClaim(_ state: SparkClaimState, of txid: String) {
        if self.txid == txid {
            claimState = state
        } else {
            keptClaims[txid.lowercased()]?.state = state
        }
    }

    private func isLookedFor(_ txid: String) -> Bool {
        switch claim(of: txid) {
        case nil, .later, .added: false
        default: true
        }
    }

    // MARK: Claim

    /// Records the broadcast deposit and starts its claim for the chosen speed.
    func onBroadcast(txid: String, ceilingSats: UInt64? = nil) {
        if self.txid != txid {
            keepCurrentClaim()
        }
        self.txid = txid
        ceilings[txid] = ceilingSats ?? quote?.claimFees.instantMaxSats ?? 0
        offers[txid] = nil
        claimState = speed == .instant ? .looking : .later
        isFeeApproved = false
        hasWaited = false
        watchTasks[txid]?.cancel()
        watchTasks[txid] = nil
        saveClaim(of: txid, isNew: true)
        if speed == .instant {
            watch(txid: txid)
        }
    }

    /// A fixed-amount funding refused for needing `preparedFeeSats` keeps that fee in this transfer's quotes, so the next
    /// swipe approves it.
    func onFundingChanged(preparedFeeSats: UInt64?) {
        guard !isMaxAmount, walletId == nil else { return }
        fixedFeeFloorSats = preparedFeeSats
    }

    /// Records the early-claim ceiling and speed the user swiped, as the confirm screen keeps requoting while a payment
    /// whose outcome is unknown waits on the pending screen. The ceiling is never above `shownCeilingSats`, the one the
    /// swiped quote showed, as the requote before sending can raise it. Returns the approved ceiling.
    @discardableResult
    func approveSwipe(shownCeilingSats: UInt64? = nil) -> UInt64 {
        let current = quote?.claimFees.instantMaxSats ?? 0
        let ceilingSats = shownCeilingSats.map { min($0, current) } ?? current
        approved = (ceilingSats: ceilingSats, speed: speed)
        return ceilingSats
    }

    /// Ties the last swipe's approval to the funding it left unresolved. A later swipe rejected while that funding is
    /// still unresolved finds it already tied, so it can't change the ceiling or speed the user approved for it.
    func bindApproval(to attemptId: UUID) {
        guard let approved, approvals[attemptId] == nil else { return }
        approvals[attemptId] = approved
    }

    /// Ties the approval to the unresolved funding only when the swipe that failed with `error` created it. A swipe
    /// refused before that, as blocked by or a duplicate of an earlier funding, finds the earlier one unresolved, and
    /// after a relaunch nothing is tied to it yet, so its early claim must still ask.
    func bindApproval(to attemptId: UUID, after error: Error) {
        switch error {
        case OnchainSendAttemptError.blocked, OnchainSendAttemptError.duplicate: return
        default: bindApproval(to: attemptId)
        }
    }

    /// Follows a recovered funding a swipe of this flow approved, whichever screen shows when it resolves, so its claim
    /// starts and a later swipe can't fund it again. False for one it doesn't own or already follows.
    func followIfOwned(txid: String, attemptId: UUID) -> Bool {
        guard approvals[attemptId] != nil, self.txid != txid else { return false }
        onRecoveredBroadcast(txid: txid, attemptId: attemptId)
        return true
    }

    /// Starts the claim of a funding whose outcome was unknown at the swipe, at the ceiling and speed then approved; with
    /// nothing approved for that funding, an early claim asks first.
    func onRecoveredBroadcast(txid: String, attemptId: UUID) {
        let approved = approvals.removeValue(forKey: attemptId) ?? (ceilingSats: 0, speed: speed)
        speed = approved.speed
        onBroadcast(txid: txid, ceilingSats: approved.ceilingSats)
    }

    /// Shows the progress of the deposit in `txid`, as when the transfer banner opens it. A deposit this flow doesn't
    /// follow, as after a relaunch, is added by Spark at 3 confirmations.
    func showDeposit(txid: String) {
        guard self.txid?.caseInsensitiveCompare(txid) != .orderedSame else { return }
        keepCurrentClaim()
        let kept = keptClaims.removeValue(forKey: txid.lowercased())
        self.txid = txid
        claimState = kept?.state ?? .later
        isFeeApproved = kept?.isFeeApproved ?? false
        hasWaited = kept?.hasWaited ?? false
    }

    /// Ends the transfer on screen once Spark lists its deposit as claimed, whatever the speed, so Later or Wait
    /// doesn't stay in progress after the deposit reached spending.
    /// Whether Spark has listed this transfer's deposit, also once it drops it from its list to claim it.
    func isDepositSeen(in deposits: [SparkDeposit]) -> Bool {
        guard let txid else { return false }
        return seenTxid == txid || deposits.contains { $0.isListed && $0.txid.caseInsensitiveCompare(txid) == .orderedSame }
    }

    /// Notes from Spark's deposit list that it saw this transfer's deposit, and ends the transfer once Spark lists the
    /// deposit as claimed.
    func noteSettled(_ deposits: [SparkDeposit]) {
        if let txid, deposits.contains(where: { $0.isListed && $0.txid.caseInsensitiveCompare(txid) == .orderedSame }) {
            seenTxid = txid
        }
        guard let txid, !claimState.isDone,
              deposits.contains(where: { $0.isClaimed && $0.txid.caseInsensitiveCompare(txid) == .orderedSame })
        else { return }
        watchTasks[txid]?.cancel()
        watchTasks[txid] = nil
        claimState = .added
        sentDeposits.remove(txids: [txid])
    }

    /// Accepts the early claim at the repriced fee.
    func payRepriced() {
        guard case let .repriced(feeSats) = claimState, let txid else { return }
        ceilings[txid] = feeSats
        claimState = .claiming
        isFeeApproved = true
        saveClaim(of: txid)
        watch(txid: txid)
    }

    /// Leaves the deposit to the claim after 3 confirmations, clearing the fee cap an early claim attempt left on it, so
    /// Spark doesn't still claim it early.
    func waitForConfirmations() {
        if case .repriced = claimState {
            hasWaited = true
        }
        if let txid {
            watchTasks[txid]?.cancel()
            watchTasks[txid] = nil
            releaseEarlyClaimCap(txid: txid)
        }
        claimState = .later
        if let txid {
            saveClaim(of: txid)
        }
    }

    /// Clears the fee cap an early claim attempt left on the deposit, so Spark no longer claims it early.
    private func releaseEarlyClaimCap(txid: String) {
        // Kept until cleared, so a relaunch while it is tried again clears it then.
        guard let offer = claimedOffers[txid] else { return }
        let operations = operations
        let attempts = max(pollAttempts, 1)
        // Not awaited: the SDK call ignores cancellation and can take a while. Tried again while another claim of the
        // deposit, such as Spark's own sync, leaves the cap in place.
        Task { [weak self] in
            for attempt in 1 ... attempts {
                if await operations.releaseEarlyClaim(offer) {
                    if self?.claimedOffers[txid] == offer {
                        self?.claimedOffers[txid] = nil
                        self?.saveClaim(of: txid)
                    }
                    return
                }
                if attempt < attempts {
                    await operations.sleep(Self.pollInterval)
                }
            }
            Logger.warn("Gave up clearing the early claim cap of a Spark deposit", context: "SparkTransferFlow")
        }
    }

    /// Waits for the current transfer's claim to settle; for tests.
    func waitForClaim() async {
        guard let txid else { return }
        await watchTasks[txid]?.value
    }

    private func watch(txid: String) {
        watchTasks[txid]?.cancel()
        watchTasks[txid] = Task { [weak self] in
            await self?.pollDeposit(txid: txid)
            // A cancelled one may have a successor already
            guard !Task.isCancelled else { return }
            self?.watchTasks[txid] = nil
        }
    }

    /// Shows a claim's progress only while its deposit is the transfer on screen.
    private func setClaimState(_ state: SparkClaimState, for txid: String) {
        guard !Task.isCancelled else { return }
        if self.txid == txid {
            claimState = state
        } else {
            keptClaims[txid.lowercased()]?.state = state
        }
        if state.isDone {
            sentDeposits.remove(txids: [txid])
        } else {
            saveClaim(of: txid)
        }
    }

    /// Keeps the claim of `txid` as it stands now, so a relaunch shows and follows it as before.
    private func saveClaim(of txid: String, isNew: Bool = false) {
        let isOnScreen = self.txid == txid
        guard let kept = isOnScreen ? KeptClaim(state: claimState, isFeeApproved: isFeeApproved, hasWaited: hasWaited)
            : keptClaims[txid.lowercased()]
        else { return }
        let ceilingSats = ceilings[txid] ?? 0
        let claimedOffer = claimedOffers[txid]
        let shownAmountSats = isOnScreen ? quote?.depositSats ?? amountSats : 0
        sentDeposits.update(txid: txid, isNew: isNew) {
            if $0.amountSats == 0 {
                $0.amountSats = shownAmountSats
            }
            $0.ceilingSats = ceilingSats
            $0.state = kept.state
            $0.isFeeApproved = kept.isFeeApproved
            $0.hasWaited = kept.hasWaited
            $0.claimedOffer = claimedOffer
        }
    }

    private func keepCurrentClaim() {
        guard let txid else { return }
        keptClaims[txid.lowercased()] = KeptClaim(state: claimState, isFeeApproved: isFeeApproved, hasWaited: hasWaited)
    }

    private func pollDeposit(txid: String) async {
        // After a waiting claim the fee ceiling stays on the deposit and Spark claims it early by itself once the provider
        // offers it, so the poll only watches for the claim instead of quoting again.
        var isClaimLeftToSpark = false
        for _ in 0 ..< pollAttempts {
            if Task.isCancelled {
                return
            }
            do {
                if isClaimLeftToSpark {
                    let isUnclaimed = try await operations.isUnclaimed(txid)
                    guard !Task.isCancelled else { return }
                    if isUnclaimed {
                        await operations.refresh()
                    } else if await operations.isClaimed(txid) {
                        setClaimState(.added, for: txid)
                        return
                    }
                    await operations.sleep(Self.pollInterval)
                    continue
                }
                let found = try await operations.offer(txid)
                guard !Task.isCancelled else { return }
                if found == nil, offers[txid] != nil {
                    // Listed before and no longer unclaimed: claimed, or replaced or dropped
                    if await operations.isClaimed(txid) {
                        setClaimState(.added, for: txid)
                        return
                    }
                    await operations.sleep(Self.pollInterval)
                    continue
                }
                if let found {
                    offers[txid] = found
                    let next = SparkClaimDecision.onOffer(found.kind, speed: .instant, ceilingSats: ceilings[txid] ?? 0)
                    guard next == .claiming else {
                        setClaimState(next, for: txid)
                        return
                    }
                    claimedOffers[txid] = found
                    setClaimState(.claiming, for: txid)
                    let claim = try await operations.claimEarly(found, ceilings[txid] ?? 0)
                    guard !Task.isCancelled else { return }
                    if let state = SparkClaimDecision.onClaim(claim) {
                        setClaimState(state, for: txid)
                        return
                    }
                    isClaimLeftToSpark = true
                }
            } catch {
                Logger.warn("Failed to claim a Spark deposit early: \(error)", context: "SparkTransferFlow")
            }
            await operations.refresh()
            await operations.sleep(Self.pollInterval)
        }
        guard !Task.isCancelled else { return }
        // A deposit Spark listed whose early claim never came is waiting for its confirmations, not unseen.
        guard offers[txid] == nil else {
            Logger.info("No early claim for a Spark deposit within the polling window", context: "SparkTransferFlow")
            // Shown at the normal speed, so Spark no longer claims it early at the approved fee.
            releaseEarlyClaimCap(txid: txid)
            setClaimState(.unavailable, for: txid)
            return
        }
        Logger.warn("Spark did not list a deposit in time", context: "SparkTransferFlow")
        setClaimState(.notSeen, for: txid)
    }
}

/// A transfer to the Spark deposit address whose outcome was unknown, resolved later from the Send sheet's pending screen.
enum SparkFundingRecovery {
    /// Set while Spending Confirm is open: it then owns a recovered funding, at the speed the user chose.
    @MainActor static var confirmScreenOpen = false

    /// The Send sheet's pending screen goes home only when no open Spending Confirm owns the recovered funding, so one
    /// path decides the claim speed and where the user lands.
    static func pendingScreenGoesHome(confirmScreenOpen: Bool) -> Bool {
        !confirmScreenOpen
    }

    /// Stores the deposit as a transfer that a later launch shows as pending, whether or not this one gets to tell Spark.
    /// On the main actor like every other change of the stored deposits, so that none replaces another. The mark of the
    /// activity is made again by `handOff`. Nothing is stored while a wipe runs, or
    /// when one began since `generation` was read.
    @MainActor
    static func keep(
        txid: String,
        amountSats: UInt64,
        generation: Int,
        versions: [String] = [],
        limit: Duration = .seconds(3),
        deposits: SparkSentDeposits = SparkSentDeposits(),
        allowsWork: @MainActor () -> Bool = { WipeCoordinator.shared.allowsWalletWork },
        markTransfer: @escaping @Sendable (String) async -> Void = { await CoreService.shared.activity.markOnchainActivityAsTransfer(txId: $0) }
    ) async {
        guard allowsWork(), generation == SparkManager.shared.walletGeneration else { return }
        deposits.record(txid: txid, amountSats: amountSats, versions: versions)
        await mark(txid, within: limit, markTransfer)
    }

    /// The payment is out, so the mark holds nothing up for longer than `limit`. It goes on after that.
    private static func mark(_ txid: String, within limit: Duration, _ markTransfer: @escaping @Sendable (String) async -> Void) async {
        let mark = Task { await markTransfer(txid) }
        if await mark.value(within: limit) == nil {
            Logger.warn("A Spark funding is not marked as a transfer yet", context: "SparkTransferFlow")
        }
    }

    /// Lists the deposit as a transfer and tells Spark about it, so it shows as pending and is claimed. False when a wipe
    /// began meanwhile, or since `generation` was read: nothing is kept then.
    @discardableResult
    static func handOff(
        txid: String,
        amountSats: UInt64,
        generation: Int? = nil,
        limit: Duration = .seconds(3),
        markTransfer: @escaping @Sendable (String) async -> Void = { await CoreService.shared.activity.markOnchainActivityAsTransfer(txId: $0) },
        tellSpark: (String, UInt64, Int) async -> Bool = { txid, amountSats, generation in
            await MainActor.run { SparkManager.shared.onDepositBroadcast(txid: txid, amountSats: amountSats, generation: generation) }
        }
    ) async -> Bool {
        let current = await SparkManager.shared.walletGeneration
        await mark(txid, within: limit, markTransfer)
        return await tellSpark(txid, amountSats, generation ?? current)
    }

    /// Hands a recovered Spark funding to Spark and returns true, so the caller leaves the funding flow whose confirm
    /// screen would offer the sent transfer again; false for any other resolution.
    static func follow(
        _ resolution: OnchainSendLocalResolution,
        handOff: (String, UInt64) async -> Void = { _ = await handOff(txid: $0, amountSats: $1) }
    ) async -> Bool {
        guard resolution.isSparkFunding else { return false }
        await handOff(resolution.txid, resolution.amountSats)
        return true
    }
}
