import Foundation

/// Reads a payment request as bitkit-core's decoder will, so the app can refuse one before decoding it. bitkit-core
/// decodes a BIP 321 `bitcoin:` URI without an address itself, its amount included.
enum ScannedPaymentRequest {
    private static let bitcoinWithoutAddress = "bitcoin:?"
    private static let requiredParamPrefix = "req-"

    /// Prefixes the app or the decoder removes from the front of a request, besides `bitkit://`.
    private static let decoderWrappers = ["lightning:", "lnurl:", "lnurlw:", "lnurlc:", "lnurlp:"]
    private static let bech32Charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    private static let bech32Generator: [UInt32] = [0x3B6A_57B2, 0x2650_8E6D, 0x1EA1_19FA, 0x3D42_33DD, 0x2A14_62B3]

    /// The `&`-separated fields of a URI's query, split on the literal `?` and `&` as bitkit-core splits them. A
    /// `String` splits on `Character`s, and a combining mark right after a delimiter joins it into a larger character
    /// that no longer matches it.
    nonisolated static func queryFields(_ uri: String) -> [String] {
        let scalars = uri.unicodeScalars
        guard let mark = scalars.firstIndex(of: "?") else { return [] }
        return scalars[scalars.index(after: mark)...].split(separator: "&").map { String(String.UnicodeScalarView($0)) }
    }

    /// Whether `text` starts with `prefix`, compared by Unicode scalar as bitkit-core compares bytes.
    nonisolated static func hasLiteralPrefix(_ text: some StringProtocol, _ prefix: String) -> Bool {
        text.unicodeScalars.starts(with: prefix.unicodeScalars)
    }

    /// `text` without its first `prefix.unicodeScalars.count` scalars.
    nonisolated static func droppingLiteralPrefix(_ text: some StringProtocol, _ prefix: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(prefix.unicodeScalars.count)))
    }

    /// Whether a `bitcoin:` request carries a required (`req-`) parameter. The app does not support any, and
    /// bitkit-core refuses one too; a request from a nearby source that has one is refused before decoding, so it is
    /// not offered or opened at all. The app and the decoder strip wrappers (`bitkit://` and the
    /// Lightning schemes) before decoding, repeatedly in the decoder's case, so every wrapper is removed here and the
    /// request is checked as the `bitcoin:` URI the decoder receives.
    nonisolated static func hasRequiredParameter(_ uri: String) -> Bool {
        let lowercase = decoderInput(uri).lowercased()
        guard hasLiteralPrefix(lowercase, "bitcoin:") else { return false }
        return queryFields(lowercase).contains { hasLiteralPrefix($0, requiredParamPrefix) }
    }

    /// Whether the scanner refuses `uri`: one bitkit-core reads as a `bitcoin:` URI only through its LNURL fallback
    /// (`reachesLnurlFallback`).
    nonisolated static func isRefused(_ uri: String) -> Bool {
        reachesLnurlFallback(uri)
    }

    /// Whether `uri`, as the decoder receives it, is a `bitcoin:` URI without an address whose Lightning request, the
    /// first non-empty `lightning` value as bitkit-core reads it, is missing or not a BOLT11 invoice. The decoder would
    /// resolve an LNURL there over the network. A URI with a segwit fallback (`bc`, `tb`, `bcrt`) does not count: the
    /// decoder reads it as that address, locally.
    nonisolated static func isAddresslessWithoutInvoice(_ uri: String) -> Bool {
        let request = decoderInput(uri)
        guard hasLiteralPrefix(request.lowercased(), bitcoinWithoutAddress), !hasSegwitFallback(request) else { return false }
        guard let lightning = instructions(request).first(where: { $0.key == "lightning" })?.value else { return true }
        return !isBolt11Invoice(lightning)
    }

    /// Whether `uri` names a segwit address in its query (`bc`, `tb`, `bcrt`).
    nonisolated static func hasSegwitFallback(_ uri: String) -> Bool {
        instructions(uri).contains { ["bc", "tb", "bcrt"].contains($0.key) }
    }

    /// The query's non-empty `key=value` fields with lowercase keys. Each is split on its first `=` by Unicode scalar,
    /// as bitkit-core does, keeping an empty key.
    nonisolated static func instructions(_ uri: String) -> [(key: String, value: String)] {
        queryFields(uri).compactMap { field in
            let parts = field.unicodeScalars.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { String(String.UnicodeScalarView($0)) }
            guard parts.count == 2, !parts[1].isEmpty else { return nil }
            return (parts[0].lowercased(), parts[1])
        }
    }

    /// The text bitkit-core's decoder reads the request type from, given `text` as passed to it: it trims, drops one
    /// `lightning:` without trimming again, and while the rest starts with `bitkit://` deletes every `bitkit://` and
    /// starts over.
    nonisolated static func decoderDispatchInput(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasLiteralPrefix(value.lowercased(), "lightning:") {
            value = droppingLiteralPrefix(value, "lightning:")
        }
        guard value.hasPrefix("bitkit://") else { return value }
        return decoderDispatchInput(value.replacingOccurrences(of: "bitkit://", with: ""))
    }

    /// Whether bitkit-core reads `text`, as passed to its decoder, as a `bitcoin:` URI only through its LNURL fallback,
    /// which resolves the URI's LNURL over the network and drops its other fields. A space after a nested wrapper
    /// does it, as in `lightning: bitcoin:…?lightning=lnurl…`.
    nonisolated static func reachesLnurlFallback(_ text: String) -> Bool {
        let input = decoderDispatchInput(text)
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return !hasLiteralPrefix(input.lowercased(), "bitcoin:") && hasLiteralPrefix(trimmed.lowercased(), "bitcoin:")
    }

    /// Whether `uri`, as the decoder receives it, is a `bitcoin:` URI without an address.
    nonisolated static func isAddressless(_ uri: String) -> Bool {
        hasLiteralPrefix(decoderInput(uri).lowercased(), bitcoinWithoutAddress)
    }

    /// `uri` as the decoder receives it. The app and the decoder strip the Lightning wrappers from the front. While
    /// the text starts with `bitkit://`, the decoder deletes every `bitkit://` in it, which can turn a key into `req-`,
    /// and decodes again. Its deletion is case-sensitive, so it runs on the text as read.
    nonisolated static func decoderInput(_ uri: String) -> String {
        var text = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            let lowercaseText = text.lowercased()
            if let wrapper = decoderWrappers.first(where: { hasLiteralPrefix(lowercaseText, $0) }) {
                text = droppingLiteralPrefix(text, wrapper).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if text.hasPrefix("bitkit://") {
                text = text.replacingOccurrences(of: "bitkit://", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        return text
    }

    /// Whether nothing but Lightning can pay `input`, told before decoding it: a BOLT11 invoice, an LNURL or a Lightning
    /// address. A `bitcoin:` link never counts, whatever it carries.
    nonisolated static func isPaidByLightningOnly(_ input: String) -> Bool {
        isBolt11Invoice(input) || input.lowercased().hasPrefix("lnurl1")
            || input.range(of: ClipboardPromptValidator.lightningAddressPattern, options: .regularExpression) != nil
    }

    /// Whether `value` is a BOLT11 invoice for a network the decoder reads as one (`lnbc`, `lnbcrt`, `lntb`,
    /// `lntbs`): its human-readable part is the network and an optional amount, and its bech32 checksum holds. Checked
    /// without the decoder, which would resolve a Lightning address such as `lnbc@example.com` over the network.
    nonisolated static func isBolt11Invoice(_ value: some StringProtocol) -> Bool {
        let lowercase = value.lowercased()
        guard let separator = lowercase.lastIndex(of: "1") else { return false }
        let hrp = lowercase[..<separator]
        let network = ["lnbcrt", "lntbs", "lnbc", "lntb"].first { hrp.hasPrefix($0) }
        guard let network else { return false }
        var amount = hrp.dropFirst(network.count)
        if let last = amount.last, "munp".contains(last) {
            amount = amount.dropLast()
        }
        guard amount.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        let data = lowercase[lowercase.index(after: separator)...].compactMap { bech32Charset.firstIndex(of: $0) }
        guard data.count >= 6, data.count == lowercase.distance(from: separator, to: lowercase.endIndex) - 1 else {
            return false
        }
        let hrpBytes = hrp.unicodeScalars.map { UInt32($0.value) }
        let values = hrpBytes.map { $0 >> 5 } + [0] + hrpBytes.map { $0 & 31 } + data.map { UInt32($0) }
        var checksum: UInt32 = 1
        for value in values {
            let top = checksum >> 25
            checksum = (checksum & 0x1FFFFFF) << 5 ^ value
            for (bit, generator) in bech32Generator.enumerated() where (top >> bit) & 1 == 1 {
                checksum ^= generator
            }
        }
        return checksum == 1
    }
}
