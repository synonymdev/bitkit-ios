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

    /// What an input field keeps of `input`: all of it, spaces too, as a space dropped while typing would join a key cut short
    /// with the next word. Only longer text is cut. That shows as "…", so it never turns into a key.
    static func bounded(_ input: String) -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > maximumInputLength ? "\(text.prefix(maximumInputLength))…" : input
    }

    /// The key a user typed, pasted, scanned or opened as a link, with the prefix. A prefixed key cut to 52 characters looks like a
    /// bare key that starts with "pubky", so both are refused: read as a bare key, the cut one would be another person's. About 1 in
    /// 33 million keys start so, and they work with the prefix.
    static func normalizedInput(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count != rawKeyLength || !text.lowercased().hasPrefix(prefix) else { return nil }
        return normalized(text)
    }

    /// `key` with the prefix, for one the app holds or got from Pubky Ring, a server or a library. It is whole, so its length tells
    /// whether it is bare. Use `normalizedInput` for text from a user.
    static func normalized(_ key: String) -> String? {
        let rawKey = bare(key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())

        guard rawKey.count == rawKeyLength, rawKey.allSatisfy({ allowedCharacters.contains($0) }) else {
            return nil
        }

        return "\(prefix)\(rawKey)"
    }

    /// `key`, a whole one as for `normalized`, without the prefix.
    static func bare(_ key: String) -> String {
        key.count != rawKeyLength && key.lowercased().hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
    }

    /// `input` as Pubky writes its key. The last of the 52 characters carries one bit of the key, and its other four are unused.
    private static func canonicalized(_ input: String) -> String? {
        guard let key = normalized(input), let last = key.last.flatMap({ alphabet.firstIndex(of: $0) }) else { return nil }
        return "\(key.dropLast())\(alphabet[last & 0b10000])"
    }

    /// Whether both name the same key, whatever case, prefix or unused bits each was written with. Both are whole keys, as for
    /// `normalized`.
    static func matches(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = lhs.flatMap(canonicalized),
              let rhs = rhs.flatMap(canonicalized)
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
        let rawKey = bare(input.trimmingCharacters(in: .whitespacesAndNewlines))
        guard rawKey.count > 10 else { return rawKey }

        return "\(rawKey.prefix(4))...\(rawKey.suffix(4))"
    }
}
