import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// Picks the coins of a payment from Savings. The app names them, so bitkit-core's own rule for the coins of dropped
/// payments does not apply to it.
struct OnchainCoinPicker {
    /// How the wallet picks for an amount, among `from` or all coins.
    typealias Select = (_ from: [OnchainOutpoint]?) async throws -> [OnchainUtxo]

    let wallet: any OnchainBackend
    let openPayments: OnchainOpenPayments

    /// - Parameters:
    ///   - price: The fee of the payment with these coins at the rate.
    ///   - select: The wallet's choice for the amount and the rate.
    func pick(for payment: OnchainNewPayment, price: ([OnchainOutpoint]) async throws -> UInt64, select: Select) async throws -> [OnchainUtxo] {
        if let coins = try await coinsReplacing(payment, price: price) {
            return coins
        }
        if let others = await coinsBesidesDropped(payment) {
            do {
                return try await select(others)
            } catch {
                // They do not cover the amount and its fee, or one was spent meanwhile
                guard !Task.isCancelled, !(error is CancellationError) else { throw CancellationError() }
            }
        }
        // The wallet leaves out what it could not spend; coins that are named it has to spend
        return try await select(nil)
    }

    /// The spendable coins of the dropped payments to the same person whatever they cost, then confirmed coins, then the
    /// others, as many as the amount and its fee need. A node that still has the replaced payment refuses one with an
    /// unconfirmed coin that was not in it. Nil when the payment that is asked about cannot be replaced, and when all coins
    /// together do not pay for this one.
    private func coinsReplacing(
        _ payment: OnchainNewPayment, price: ([OnchainOutpoint]) async throws -> UInt64
    ) async throws -> [OnchainUtxo]? {
        var payment = payment
        payment.isFromSavings = true
        let replaceable = await openPayments.replaceable(by: payment)
        guard let asked = replaceable.first, let all = try? await wallet.spendableOutputs() else { return nil }
        let spendable = Set(all.map(\.outpoint.lowercased))
        guard asked.isReplaced(by: spendable) else { return nil }
        let named = replaceable.filter { $0.isReplaced(by: spendable) }.reduce(into: Set<OnchainOutpoint>()) { $0.formUnion($1.coins) }

        var coins = all.filter { named.contains($0.outpoint.lowercased) }
        let others = all.filter { !named.contains($0.outpoint.lowercased) }.sorted { $0.valueSats > $1.valueSats }
        var more = others.filter(\.isConfirmed) + others.filter { !$0.isConfirmed }
        do {
            while try await !covers(coins, price: price) {
                guard !more.isEmpty else { return nil }
                coins.append(more.removeFirst())
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { throw CancellationError() }
            Logger.warn("Failed to price a replacing payment: \(OnchainWalletService.redacted(error))", context: "OnchainCoinPicker")
            return nil
        }
        return coins
    }

    private func covers(_ coins: [OnchainUtxo], price: ([OnchainOutpoint]) async throws -> UInt64) async throws -> Bool {
        do {
            _ = try await price(coins.map(\.outpoint))
            return true
        } catch {
            switch OnchainError.of(error)?.kind {
            // The amount fits, only the rate has to be higher
            case .replacementFeeTooLow, .feeRateTooLow: return true
            case .insufficientFunds, .coinsNotWorthFee: return false
            default: throw error
            }
        }
    }

    /// The spendable coins without those of a dropped payment, which can be sent again only while it has them. Nil when
    /// there is none to leave out, when the coins cannot be read, and when `payment` goes to the address that one pays:
    /// bitkit-core then takes only a payment that spends one of its coins.
    private func coinsBesidesDropped(_ payment: OnchainNewPayment) async -> [OnchainOutpoint]? {
        var coins: Set<OnchainOutpoint> = []
        for dropped in await openPayments.known() where dropped.state == .dropped {
            guard let own = await openPayments.coins(of: dropped.txid), await !openPayments.recipient(of: dropped).isAt(payment.address)
            else { return nil }
            coins.formUnion(own)
        }
        guard !coins.isEmpty, let all = try? await wallet.spendableOutputs().map(\.outpoint) else { return nil }
        let others = all.filter { !coins.contains($0.lowercased) }
        return others.isEmpty || others.count == all.count ? nil : others
    }
}
