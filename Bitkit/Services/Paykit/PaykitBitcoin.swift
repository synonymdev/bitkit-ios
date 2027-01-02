import BitkitCore
import CryptoKit
import Foundation
import LDKNode
import Paykit

/// Bitcoin amounts, endpoint identifiers and proofs as Paykit names them (Payment Endpoint Identifier table version 1).
enum PaykitBitcoin {
    static let asset = "btc"
    static let lightningBolt11 = "btc-lightning-bolt11"
    static let lightningLnurl = "btc-lightning-lnurl"
    static let lightningFractionDigits: UInt32 = 11
    static let onchainFractionDigits: UInt32 = 8

    /// The on-chain identifiers of `network`, in the order the wallet prefers to pay them.
    static func onchainIdentifiers(network: LDKNode.Network = Env.network) -> [String] {
        ["p2wpkh", "p2tr", "p2sh", "p2pkh"].map { "btc-\(networkSegment(network))-\($0)" }
    }

    static func isOnchain(_ identifier: String, network: LDKNode.Network = Env.network) -> Bool {
        onchainIdentifiers(network: network).contains(identifier)
    }

    static func isLightning(_ identifier: String) -> Bool {
        identifier == lightningBolt11 || identifier == lightningLnurl
    }

    /// The identifier of an on-chain `address` of `network`, read from its prefix; nil for one Paykit doesn't name. For the
    /// wallet's own addresses: an address someone else sent goes through `isAddress`.
    static func onchainIdentifier(address: String, network: LDKNode.Network = Env.network) -> String? {
        let lower = address.lowercased()
        let kind: String? = if lower.hasPrefix("bc1q") || lower.hasPrefix("tb1q") || lower.hasPrefix("bcrt1q") {
            "p2wpkh"
        } else if lower.hasPrefix("bc1p") || lower.hasPrefix("tb1p") || lower.hasPrefix("bcrt1p") {
            "p2tr"
        } else if address.hasPrefix("3") || address.hasPrefix("2") {
            "p2sh"
        } else if address.hasPrefix("1") || address.hasPrefix("m") || address.hasPrefix("n") {
            "p2pkh"
        } else {
            nil
        }
        return kind.map { "btc-\(networkSegment(network))-\($0)" }
    }

    /// Whether `payload` is a bitcoin address of `network` of the kind `identifier` names, as an on-chain endpoint's must be.
    static func isAddress(_ payload: String, of identifier: String, network: LDKNode.Network = Env.network) -> Bool {
        guard let validation = try? BitkitCore.validateBitcoinAddress(address: payload) else { return false }
        let addressNetwork = NetworkValidationHelper.convertNetworkType(validation.network)
        // Signet shares testnet's prefixes, so bitkit-core reads its addresses as testnet ones.
        guard !NetworkValidationHelper.isNetworkMismatch(addressNetwork: addressNetwork, currentNetwork: network) ||
            network == .signet && addressNetwork == .testnet,
            // An address of no kind an endpoint names, such as P2WSH, is never one.
            let kind = kind(ofValid: payload, network: network)
        else { return false }
        return identifier == "btc-\(networkSegment(network))-\(kind)"
    }

    /// The kind of an address already validated for `network`. A bech32 address must name that network exactly, since the
    /// base58 testnet prefixes also serve signet and regtest; its kind comes from its witness version and program length
    /// (a 20-byte P2WPKH program is 39 characters with version and checksum, a 32-byte one 59), not from bitkit-core's
    /// reading of the prefix.
    private static func kind(ofValid address: String, network: LDKNode.Network) -> String? {
        let lower = address.lowercased()
        let prefix = bech32Prefix(network) + "1"
        if lower.hasPrefix(prefix) {
            let data = lower.dropFirst(prefix.count)
            switch (data.first, data.count) {
            case ("q", 39): return "p2wpkh"
            case ("p", 59): return "p2tr"
            default: return nil
            }
        }
        switch address.first {
        case "1", "m", "n": return "p2pkh"
        case "3", "2": return "p2sh"
        default: return nil
        }
    }

    private static func bech32Prefix(_ network: LDKNode.Network) -> String {
        switch network {
        case .bitcoin: "bc"
        case .testnet, .signet: "tb"
        case .regtest: "bcrt"
        }
    }

    /// Every endpoint the wallet pays, each with the fraction digits its rail carries. A bitcoin payment doesn't show who
    /// made it.
    static func endpointSupport(network: LDKNode.Network = Env.network) -> [EndpointSupport] {
        [
            EndpointSupport(identifier: lightningBolt11, fractionDigits: lightningFractionDigits, statesPayer: false),
            EndpointSupport(identifier: lightningLnurl, fractionDigits: lightningFractionDigits, statesPayer: false),
        ] + onchainIdentifiers(network: network).map {
            EndpointSupport(identifier: $0, fractionDigits: onchainFractionDigits, statesPayer: false)
        }
    }

    private static func networkSegment(_ network: LDKNode.Network) -> String {
        switch network {
        case .bitcoin: "bitcoin"
        case .testnet: "testnet"
        case .signet: "signet"
        case .regtest: "regtest"
        }
    }

    // MARK: Amounts

    /// `sats` as a Paykit amount.
    static func amount(sats: UInt64) -> Amount {
        Amount(asset: asset, value: decimalString(units: sats, digits: 8))
    }

    /// The exact whole sats of a bitcoin `amount`; nil for another asset, a fraction of a sat or a malformed value.
    static func sats(_ amount: Amount) -> UInt64? {
        msats(amount).flatMap { $0 % 1000 == 0 ? $0 / 1000 : nil }
    }

    /// The exact millisats of a bitcoin `amount`; nil for another asset, a fraction of a millisat or a malformed value.
    static func msats(_ amount: Amount) -> UInt64? {
        guard amount.asset == asset else { return nil }
        return units(amount.value, digits: 11)
    }

    /// The whole sats `amount` pays, rounded up, for a rail that pays only whole sats.
    static func satsRoundedUp(_ amount: Amount) -> UInt64? {
        msats(amount).map(satsRoundedUp(msats:))
    }

    /// Whole sats for `msats`, rounded up without overflowing at the largest amounts.
    static func satsRoundedUp(msats: UInt64) -> UInt64 {
        msats / 1000 + (msats % 1000 == 0 ? 0 : 1)
    }

    /// The most an automatic payment of `sats` may pay in fees: 1 % of its amount or 5 sats, whichever is higher.
    static func automaticFeeCapMsats(sats: UInt64) -> UInt64 {
        max(sats * 10, 5000)
    }

    /// The integer count of 10^-`digits` units in a plain decimal string; nil when it has more fraction digits or overflows.
    static func units(_ value: String, digits: Int) -> UInt64? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(parts.count), let whole = parts.first, !whole.isEmpty,
              whole.allSatisfy(\.isASCII), whole.allSatisfy(\.isNumber)
        else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard parts.count == 1 || !fraction.isEmpty, fraction.allSatisfy(\.isASCII), fraction.allSatisfy(\.isNumber),
              fraction.count <= digits || fraction.dropFirst(digits).allSatisfy({ $0 == "0" })
        else { return nil }
        let padded = String((fraction + String(repeating: "0", count: digits)).prefix(digits))
        guard let wholeUnits = UInt64(whole), let fractionUnits = UInt64(padded.isEmpty ? "0" : padded) else { return nil }
        var scale: UInt64 = 1
        for _ in 0 ..< digits {
            scale *= 10
        }
        let (product, overflow) = wholeUnits.multipliedReportingOverflow(by: scale)
        let (sum, sumOverflow) = product.addingReportingOverflow(fractionUnits)
        return overflow || sumOverflow ? nil : sum
    }

    static func decimalString(units: UInt64, digits: Int) -> String {
        let text = String(units)
        guard digits > 0 else { return text }
        let padded = String(repeating: "0", count: max(0, digits + 1 - text.count)) + text
        let whole = padded.dropLast(digits)
        let fraction = padded.suffix(digits).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
        return fraction.isEmpty ? String(whole) : "\(whole).\(fraction)"
    }

    // MARK: Proofs

    /// The proof a bitcoin payment carries in `paykit.payment_proof` (Paykit wire 4.11). Its `type` names the profile, and
    /// all hex is lowercase. A Lightning payment is named by its preimage; an on-chain one by the script of the address it
    /// paid, since each address is given to one payer for one payment and a fee bump changes the transaction.
    enum Proof: Codable, Equatable {
        static let lightningType = "bitcoin-bolt11-preimage"
        static let onchainType = "bitcoin-onchain-script"

        case lightning(preimage: String)
        /// `txid` only hints at a transaction that paid the script: it may be out of date, so it isn't read from a proof.
        case onchain(script: String, txid: String?)

        private enum CodingKeys: String, CodingKey {
            case type, data, script, txid
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            switch try fields.decode(String.self, forKey: .type) {
            case Self.lightningType:
                let preimage = try fields.decode(String.self, forKey: .data)
                guard preimage.count == 64, preimage == preimage.lowercased(), Data(hex: preimage) != nil else {
                    throw Swift.DecodingError.dataCorruptedError(forKey: .data, in: fields, debugDescription: "not a preimage")
                }
                self = .lightning(preimage: preimage)
            case Self.onchainType:
                let script = try fields.decode(String.self, forKey: .script)
                guard !script.isEmpty, script == script.lowercased(), Data(hex: script) != nil else {
                    throw Swift.DecodingError.dataCorruptedError(forKey: .script, in: fields, debugDescription: "not a script")
                }
                self = .onchain(script: script, txid: nil)
            default:
                throw Swift.DecodingError.dataCorruptedError(forKey: .type, in: fields, debugDescription: "unknown proof")
            }
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .lightning(preimage):
                try fields.encode(Self.lightningType, forKey: .type)
                try fields.encode(preimage.lowercased(), forKey: .data)
            case let .onchain(script, txid):
                try fields.encode(Self.onchainType, forKey: .type)
                try fields.encode(script.lowercased(), forKey: .script)
                try fields.encodeIfPresent(txid?.lowercased(), forKey: .txid)
            }
        }

        var json: Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return (try? encoder.encode(self)) ?? Data()
        }

        init?(json: Data) {
            guard let proof = try? JSONDecoder().decode(Proof.self, from: json) else { return nil }
            self = proof
        }

        /// Whether the proof is of the form `identifier` names: a preimage, or the script of an address of that kind on any
        /// network. One for another endpoint names no settlement and proves nothing.
        func isForEndpoint(_ identifier: String) -> Bool {
            guard case let .onchain(script, _) = self else { return PaykitBitcoin.isLightning(identifier) }
            let networks: [LDKNode.Network] = [.bitcoin, .testnet, .signet, .regtest]
            guard networks.contains(where: { PaykitBitcoin.isOnchain(identifier, network: $0) }) else { return false }
            switch identifier.split(separator: "-").last {
            case "p2wpkh": return script.count == 44 && script.hasPrefix("0014")
            case "p2tr": return script.count == 68 && script.hasPrefix("5120")
            case "p2sh": return script.count == 46 && script.hasPrefix("a914") && script.hasSuffix("87")
            default: return script.count == 50 && script.hasPrefix("76a914") && script.hasSuffix("88ac")
            }
        }

        /// The settlement the proof names: the payment hash of a preimage, the script an on-chain payment paid. Every
        /// proof of a payment to one script names the same ID, whatever its transaction.
        var settlementId: Data? {
            switch self {
            case let .lightning(preimage): Data(hex: preimage).map { Data(SHA256.hash(data: $0)) }
            case let .onchain(script, _): Data(hex: script).map { Data([0x01]) + $0 }
            }
        }
    }
}

private extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            // `UInt8(_:radix:)` alone would take a sign.
            guard hex[index ..< next].allSatisfy(\.isHexDigit), let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
