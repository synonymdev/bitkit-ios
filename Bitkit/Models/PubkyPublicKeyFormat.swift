import Foundation

enum PubkyPublicKeyFormat {
    private static let prefix = "pubky"
    private static let rawKeyLength = 52
    private static let alphabet = Array("ybndrfg8ejkmcpqxot1uwisza345h769")
    private static let allowedCharacters = Set(alphabet)

    static let maximumInputLength = prefix.count + rawKeyLength

    /// `data` in z-base32, as Pubky writes a public key and the Dispatch an App ID.
    static func zBase32(_ data: Data) -> String {
        let bits = data.flatMap { byte in (0 ..< 8).reversed().map { Int(byte >> $0 & 1) } }
        return String(stride(from: 0, to: bits.count, by: 5).map { start in
            let group = bits[start ..< min(start + 5, bits.count)]
            return alphabet[group.reduce(0) { $0 << 1 | $1 } << (5 - group.count)]
        })
    }

    static func bounded(_ input: String) -> String {
        String(input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(maximumInputLength))
    }

    static func normalized(_ input: String) -> String? {
        let boundedInput = bounded(input)
        let rawKey = boundedInput.hasPrefix(prefix) ? String(boundedInput.dropFirst(prefix.count)) : boundedInput

        guard rawKey.count == rawKeyLength, rawKey.allSatisfy({ allowedCharacters.contains($0) }) else {
            return nil
        }

        return "\(prefix)\(rawKey)"
    }

    static func matches(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = lhs.flatMap(normalized),
              let rhs = rhs.flatMap(normalized)
        else {
            return false
        }

        return lhs == rhs
    }

    static func redacted(_ input: String) -> String {
        let value = normalized(input) ?? input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count > 12 else {
            return value
        }

        return "\(value.prefix(12))..."
    }

    static func displayTruncated(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKey = trimmed.lowercased().hasPrefix(prefix) ? String(trimmed.dropFirst(prefix.count)) : trimmed
        guard rawKey.count > 10 else { return rawKey }

        return "\(rawKey.prefix(4))...\(rawKey.suffix(4))"
    }
}
