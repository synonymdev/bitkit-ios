import BitkitCore
import Foundation

/// The boost the sheet shows: a prepared transaction, its fee and the limits of its rate, in sat/vB. The swipe sends exactly
/// this transaction. A new rate, an error and closing the sheet free its coins.
@MainActor
final class BoostFee: ObservableObject {
    /// How long the fee waits for one more tap on plus or minus before the wallet is asked for it.
    static let tapDelay: Duration = .milliseconds(400)
    /// The wallet forgets a prepared transaction after 10 minutes.
    static let lifetime: Duration = .seconds(9 * 60)
    /// How often one request follows a lowest rate that the wallet names.
    private static let rounds = 3

    private struct Prepared {
        let send: PreparedOnchainSend
        let rate: UInt32
        let feeSats: UInt64
        let madeAt: ContinuousClock.Instant
        /// The object that made it: only the same one can send it.
        let madeBy: AnyObject?

        /// Whether this one may go out with the swipe that `shown` got.
        func isWithin(_ shown: Prepared) -> Bool {
            rate == shown.rate && feeSats <= shown.feeSats && send.recipientAmountSats == shown.send.recipientAmountSats
        }
    }

    /// The rate that is shown and that the shown total is for. 0 without one.
    @Published private(set) var rate: UInt32 = 0
    /// The fee of the prepared transaction, nil while there is none.
    @Published private(set) var totalSats: UInt64?
    /// What a replacement pays more than the payment pays now, nil when that is not known.
    @Published private(set) var addedSats: UInt64?
    /// Why nothing can be sent, or why the fee is another one than asked for.
    @Published private(set) var note: String?
    @Published private(set) var isEditing = false
    /// The swipe may send what is shown.
    @Published private(set) var isReady = false
    /// A swipe is at work: the fee stays as it was swiped.
    @Published private(set) var isSending = false
    /// The wallet is another one than the sheet was opened for, so the sheet has to close.
    @Published private(set) var isObsolete = false

    let activity: OnchainActivity
    private(set) var minRate: UInt32
    private var recommended: UInt32 = 0
    /// What the payment pays now, nil when nothing tells it.
    private var paidSats: UInt64?
    private var prepared: Prepared?
    private var work: Task<Void, Never>?
    private var isClosed = false
    private var isSameWallet: () -> Bool = { true }

    private let wallet: any OnchainBackend
    private let attempts: OnchainSendAttemptService
    private let sameWallet: @MainActor () -> () -> Bool
    private let now: () -> ContinuousClock.Instant
    private let delay: (Duration) async -> Void

    init(
        activity: OnchainActivity, wallet: any OnchainBackend = OnchainWallets.sending, attempts: OnchainSendAttemptService = .shared,
        sameWallet: @escaping @MainActor () -> () -> Bool = { WipeCoordinator.shared.notWipedSinceNow() },
        now: @escaping () -> ContinuousClock.Instant = { .now },
        delay: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.activity = activity
        self.wallet = wallet
        self.attempts = attempts
        self.sameWallet = sameWallet
        self.now = now
        self.delay = delay
        // A replacement must pay more than the original
        minRate = activity.txType == .received ? 2 : UInt32(clamping: activity.feeRate) + 2
    }

    private var isReceived: Bool {
        activity.txType == .received
    }

    /// A lowest rate above the limit is the one rate that can be chosen then.
    private var maxRate: UInt32 {
        max(isReceived ? 1000 : 500, minRate)
    }

    /// The whole fee is at most half of the payment.
    private var maxSats: UInt64 {
        activity.value / 2
    }

    var canLower: Bool {
        !isSending && rate > minRate
    }

    var canRaise: Bool {
        !isSending && rate > 0 && rate < maxRate && (totalSats ?? 0) < maxSats
    }

    // MARK: - The sheet

    /// Prepares the boost at the recommended rate, and returns once its fee, or the reason why there is none, is shown.
    func open(fastRate: () async throws -> UInt32?) async {
        isClosed = false
        isSameWallet = sameWallet()
        do {
            let rate = try await Self.recommendation(for: activity, fastRate: fastRate(), wallet: wallet)
            paidSats = await feePaidNow()
            guard !Task.isCancelled, !isClosed else { return }
            recommended = min(max(rate, minRate), maxRate)
            prepare(recommended)
            await work?.value
        } catch {
            // The sheet was closed: there is nobody to tell
            guard !Task.isCancelled, !isClosed else { return }
            fail(error)
        }
    }

    /// Frees what was prepared. A transaction that a swipe took is the swipe's.
    func close() {
        isClosed = true
        let before = work
        before?.cancel()
        let old = takePrepared()
        work = Task {
            await old?.release()
            await before?.value
        }
    }

    func edit() {
        guard !isSending else { return }
        isEditing = true
    }

    func lower() {
        if canLower {
            prepare(rate - 1, isTapped: true)
        }
    }

    func raise() {
        if canRaise {
            prepare(rate + 1, isTapped: true)
        }
    }

    func useRecommended() {
        guard !isSending else { return }
        isEditing = false
        if recommended > 0, rate != recommended {
            prepare(recommended)
        }
    }

    // MARK: - The swipe

    /// The transaction this swipe sends, which is the caller's from here on. Nil when nothing may be sent, and the sheet shows
    /// why. `sendFailed` ends a swipe that sent nothing.
    ///
    /// One that is too old, or that a closed wallet made, is prepared once more. It goes out with this swipe only when it
    /// costs no more and pays the same.
    func swiped() async -> PreparedOnchainSend? {
        guard isReady, !isSending, let shown = prepared else { return nil }
        isSending = true
        guard isSameWallet() else { return leave() }
        if shown.madeAt.duration(to: now()) < Self.lifetime, shown.madeBy === wallet.sendingWallet {
            return takePrepared()
        }
        prepare(shown.rate)
        await work?.value
        guard !isClosed else { return nil }
        guard isSameWallet() else { return leave() }
        if isReady, prepared?.isWithin(shown) == true {
            return takePrepared()
        }
        note = note ?? t("wallet__boost_fee_changed")
        isSending = false
        return nil
    }

    /// The swipe sent nothing: the boost is prepared again, so that the user can swipe once more or sees why not.
    func sendFailed() {
        isSending = false
        guard !isClosed else { return }
        prepare(rate)
    }

    private func leave() -> PreparedOnchainSend? {
        Logger.warn("Stopped a boost: the wallet changed", context: "BoostFee")
        close()
        isObsolete = true
        return nil
    }

    // MARK: - Preparing

    /// Prepares the boost at `rate` in the place of the one before. One at a time: what the one before held is free again
    /// when the wallet is asked.
    private func prepare(_ rate: UInt32, isTapped: Bool = false) {
        let before = work
        before?.cancel()
        let old = takePrepared()
        show(rate)
        work = Task {
            await old?.release()
            await before?.value
            if isTapped {
                await delay(Self.tapDelay)
            }
            guard !Task.isCancelled else { return }
            await build(rate)
        }
    }

    private func show(_ rate: UInt32) {
        self.rate = rate
        totalSats = nil
        addedSats = nil
        note = nil
    }

    private func takePrepared() -> PreparedOnchainSend? {
        isReady = false
        defer { prepared = nil }
        return prepared?.send
    }

    /// When the wallet names a higher rate as the lowest one, that becomes the minimum and is prepared instead.
    private func build(_ rate: UInt32) async {
        let isRecommended = rate == recommended
        var asked = rate
        var reason: String?
        for round in 1 ... Self.rounds {
            let madeBy = wallet.sendingWallet
            let madeAt = now()
            // In its own task: a cancelled call could lose the transaction, and its coins would stay held
            let made = await Task { [asked] in try await make(asked) }.result
            switch made {
            case let .success(send):
                guard !Task.isCancelled else { return await send.release() }
                guard let feeSats = send.miningFeeSats, feeSats > 0 else {
                    await send.release()
                    guard !Task.isCancelled else { return }
                    return fail(AppError(message: "wallet__boost_fee_error", debugMessage: "The prepared boost names no fee"))
                }
                return show(Prepared(send: send, rate: asked, feeSats: feeSats, madeAt: madeAt, madeBy: madeBy), reason: reason)
            case let .failure(error):
                guard !Task.isCancelled else { return }
                guard let refusal = OnchainError.of(error)?.refusalOnBoost else { return fail(error) }
                guard let named = refusal.minFeeRate.map(UInt32.init(clamping:)), named > asked, round < Self.rounds else {
                    Logger.warn("The wallet refused to prepare a boost: \(OnchainWalletService.redacted(error))", context: "BoostFee")
                    note = refusal.text
                    return
                }
                minRate = named
                asked = named
                if isRecommended {
                    recommended = named
                } else {
                    reason = refusal.text
                }
                show(named)
            }
        }
    }

    private func make(_ rate: UInt32) async throws -> PreparedOnchainSend {
        // A transaction of the payment that has no outcome yet is raised from Send Pending only
        guard await !attempts.isCandidateOfOpenAttempt(txid: activity.txId) else { throw OnchainSendAttemptError.unresolved }
        if isReceived {
            return try await wallet.prepareAccelerateByCpfp(txid: activity.txId, satsPerVByte: UInt64(rate))
        }
        return try await wallet.prepareBumpFeeByRbf(txid: activity.txId, satsPerVByte: UInt64(rate))
    }

    private func show(_ made: Prepared, reason: String?) {
        prepared = made
        totalSats = made.feeSats
        addedSats = paidSats.flatMap { made.feeSats > $0 ? made.feeSats - $0 : nil }
        isReady = made.feeSats <= maxSats
        note = isReady ? reason : t("wallet__send_fee_error_max")
    }

    private func fail(_ error: Error) {
        Logger.error("Failed to prepare a boost: \(OnchainWalletService.redacted(error))", context: "BoostFee")
        note = OnchainReadinessSource.shared.current.sendRefusal ?? t("wallet__boost_fee_error")
    }

    /// The fee of the payment that a replacement takes the place of.
    private func feePaidNow() async -> UInt64? {
        guard !isReceived else { return nil }
        if case let .accepted(txid, fee?, _)? = try? await wallet.broadcastStatus(txids: [activity.txId]),
           txid.lowercased() == activity.txId.lowercased()
        {
            return fee
        }
        return activity.fee > 0 ? activity.fee : nil
    }

    /// The rate to recommend. For a sent payment the app's fast rate. For a received one the rate of the child that brings
    /// it and its parent to the server's fast rate, or to the app's when the server has none. When the fee of the parent is not
    /// known, the app's rate for the child alone.
    nonisolated static func recommendation(
        for activity: OnchainActivity, fastRate: UInt32?, wallet: any OnchainBackend
    ) async throws -> UInt32 {
        guard activity.txType == .received else { return fastRate ?? 10 }
        return try await UInt32(clamping: wallet.cpfpFeeRate(parentTxid: activity.txId, ownSatsPerVByte: fastRate.map(UInt64.init)))
    }
}
