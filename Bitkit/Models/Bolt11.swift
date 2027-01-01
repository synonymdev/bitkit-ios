import BitkitCore
import Foundation

/// What the app reads from a BOLT11 invoice. bitkit-core's `decode` checks the invoice and its signature. It rounds the
/// amount up to whole sats, and also accepts URIs, LNURLs and mixed-case invoices.
struct Bolt11: Equatable {
    /// Lower-case hex.
    let paymentHash: String
    /// Nil for an invoice without an amount.
    let amountMsat: UInt64?
    let network: Network
    /// In seconds since 1970.
    let createdAt: UInt64
    /// In seconds since 1970, `Int.max` for an expiry past it.
    let expiresAt: Int

    /// Throws when `invoice` is not a bare, correctly signed BOLT11 invoice. An expired one is accepted. Needs no network:
    /// the text is checked before `decode`, which would look up an LNURL or a Lightning address.
    static func parse(_ invoice: String) async throws -> Bolt11 {
        // Some characters outside ASCII, such as the Kelvin sign, become a valid letter in lower case
        guard invoice.utf8.allSatisfy({ $0 < 0x80 }), invoice == invoice.lowercased() || invoice == invoice.uppercased(),
              ScannedPaymentRequest.isBolt11Invoice(invoice)
        else { throw InvalidBolt11() }
        let bare = invoice.lowercased()
        guard case let .lightning(decoded) = try? await decode(invoice: bare) else {
            try Task.checkCancellation()
            throw InvalidBolt11()
        }
        let network: Network = switch decoded.networkType {
        case .bitcoin: .bitcoin
        case .testnet: .testnet
        case .signet: .signet
        case .regtest: .regtest
        }
        return try Bolt11(
            paymentHash: decoded.paymentHash.hex,
            amountMsat: amountMsat(ofBareInvoice: bare, roundedUpSats: decoded.amountSatoshis),
            network: network,
            createdAt: decoded.timestampSeconds,
            expiresAt: Int(clamping: min(decoded.timestampSeconds, .max - decoded.expirySeconds) + decoded.expirySeconds)
        )
    }

    /// The exact amount in the prefix of a lower-case invoice, nil without one. Throws when it can't be read, is zero, or
    /// isn't the one bitkit-core read, which it rounds up to `roundedUpSats` and gives as 0 when there is none.
    static func amountMsat(ofBareInvoice invoice: String, roundedUpSats: UInt64) throws -> UInt64? {
        let amountMsat = try amountMsat(ofBareInvoice: invoice)
        guard let amountMsat else {
            guard roundedUpSats == 0 else { throw InvalidBolt11() }
            return nil
        }
        guard amountMsat > 0, amountMsat / 1000 + (amountMsat % 1000 == 0 ? 0 : 1) == roundedUpSats else { throw InvalidBolt11() }
        return amountMsat
    }

    private static func amountMsat(ofBareInvoice invoice: String) throws -> UInt64? {
        guard let separator = invoice.lastIndex(of: "1"),
              let network = ["lnbcrt", "lntbs", "lnbc", "lntb"].first(where: { invoice[..<separator].hasPrefix($0) })
        else { throw InvalidBolt11() }
        let amount = invoice[..<separator].dropFirst(network.count)
        guard let unit = amount.last else { return nil }
        let msatPerUnit: [Character: UInt64] = ["m": 100_000_000, "u": 100_000, "n": 100]
        let digits = unit.isNumber ? amount : amount.dropLast()
        guard digits.allSatisfy({ ("0" ... "9").contains($0) }), let number = UInt64(digits) else { throw InvalidBolt11() }
        if unit == "p" {
            // A tenth of a millisatoshi
            guard number % 10 == 0 else { throw InvalidBolt11() }
            return number / 10
        }
        guard let msat = unit.isNumber ? 100_000_000_000 : msatPerUnit[unit] else { throw InvalidBolt11() }
        let (total, overflow) = number.multipliedReportingOverflow(by: msat)
        guard !overflow else { throw InvalidBolt11() }
        return total
    }
}

/// The text is no invoice `Bolt11` can read, so nothing was paid with it.
struct InvalidBolt11: LocalizedError {
    var errorDescription: String? {
        "Invalid invoice"
    }
}
