import BitkitCore

extension BitkitCore.PaykitAmount {
    /// The asset segment of bitcoin Payment Endpoint Identifiers.
    private static let btcAsset = "btc"

    /// `sats` as bitkit-core's Paykit router reads a bitcoin amount: 8 decimals, so its smallest unit is the sat.
    static func sats(_ sats: UInt64) -> BitkitCore.PaykitAmount {
        BitkitCore.PaykitAmount(asset: btcAsset, decimals: 8, atomic: sats)
    }

    /// The sats this amount holds; the app quotes and routes only bitcoin, so another asset is a bug.
    var sats: UInt64 {
        precondition(asset == Self.btcAsset && decimals == 8, "Expected a bitcoin amount, got '\(asset)' (\(decimals))")
        return atomic
    }
}

extension BitkitCore.ServiceRouteLeg {
    var deliveredSat: UInt64 {
        delivered.sats
    }

    var debitSat: UInt64 {
        debit.sats
    }
}

extension BitkitCore.PaykitBalance {
    /// What the wallet can spend, as the router's balances: sats on Lightning and on `network`'s on-chain rail, the
    /// middle segment of the identifiers each pays.
    static func sats(lightning: UInt64, onchain: UInt64, network: BitkitCore.Network) -> [BitkitCore.PaykitBalance] {
        [
            BitkitCore.PaykitBalance(rail: "lightning", amount: .sats(lightning)),
            BitkitCore.PaykitBalance(rail: network.onchainRail, amount: .sats(onchain)),
        ]
    }
}

private extension BitkitCore.Network {
    var onchainRail: String {
        switch self {
        case .bitcoin: "bitcoin"
        case .testnet, .testnet4: "testnet"
        case .signet: "signet"
        case .regtest: "regtest"
        }
    }
}
