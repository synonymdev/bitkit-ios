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

    private static let singletonKeys: Set = ["amount", "label", "message", "pop"]
    /// A decimal BTC amount above zero, in whole millisatoshis. Possessive, so a long run of zeros stays cheap.
    private static let positiveAmountPattern = #"^(?=.*[1-9])0*+[0-9]{0,8}+(\.[0-9]{0,11}+0*+)?\z"#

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

        // Only recognize these shapes here, on the text the decoder reads the request type from once OK hands it the
        // stripped text: fetching remote metadata must wait for the user's OK tap.
        let normalized = uri.removingLightningSchemes()
        guard !ScannedPaymentRequest.isRefused(normalized) else { return false }
        let payload = ScannedPaymentRequest.decoderDispatchInput(normalized)
        if resolvesAddresslessLnurl(payload) {
            return !hasRefusedField(payload)
        }
        if requiresNetworkResolution(payload) {
            return true
        }
        return await decodeURI(normalized)
    }

    private static func requiresNetworkResolution(_ payload: String) -> Bool {
        // Core validates a BIP21 URI with an address locally, including any optional Lightning metadata, and decodes
        // text it reads as an invoice locally.
        let lowercased = payload.lowercased()
        if ["bitcoin:", "lightning:", "lntb", "lnbc"].contains(where: { lowercased.hasPrefix($0) }) {
            return false
        }
        // Core's LNURL check reads the text trimmed, its Lightning address check as it is.
        let trimmed = lowercased.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: lnurlPattern, options: .regularExpression) != nil
            || payload.range(of: lightningAddressPattern, options: .regularExpression) != nil
    }

    /// Whether bitkit-core resolves `uri`, a `bitcoin:` URI, over the network: one without an address and without a
    /// segwit fallback (`bc`, `tb`, `bcrt`), whose `lightning` value is an LNURL.
    private static func resolvesAddresslessLnurl(_ uri: String) -> Bool {
        guard ScannedPaymentRequest.hasLiteralPrefix(uri.lowercased(), "bitcoin:?"),
              !ScannedPaymentRequest.hasSegwitFallback(uri)
        else {
            return false
        }
        return ScannedPaymentRequest.instructions(uri).first { $0.key == "lightning" }?.value.lowercased().hasPrefix("lnurl") == true
    }

    /// Whether bitkit-core refuses `uri`, a `bitcoin:` URI with an LNURL, for its other fields: a required (`req-`)
    /// parameter, a repeated `singletonKeys` key, or an `amount` that is malformed or zero. It does so before it
    /// resolves the LNURL, so the request would only fail after the user's OK tap.
    private static func hasRefusedField(_ uri: String) -> Bool {
        let keys = ScannedPaymentRequest.queryFields(uri).map { field in
            String(String.UnicodeScalarView(field.unicodeScalars.prefix { $0 != "=" })).lowercased()
        }
        let singletons = keys.filter(singletonKeys.contains)
        let amount = ScannedPaymentRequest.instructions(uri).first { $0.key == "amount" }?.value
        return ScannedPaymentRequest.hasRequiredParameter(uri)
            || singletons.count != Set(singletons).count
            || amount.map { $0.range(of: positiveAmountPattern, options: .regularExpression) == nil } == true
    }
}
