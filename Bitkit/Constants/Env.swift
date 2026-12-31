import BitkitCore
import Foundation
import LDKNode
import LocalAuthentication

enum Env {
    static let appName = "bitkit"

    static var isUsdtEnabled: Bool {
        (network == .bitcoin || isDebug) && usdtBundlerUrl != nil && usdtRpcUrl != nil
    }

    static var usdtBundlerUrl: String? {
        configValue("USDT_BUNDLER_URL")
    }

    static var usdtDepositsUrl: String? {
        configValue("USDT_DEPOSITS_URL")
    }

    static var usdtBridgesUrl: String? {
        configValue("USDT_BRIDGES_URL")
    }

    static var usdtRpcUrl: String? {
        configValue("USDT_RPC_URL")
    }

    static var usdtDestinations: [UsdtDestination] {
        let enabled = Set((configValue("USDT_BRIDGE_NETWORKS") ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        })
        let bridges: [(String, UsdtDestination)] = [
            ("ethereum", .ethereum), ("polygon", .polygon), ("plasma", .plasma), ("stable", .stable),
        ]
        return [.arbitrum] + bridges.filter { enabled.contains($0.0) }.map(\.1)
    }

    static let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    static let isTestFlight = Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    static let isUnitTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    #if DEBUG
        static let isDebug = true
    #else
        static let isDebug = false
    #endif

    static var isE2E: Bool {
        #if E2E_BUILD
            return true
        #elseif DEBUG
            return ProcessInfo.processInfo.environment["E2E"] == "true"
        #else
            return false
        #endif
    }

    private static func infoPlistValue(_ key: String) -> String? {
        let value = Bundle.main.object(forInfoDictionaryKey: key) as? String
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func configValue(_ key: String) -> String? {
        #if DEBUG || E2E_BUILD
            let envValue = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            if envValue?.isEmpty == false {
                return envValue
            }
            if let argumentValue = launchArgumentValue(key) {
                return argumentValue
            }
        #endif
        return infoPlistValue(key)
    }

    private static func launchArgumentValue(_ key: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        for argument in arguments {
            for prefix in ["-\(key)=", "--\(key)=", "\(key)="] where argument.hasPrefix(prefix) {
                let value = String(argument.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
        }

        for (index, argument) in arguments.enumerated() where argument == "-\(key)" || argument == "--\(key)" || argument == key {
            let nextIndex = index + 1
            guard nextIndex < arguments.count else { return "true" }
            let value = arguments[nextIndex]
            guard !value.hasPrefix("-") else { return "true" }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        return nil
    }

    private static func boolConfigValue(_ key: String) -> Bool {
        guard let value = configValue(key)?.lowercased() else { return false }
        return ["1", "true", "yes", "y"].contains(value)
    }

    private static var e2eBackend: String {
        (infoPlistValue("E2E_BACKEND") ?? "local").lowercased()
    }

    private static var isLocalE2EBackend: Bool {
        isE2E && e2eBackend == "local"
    }

    static var localSparkSettings: (configBase64: String?, chainURL: String?) {
        guard isDebug, isLocalE2EBackend, network == .regtest else { return (nil, nil) }
        return (infoPlistValue("SPARK_LOCAL_CONFIG_B64"), infoPlistValue("SPARK_LOCAL_CHAIN_URL"))
    }

    private static var e2eLocalHost: String {
        configValue("E2E_LOCAL_HOST") ?? "127.0.0.1"
    }

    private static var e2eHomegateUrl: String {
        infoPlistValue("E2E_HOMEGATE_URL") ?? "http://\(e2eLocalHost):6288"
    }

    static var e2eHomeserverPubky: String? {
        isLocalE2EBackend ? infoPlistValue("E2E_HOMESERVER_PUBKY") : nil
    }

    static var pubkyLocalTestnetHost: String? {
        isLocalE2EBackend ? e2eLocalHost : nil
    }

    private static var e2eNetwork: LDKNode.Network {
        switch (infoPlistValue("E2E_NETWORK") ?? "regtest").lowercased() {
        case "bitcoin", "mainnet":
            return .bitcoin
        case "testnet":
            return .testnet
        case "signet":
            return .signet
        default:
            return .regtest
        }
    }

    /// The current execution context of the app
    static var currentExecutionContext: ExecutionContext {
        let isNotificationExtension = Bundle.main.bundleIdentifier?.lowercased().contains("notification") == true
        return isNotificationExtension ? .pushNotificationExtension : .foregroundApp
    }

    /// {Team ID}.{Keychain Group}
    /// Returns the keychain access group based on the current network
    static var keychainGroup: String {
        let base = "KYH47R284B.to.bitkit"
        let networkSuffix = networkName
        return networkSuffix == "bitcoin" ? base : "\(base).\(networkSuffix)"
    }

    /// Keychain access group shared with Pubky Ring for cross-app pubky records
    static let sharedKeychainGroup = "KYH47R284B.pubky.shared"

    // MARK: wallet services

    static let network: LDKNode.Network = {
        if isUnitTest {
            return .regtest
        }
        if isE2E {
            return e2eNetwork
        }
        if isDebug {
            return .regtest
        }
        return .bitcoin
    }()

    static let ldkLogLevel = LDKNode.LogLevel.trace

    static let walletSyncIntervalSecs: UInt64 = 10 // TODO: play around with this

    /// Converts the LDKNode.Network to BitkitCore.Network for use with bitkitcore functions
    static var bitkitCoreNetwork: BitkitCore.Network {
        switch network {
        case .bitcoin: .bitcoin
        case .testnet: .testnet
        case .signet: .signet
        case .regtest: .regtest
        }
    }

    /// Lowercase storage/display name for the current network.
    static var networkName: String {
        networkName(for: network)
    }

    /// Lowercase storage/display name for a network.
    static func networkName(for network: LDKNode.Network) -> String {
        switch network {
        case .bitcoin: "bitcoin"
        case .testnet: "testnet"
        case .signet: "signet"
        case .regtest: "regtest"
        }
    }

    // MARK: Security settings

    static let pinAttempts = 8

    // MARK: Server URLs

    static func electrumServerUrl(for network: LDKNode.Network) -> String {
        switch network {
        case .bitcoin: return "ssl://bitkit.to:9999"
        case .signet: return "ssl://mempool.space:60602"
        case .testnet: return "ssl://electrum.blockstream.info:60002"
        case .regtest: return "ssl://electrs.bitkit.stag0.blocktank.to:9999"
        }
    }

    /// Esplora REST API Spark reads the chain from and broadcasts through, in place of the SDK's default
    /// (mempool.space with blockstream as fallback on mainnet); nil keeps the default. A local E2E build uses its
    /// pinned regtest fixture for both deposits and exits.
    static func sparkChainServiceUrl(
        for network: LDKNode.Network,
        localRegtestURL: String? = localSparkSettings.chainURL,
        configuredURL: String? = configValue("SPARK_CHAIN_SERVICE_URL")
    ) -> String? {
        switch network {
        case .bitcoin: "https://api.bitkit.to/electrs"
        case .regtest: localRegtestURL ?? configuredURL
        default: configuredURL
        }
    }

    static var electrumServerUrl: String {
        if isE2E, e2eBackend == "local" {
            return localElectrumServerUrl(host: e2eLocalHost)
        }
        return electrumServerUrl(for: network)
    }

    /// The pinned fixture's Spark REST and Savings Electrum endpoints serve the same regtest.
    static func sharesLocalSparkChain(
        sparkURL: String,
        nodeElectrumURL: String?,
        hardwareElectrumURL: String,
        fixtureHost: String = e2eLocalHost
    ) -> Bool {
        let electrumURL = localElectrumServerUrl(host: fixtureHost)
        return sparkURL == "http://\(fixtureHost):23090/api" && nodeElectrumURL == electrumURL && hardwareElectrumURL == electrumURL
    }

    private static func localElectrumServerUrl(host: String) -> String {
        "tcp://\(host):60001"
    }

    /// Whether a Paykit payment may route through a Pubky Swaps provider when no balance reaches the contact's
    /// endpoints. Regtest debug builds with `PUBKY_SWAPS_ROUTES=true` only.
    static var isPubkySwapsRouteEnabled: Bool {
        isDebug && network == .regtest && boolConfigValue("PUBKY_SWAPS_ROUTES")
    }

    /// Swap providers to ask besides the user's contacts, from `PUBKY_SWAPS_PROVIDERS` (comma-separated pubkys).
    static var pubkySwapsProviders: [String] {
        (configValue("PUBKY_SWAPS_PROVIDERS") ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static var trezorBridgeEnabled: Bool {
        (isDebug || isE2E) && boolConfigValue("TREZOR_BRIDGE")
    }

    static var trezorBridgeUrl: String {
        configValue("TREZOR_BRIDGE_URL") ?? "http://127.0.0.1:21325"
    }

    /// Whether the Jade QEMU emulator from bitkit-docker (`jade-emulator`) replaces Bluetooth Jades.
    static var jadeEmulatorEnabled: Bool {
        (isDebug || isE2E) && boolConfigValue("JADE_EMULATOR")
    }

    /// The emulator's serial over TCP port, as `host:port`.
    static var jadeEmulatorUrl: String {
        configValue("JADE_EMULATOR_URL") ?? "127.0.0.1:30121"
    }

    static var trezorElectrumUrl: String? {
        guard isDebug || isE2E else { return nil }
        return configValue("TREZOR_ELECTRUM_URL")
    }

    static var isTrezorEmulatorTesting: Bool {
        #if TEST_TREZOR_EMU
            return isDebug || isE2E
        #else
            return (isDebug || isE2E) && boolConfigValue("TEST_TREZOR_EMU")
        #endif
    }

    static var shouldResetTrezorEmulatorState: Bool {
        isTrezorEmulatorTesting && boolConfigValue("TEST_TREZOR_RESET_STATE")
    }

    static var appStorageUrl: URL {
        // App group so files can be shared with extensions
        guard let documentsDirectory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.bitkit") else {
            fatalError("Could not find documents directory")
        }

        if isUnitTest {
            return documentsDirectory.appendingPathComponent("unit-tests")
        }

        return documentsDirectory
    }

    static func ldkStorage(walletIndex: Int) -> URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("wallet\(walletIndex)/ldk")
    }

    /// Paykit v0.2's wallet store, in the app group so a background wake can open it.
    static var paykitStorage: URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("paykit")
    }

    /// The Pubky Dispatch the wallet enrolls at, and the relay that alerts of payment requests come through, if any. A relay is never
    /// used with another Dispatch than its own.
    struct PaykitOrigins: Equatable {
        let dispatch: String?
        let relay: String?
    }

    /// Staging off mainnet, none on mainnet until production is deployed. Only debug builds on regtest have a relay. End-to-end test
    /// builds, unit tests and previews have none, except with `PAYKIT_PUSH_TEST`, which can route the names of its pair to local services.
    static func paykitOrigins(
        network: LDKNode.Network, isDebug: Bool, isPushTest: Bool, isE2E: Bool, isUnitTest: Bool, isPreview: Bool
    ) -> PaykitOrigins {
        let hasRelay = isDebug && network == .regtest
        if hasRelay, isPushTest {
            return PaykitOrigins(dispatch: "https://dispatch.test", relay: "https://push.test")
        }
        return PaykitOrigins(
            dispatch: network == .bitcoin ? nil : "https://dispatch.staging.pubky.app",
            relay: hasRelay && !isE2E && !isUnitTest && !isPreview ? "https://push.staging.pubky.app" : nil
        )
    }

    private static let currentPaykitOrigins = paykitOrigins(
        network: network, isDebug: isDebug, isPushTest: isPaykitPushTest, isE2E: isE2E, isUnitTest: isUnitTest, isPreview: isPreview
    )

    #if PAYKIT_PUSH_TEST
        private static let isPaykitPushTest = true
    #else
        private static let isPaykitPushTest = false
    #endif

    static var paykitDispatchOrigin: String? {
        currentPaykitOrigins.dispatch
    }

    static var paykitPushRelayOrigin: String? {
        currentPaykitOrigins.relay
    }

    static func sparkStorage(walletIndex: Int) -> URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("wallet\(walletIndex)/spark")
    }

    /// A restored Spark exit data backup waiting to be imported once Spark connects; outside Spark's storage, which a
    /// wipe removes.
    static func sparkExitRestore(walletIndex: Int) -> URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("wallet\(walletIndex)/spark-exit-restore.json")
    }

    /// The running Spark emergency exit, if any: its signed recovery and how far it got.
    static func sparkExitRecord(walletIndex: Int) -> URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("wallet\(walletIndex)/spark-exit.json")
    }

    /// Earlier Spark exits' funding addresses that hold, or may still receive, coins, kept past the exit record.
    static func sparkExitEarlierAddresses(walletIndex: Int) -> URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("wallet\(walletIndex)/spark-exit-earlier-addresses.json")
    }

    /// The leaves an older state of the wallet claimed in an earlier Spark exit, kept out of every later one.
    static func sparkExitLostLeaves(walletIndex: Int) -> URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("wallet\(walletIndex)/spark-exit-lost-leaves.json")
    }

    /// Breez SDK API key, set with the `BREEZ_API_KEY` build setting. Spark on mainnet needs it; its regtest does not.
    static var breezApiKey: String? {
        infoPlistValue("BREEZ_API_KEY")
    }

    static func bitkitCoreStorage(walletIndex: Int) -> URL {
        appStorageUrl
            .appendingPathComponent(networkName)
            .appendingPathComponent("wallet\(walletIndex)/core")
    }

    static var ldkRgsServerUrl: String? {
        switch network {
        case .bitcoin: "https://rgs.blocktank.to/snapshot"
        case .signet: "https://rapidsync.lightningdevkit.org/signet/snapshot"
        case .testnet: "https://rapidsync.lightningdevkit.org/testnet/snapshot"
        case .regtest: "https://bitkit.stag0.blocktank.to/rgs/snapshot"
        }
    }

    static var ldkScorerUrl: String? {
        switch network {
        case .bitcoin: "https://api.blocktank.to/scorer-prod"
        case .signet: nil
        case .testnet: nil
        case .regtest: "https://api.stag0.blocktank.to/scorer"
        }
    }

    /// Fee rates base; bitkit-core appends `/info`.
    static var blocktankClientServer: String {
        switch network {
        case .bitcoin: "https://rates.bitkit.to/api"
        default: "https://rates.staging.bitkit.to/api"
        }
    }

    /// The wake gateway the app registers with for background pushes. Wakes do nothing without one. A debug build
    /// given `WAKE_GATEWAY_URL` in its environment or launch arguments uses that one instead. Unit tests have none.
    static var wakeGatewayUrl: String? {
        if isDebug, let override = configValue("WAKE_GATEWAY_URL") {
            return override
        }
        return isUnitTest ? nil : wakeGatewayUrl(for: network)
    }

    /// The deployed gateway for `network`, or nil where none runs.
    static func wakeGatewayUrl(for network: LDKNode.Network) -> String? {
        switch network {
        case .bitcoin: "https://wake.bitkit.to"
        case .regtest: "https://wake.staging.bitkit.to"
        case .testnet, .signet: nil
        }
    }

    static var btcRatesServer: String {
        switch network {
        case .bitcoin: "https://rates.bitkit.to/api/fx/rates/btc"
        case .signet: "https://rates.staging.bitkit.to/api/fx/rates/btc"
        case .testnet: "https://rates.staging.bitkit.to/api/fx/rates/btc"
        case .regtest: "https://rates.staging.bitkit.to/api/fx/rates/btc"
        }
    }

    static let fxRateRefreshInterval: TimeInterval = 2 * 60 // 2 minutes
    static let fxRateStaleThreshold: TimeInterval = 10 * 60 // After this we notify the user that the rates are stale due to a failed refresh

    static var vssStoreIdPrefix: String {
        "bitkit_v1_\(networkName)"
    }

    #if DEBUG || E2E_BUILD
        struct BackupTestEndpoints: Equatable {
            let vss: String
            let auth: String

            static func resolve(enabled: Bool, vss: String?, auth: String?) throws -> Self? {
                guard enabled else { return nil }
                let vss = vss?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let auth = auth?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !vss.isEmpty || !auth.isEmpty else { return nil }
                guard valid(vss), valid(auth) else { throw ConfigurationError.invalidBackupEndpoints }
                return Self(vss: vss, auth: auth)
            }

            private static func valid(_ value: String) -> Bool {
                guard let url = URLComponents(string: value),
                      url.scheme == "http" || url.scheme == "https", url.host == "localhost",
                      let port = url.port, (1 ... 65535).contains(port),
                      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                      !url.path.isEmpty
                else { return false }
                return true
            }
        }

        enum ConfigurationError: Error {
            case invalidBackupEndpoints
        }

        private static var backupTestEndpoints: BackupTestEndpoints? {
            do {
                return try BackupTestEndpoints.resolve(
                    enabled: isE2E,
                    vss: configValue("E2E_VSS_SERVER_URL"),
                    auth: configValue("E2E_LNURL_AUTH_SERVER_URL")
                )
            } catch {
                preconditionFailure("E2E backup endpoints must be a valid pair of localhost URLs with explicit ports")
            }
        }
    #endif

    static var vssServerUrl: String {
        #if DEBUG || E2E_BUILD
            if let endpoints = backupTestEndpoints {
                return endpoints.vss
            }
        #endif
        switch network {
        case .bitcoin: return "https://api.bitkit.to/vss_rs_auth"
        default: return "https://bitkit.stag0.blocktank.to/vss_rs_auth"
        }
    }

    static var lnurlAuthServerUrl: String {
        #if DEBUG || E2E_BUILD
            if let endpoints = backupTestEndpoints {
                return endpoints.auth
            }
        #endif
        switch network {
        case .bitcoin: return "https://api.bitkit.to/lnurl_auth/auth"
        default: return "https://bitkit.stag0.blocktank.to/lnurl_auth/auth"
        }
    }

    /// Domain the VSS LNURL-auth linking key is derived for. Mainnet keeps `bitkit.to`, where the
    /// auth server used to live, so wallets keep their VSS identity. `nil` uses the returned LNURL's domain.
    static var lnurlAuthKeyDomain: String? {
        #if DEBUG || E2E_BUILD
            if backupTestEndpoints != nil {
                return nil
            }
        #endif
        switch network {
        case .bitcoin: return "bitkit.to"
        default: return nil
        }
    }

    static var rnBackupServerHost: String {
        switch network {
        case .bitcoin: "https://blocktank.synonym.to/backups-ldk"
        default: "https://bitkit.stag0.blocktank.to/backups-ldk"
        }
    }

    /// Homegate URL for auto-provisioned identity signup via IP verification.
    static var homegateUrl: String {
        if isLocalE2EBackend {
            return e2eHomegateUrl
        }

        switch network {
        case .bitcoin:
            return "https://homegate.pubky.app"
        default:
            return "https://homegate.staging.pubky.app"
        }
    }

    static var blockExplorerUrl: String {
        switch network {
        case .bitcoin: "https://mempool.space"
        case .signet: "https://mutinynet.com"
        case .testnet: "https://mempool.space/testnet"
        case .regtest: "https://mempool.bitkit.stag0.blocktank.to"
        }
    }

    static var logDirectory: String {
        appStorageUrl.appendingPathComponent("logs").path
    }

    /// Mirrors log lines to the device console (subsystem `to.bitkit`) for live QA.
    /// On in Debug, off in Release so App Store builds keep wallet data out of the device log.
    static let isConsoleLogEnabled = infoPlistValue("BITKIT_CONSOLE_LOGS") == "YES"

    static let dustLimit = 547
    static let msatsPerSat: UInt64 = 1000
    static let appStoreUrl = "https://apps.apple.com/app/bitkit-wallet/id6502440655"
    static let playStoreUrl = "https://play.google.com/store/apps/details?id=to.bitkit"
    static let githubUrl = "https://www.github.com/synonymdev/bitkit"
    static let githubReleasesUrl = "https://www.github.com/synonymdev/bitkit/releases"
    static var updaterUrl: String {
        isE2E
            ? "https://github.com/synonymdev/bitkit-e2e-tests/releases/download/updater/release.json"
            : "https://github.com/synonymdev/bitkit/releases/download/updater-v2/release.json"
    }

    static let termsOfServiceUrl = "https://www.bitkit.to/terms-of-use"
    static let privacyPolicyUrl = "https://www.bitkit.to/privacy-policy"
    static let blocktankSunsetUrl = "https://blog.bitkit.to/"
    static let bitrefillRef = "AL6dyZYt"
    static let btcMapUrl = "https://btcmap.org/map"

    /// Pubky Market, served by the Pubky App at `/shop`.
    static let pubkyMarketProductionUrl = "https://pubky.app/shop"

    /// Pubky Market on the staging Pubky App, behind HTTP Basic auth that the browser asks for.
    static let pubkyMarketStagingUrl = "https://staging.pubky.app/shop"

    /// Regtest builds open the staging Market; every other network opens production.
    static var pubkyMarketUrl: String {
        network == .regtest ? pubkyMarketStagingUrl : pubkyMarketProductionUrl
    }

    static let helpUrl = "https://help.bitkit.to"
    static let supportApiUrl = "https://synonym.to/api/chatwoot"

    // MARK: Biometric Authentication

    static var biometryType: LABiometryType {
        let context = LAContext()
        var error: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return .none
        }

        return context.biometryType
    }
}
