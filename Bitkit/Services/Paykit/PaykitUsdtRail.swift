import BitkitCore
import Foundation
import Observation
import Paykit

/// The USDT wallet as the Paykit payment method uses it.
protocol PaykitUsdtRail: Sendable {
    /// Whether USDT may be paid now: the build allows it and the user has it on, read at the moment of paying.
    func isTurnedOn() -> Bool
    /// The spendable balance in atomic units, read from a cache with no network; nil when unknown.
    func spendableUnits() -> UInt64?
    /// This wallet's Arbitrum address.
    func ownAddress() async throws -> String
    func quote(recipient: String, units: UInt64) async throws -> UsdtQuote
    /// The quote the wallet gave under `id` since the app started, nil for one it doesn't know.
    func quoted(_ id: String) async -> UsdtQuote?
    /// Sends the quoted transfer, whose ID is the quote's. Throws `PaykitRailError.notSent` only when nothing went out.
    func send(_ quote: UsdtQuote) async throws
    /// The transfer stored under `id`, after checking its execution; nil when the wallet never stored it.
    func transfer(id: String) async throws -> UsdtTransfer?
    func proof(transferId: String, binding: UsdtPaymentProofBinding) async throws -> UsdtPaymentProof?
    func verify(binding: UsdtPaymentProofBinding, proof: UsdtPaymentProof) async throws -> UsdtVerifiedPayment?
}

enum PaykitUsdtRailError: Error {
    case unavailable
}

/// Set once a send reaches its submission, so an error before that proves nothing went out.
final class SubmissionMark: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }
}

/// `PaykitUsdtRail` over the app's `UsdtWalletManager`.
final class PaykitUsdtLiveRail: PaykitUsdtRail, @unchecked Sendable {
    static let shared = PaykitUsdtLiveRail()

    /// Far more than one takes.
    private static let longestRequest: Duration = .seconds(120)
    private static let closingPoll: Duration = .milliseconds(250)

    private let manager: @MainActor () -> UsdtWalletManager?
    private let lock = NSLock()
    private var balance: UInt64?
    /// Weak, so a wallet released at a wipe stops counting, and a new one, even at the same address, is tracked anew.
    private weak var tracked: UsdtWalletManager?

    init(manager: @escaping @MainActor () -> UsdtWalletManager? = { BackupService.shared.usdtWallet }) {
        self.manager = manager
        Task { @MainActor [weak self] in
            guard let self, let wallet = manager() else { return }
            track(wallet)
        }
    }

    /// Mirrors `wallet`'s balance so selection can read it off the main thread.
    @MainActor
    func track(_ wallet: UsdtWalletManager) {
        // A wallet already tracked keeps its one observation.
        guard lock.withLock({ () -> Bool in
            guard tracked !== wallet else { return false }
            tracked = wallet
            return true
        }) else { return }
        observe(wallet)
    }

    @MainActor
    private func observe(_ wallet: UsdtWalletManager) {
        let current = withObservationTracking { wallet.balance } onChange: { [weak self, weak wallet] in
            Task { @MainActor in
                // A wallet no longer tracked stops observing.
                guard let self, let wallet, self.lock.withLock({ self.tracked === wallet }) else { return }
                self.observe(wallet)
            }
        }
        lock.withLock {
            if tracked === wallet {
                balance = current
            }
        }
    }

    func isTurnedOn() -> Bool {
        Env.isUsdtEnabled && UsdtPreference.isEnabled()
    }

    func spendableUnits() -> UInt64? {
        // A released wallet's balance is no one's.
        lock.withLock { tracked == nil ? nil : balance }
    }

    func ownAddress() async throws -> String {
        try await wallet().receiveAddress()
    }

    /// The most a USDT payment of `units` may pay in fees, as the user reviews it: the request names no endpoint before
    /// Paykit picks one, and bitkit-core refuses a quote to the wallet's own address, so it is quoted to a fixed address
    /// that holds no USDT, the costliest kind of recipient.
    func feeCap(units: UInt64) async throws -> UInt64 {
        try await quote(recipient: Self.feeQuoteRecipient, units: units).maximumFee
    }

    static let feeQuoteRecipient = "0x7a3f09c51d2e4b86a0c3e5f7d9b1a2c4e6f80913"

    func quote(recipient: String, units: UInt64) async throws -> UsdtQuote {
        let amount = PaykitBitcoin.decimalString(units: units, digits: Int(PaykitUsdt.fractionDigits))
        return try await wallet().quote(recipient: recipient, amount: amount, destination: .arbitrum)
    }

    func quoted(_ id: String) async -> UsdtQuote? {
        await manager()?.quoted(id)
    }

    func send(_ quote: UsdtQuote) async throws {
        guard !Task.isCancelled else { throw PaykitRailError.notSent("cancelled") }
        let wallet = try await wallet()
        let reachedSubmission = SubmissionMark()
        do {
            let checkRequest = PaykitRailCancellation.submissionCheck()
            // Core prepares the transfer after the last check here, so it gets the end of the request and the quote too.
            let quoteEnd = Date(timeIntervalSince1970: TimeInterval(quote.expiresAt))
            let deadline = min(quoteEnd, PaykitRailCancellation.request?.expiresAt ?? quoteEnd)
            try await wallet.send(
                quote, submissionDeadline: deadline, recheckBeforeSubmission: { try PaykitRailCancellation.check() },
                beforeSubmission: {
                    try checkRequest()
                    reachedSubmission.set()
                }
            )
        } catch let sendError {
            // Refused before the last check passed, such as by a wipe or the cancellation itself: nothing went out.
            guard reachedSubmission.isSet else {
                let isCancelled = PaykitRailCancellation.stoppedBeforeDispatch(sendError) || sendError is CancellationError
                throw PaykitRailError.notSent(isCancelled ? "cancelled" : PaykitWalletService.describe(sendError))
            }
            // Core stores a transfer before it submits it, so none stored means nothing went out.
            let stored: UsdtTransfer?
            do {
                stored = try await wallet.storedTransfer(quote.id)
            } catch {
                throw sendError
            }
            guard stored != nil else { throw PaykitRailError.notSent(PaykitWalletService.describe(sendError)) }
            throw sendError
        }
    }

    func transfer(id: String) async throws -> UsdtTransfer? {
        let wallet = try await wallet()
        // Once, as an open payment is looked up again and again.
        _ = await Self.untilClosing { await wallet.waitForTransfer(id, upTo: .zero) }
        return try await wallet.storedTransfer(id)
    }

    func proof(transferId: String, binding: UsdtPaymentProofBinding) async throws -> UsdtPaymentProof? {
        let wallet = try await wallet()
        return await Self.untilClosing { try? await wallet.paymentProof(quoteId: transferId, binding: binding) } ?? nil
    }

    func verify(binding: UsdtPaymentProofBinding, proof: UsdtPaymentProof) async throws -> UsdtVerifiedPayment? {
        try await wallet().verifyPayment(binding: binding, proof: proof)
    }

    /// Nil once the Paykit wallet closes, as it waits for the lookups: the app's own are cancelled then, but Paykit's are not. The
    /// request itself runs out, and `UsdtWalletManager` counts it until then. One that begins later isn't made.
    private static func untilClosing<T>(_ request: @escaping () async -> T) async -> T? {
        guard !PaykitPaymentWaits.isClosing else { return nil }
        return await withDeadline(until: {
            let end = ContinuousClock.now + longestRequest
            while !PaykitPaymentWaits.isClosing, ContinuousClock.now < end {
                try await Task.sleep(for: closingPoll)
            }
        }, request)
    }

    private func wallet() async throws -> UsdtWalletManager {
        guard let wallet = await manager() else { throw PaykitUsdtRailError.unavailable }
        return wallet
    }
}
