import BitkitCore
import CryptoKit
import Foundation

struct ClipboardPromptHistory {
    private struct Observation: Codable {
        let changeCount: Int
        let digest: String?
        let launchID: UUID?
    }

    private static let storageKey = "lastInspectedClipboard"
    private static let currentLaunchID = UUID()
    private let defaults: UserDefaults
    private let launchID: UUID

    init(defaults: UserDefaults = .standard, launchID: UUID? = nil) {
        self.defaults = defaults
        self.launchID = launchID ?? Self.currentLaunchID
    }

    func shouldInspect(changeCount: Int) -> Bool {
        guard let observation else { return true }
        return observation.launchID != launchID || observation.changeCount != changeCount
    }

    func recordInspection(changeCount: Int, supportedValue: String?) -> Bool {
        let previous = observation
        let digest = supportedValue.map { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() }
        let shouldOffer = previous.map { changeCount > $0.changeCount || digest != $0.digest } ?? true

        if let encoded = try? JSONEncoder().encode(Observation(changeCount: changeCount, digest: digest, launchID: launchID)) {
            defaults.set(encoded, forKey: Self.storageKey)
        }

        return shouldOffer
    }

    private var observation: Observation? {
        guard let data = defaults.data(forKey: Self.storageKey) else { return nil }
        return try? JSONDecoder().decode(Observation.self, from: data)
    }
}

enum ClipboardPromptValidator {
    // Mirrors bitkit-core's LNURL_ADDRESS_REGEX and Scanner::find_lnurl, whose matches can trigger network resolution.
    private static let lightningAddressPattern = #"^[a-z0-9._-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$"#
    private static let lnurlPattern = #"^(?:(http[^\n]*|bitcoin:[^\n]*)[&?]lightning=|lightning:)?(lnurl1[02-9ac-hj-np-z]+)"#

    static func isSupportedURI(
        _ uri: String,
        ownPublicKey: String?,
        contacts: [PubkyContact],
        isUsdtEnabled: Bool = Env.isUsdtEnabled && UsdtPreference.isEnabled(),
        decodeURI: (String) async -> Bool = { await (try? ScanPaymentOperations.decodeScanned($0)) != nil }
    ) async -> Bool {
        if !isUsdtEnabled, (try? usdtParsePaymentRequest(value: uri.trimmingCharacters(in: .whitespacesAndNewlines))) != nil {
            return false
        }
        do {
            if try resolveUsdtPaymentRoute(input: uri, isEnabled: isUsdtEnabled) != nil {
                return true
            }
        } catch {
            return false
        }
        if resolvePastedPubkyRoute(input: uri, ownPublicKey: ownPublicKey, contacts: contacts) != nil {
            return true
        }
        if SamRockSetupRequest.parse(uri) != nil {
            return true
        }
        if PaykitFeatureFlags.isUIEnabled,
           PubkyAuthRequest.isProtocolURL(uri),
           (try? PubkyAuthRequest.parse(url: uri)) != nil
        {
            return true
        }

        // Checked on the text the decoder reads, after every wrapper it strips.
        if resolvesAddresslessLnurl(ScannedPaymentRequest.decoderInput(uri)) {
            return true
        }
        let normalized = uri.removingLightningSchemes()
        // Only recognize these shapes here: fetching remote metadata must wait for the user's OK tap.
        if requiresNetworkResolution(normalized) {
            return true
        }
        return await decodeURI(normalized)
    }

    private static func requiresNetworkResolution(_ uri: String) -> Bool {
        var payload = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.hasPrefix("lightning:") {
            payload.removeFirst("lightning:".count)
        }
        while payload.hasPrefix("bitkit://") {
            payload = payload.replacingOccurrences(of: "bitkit://", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if payload.hasPrefix("lightning:") {
                payload.removeFirst("lightning:".count)
            }
        }
        payload = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        // Core validates a BIP21 URI with an address locally, including any optional Lightning metadata.
        if payload.lowercased().hasPrefix("bitcoin:") {
            return false
        }
        return payload.lowercased().range(of: lnurlPattern, options: .regularExpression) != nil
            || payload.range(of: lightningAddressPattern, options: .regularExpression) != nil
    }

    /// Whether bitkit-core resolves `uri`, a `bitcoin:` URI, over the network: one without an address and without a
    /// segwit fallback (`bc`, `tb`, `bcrt`), whose `lightning` value is an LNURL. A request the scanner refuses is left
    /// to the decoder, which refuses it without a network call.
    private static func resolvesAddresslessLnurl(_ uri: String) -> Bool {
        guard ScannedPaymentRequest.hasLiteralPrefix(uri.lowercased(), "bitcoin:?"), !ScannedPaymentRequest.isRefused(uri) else {
            return false
        }
        let instructions = ScannedPaymentRequest.queryFields(uri).compactMap { field -> (key: String, value: String)? in
            // Split on the first `=` by Unicode scalar, as bitkit-core does, keeping an empty key.
            let parts = field.unicodeScalars.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { String(String.UnicodeScalarView($0)) }
            guard parts.count == 2, !parts[1].isEmpty else { return nil }
            return (parts[0].lowercased(), parts[1])
        }
        guard !instructions.contains(where: { ["bc", "tb", "bcrt"].contains($0.key) }) else { return false }
        return instructions.first { $0.key == "lightning" }?.value.lowercased().hasPrefix("lnurl") == true
    }
}
