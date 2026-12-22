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

    /// The example address of BIP 173. Nothing is paid to it: the decoded result is dropped.
    private static let placeholderAddress = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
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
            return await hasAcceptedFields(payload, decodeURI: decodeURI)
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

    /// Whether bitkit-core accepts the other fields of `uri`, a `bitcoin:` URI without an address that has an LNURL.
    /// `decodeURI` gets it with `placeholderAddress`, which bitkit-core reads locally with the same field checks. It
    /// skips the `amount` there, so that is checked here.
    private static func hasAcceptedFields(_ uri: String, decodeURI: (String) async -> Bool) async -> Bool {
        if let amount = ScannedPaymentRequest.instructions(uri).first(where: { $0.key == "amount" })?.value,
           amount.range(of: positiveAmountPattern, options: .regularExpression) == nil
        {
            return false
        }
        return await decodeURI("bitcoin:\(placeholderAddress)" + ScannedPaymentRequest.droppingLiteralPrefix(uri, "bitcoin:"))
    }
}
