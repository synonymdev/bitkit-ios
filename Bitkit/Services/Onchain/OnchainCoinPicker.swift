import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// Picks the coins of a payment from Savings. The app names them, so bitkit-core's own rule for the coins of dropped
/// payments does not apply to it.
struct OnchainCoinPicker {
    /// How the wallet picks for an amount, among `from` or all coins.
    typealias Select = (_ from: [OnchainOutpoint]?) async throws -> [OnchainUtxo]

    let wallet: any OnchainBackend
    let openPayments: OnchainOpenPayments

    /// - Parameter select: The wallet's choice for the amount and the rate.
    func pick(for payment: OnchainNewPayment, select: Select) async throws -> [OnchainUtxo] {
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
        let others = all.filter { !coins.contains(OnchainOutpoint(txid: $0.txid.lowercased(), vout: $0.vout)) }
        return others.isEmpty || others.count == all.count ? nil : others
    }
}
