import LDKNode

/// What the app reads from a BOLT11 invoice beyond bitkit-core's `decode`, which rounds the amount up to whole sats,
/// gives no route hints, and also accepts URIs, LNURLs and mixed-case invoices.
struct Bolt11: Equatable {
    let paymentHash: String
    /// Nil for an invoice without an amount.
    let amountMsat: UInt64?
    /// Nil for a simnet invoice.
    let network: Network?
    let hasRouteHints: Bool

    /// Throws when `invoice` is not a bare, correctly signed BOLT11 invoice. An expired one is accepted.
    static func parse(_ invoice: String) throws -> Bolt11 {
        let parsed = try Bolt11Invoice.fromStr(invoiceStr: invoice)
        let network: Network? = switch parsed.currency() {
        case .bitcoin: .bitcoin
        case .bitcoinTestnet: .testnet
        case .signet: .signet
        case .regtest: .regtest
        case .simnet: nil
        }
        return Bolt11(
            paymentHash: parsed.paymentHash(),
            amountMsat: parsed.amountMilliSatoshis(),
            network: network,
            hasRouteHints: parsed.routeHints().contains { !$0.isEmpty }
        )
    }
}
