@testable import Bitkit
import LDKNode
import XCTest

final class EnvConfigurationTests: XCTestCase {
    func testRuntimeOverridesAreLimitedToDevelopmentBuilds() {
        let keys = ["USDT_RPC_URL", "E2E"]
        let original = keys.map { ProcessInfo.processInfo.environment[$0] }
        defer {
            for (key, value) in zip(keys, original) {
                if let value {
                    setenv(key, value, 1)
                } else {
                    unsetenv(key)
                }
            }
        }
        setenv("USDT_RPC_URL", "https://override.invalid", 1)
        setenv("E2E", "true", 1)
        #if DEBUG || E2E_BUILD
            XCTAssertEqual(Env.usdtRpcUrl, "https://override.invalid")
            XCTAssertTrue(Env.isE2E)
        #else
            XCTAssertEqual(Env.usdtRpcUrl, Bundle.main.object(forInfoDictionaryKey: "USDT_RPC_URL") as? String)
            XCTAssertFalse(Env.isE2E)
        #endif
    }

    private static let stagingDispatch = "https://dispatch.staging.pubky.app"
    private static let staging = Env.PaykitOrigins(dispatch: stagingDispatch, relay: "https://push.staging.pubky.app")
    private static let local = Env.PaykitOrigins(dispatch: "https://dispatch.test", relay: "https://push.test")
    private static let withoutRelay = Env.PaykitOrigins(dispatch: stagingDispatch, relay: nil)

    private func origins(
        _ network: LDKNode.Network = .regtest, isDebug: Bool = true, isPushTest: Bool = false,
        isE2E: Bool = false, isUnitTest: Bool = false, isPreview: Bool = false
    ) -> Env.PaykitOrigins {
        Env.paykitOrigins(
            network: network, isDebug: isDebug, isPushTest: isPushTest, isE2E: isE2E, isUnitTest: isUnitTest, isPreview: isPreview
        )
    }

    func testOnlyStagingAndPushTestBuildsHaveARelay() {
        let cases: [(String, Env.PaykitOrigins, Env.PaykitOrigins)] = [
            ("debug on regtest", origins(), Self.staging),
            ("push test", origins(isPushTest: true), Self.local),
            ("push test with E2E", origins(isPushTest: true, isE2E: true), Self.local),
            ("E2E", origins(isE2E: true), Self.withoutRelay),
            ("unit tests", origins(isUnitTest: true), Self.withoutRelay),
            ("preview", origins(isPreview: true), Self.withoutRelay),
            ("release on regtest", origins(isDebug: false), Self.withoutRelay),
            ("release on regtest as a push test", origins(isDebug: false, isPushTest: true), Self.withoutRelay),
            ("testnet", origins(.testnet), Self.withoutRelay),
            ("testnet as a push test", origins(.testnet, isPushTest: true), Self.withoutRelay),
            ("signet", origins(.signet), Self.withoutRelay),
            ("release on mainnet", origins(.bitcoin, isDebug: false), .init(dispatch: nil, relay: nil)),
            ("debug on mainnet", origins(.bitcoin), .init(dispatch: nil, relay: nil)),
            ("E2E on mainnet", origins(.bitcoin, isE2E: true), .init(dispatch: nil, relay: nil)),
        ]
        for (build, actual, expected) in cases {
            XCTAssertEqual(actual, expected, build)
        }
    }

    func testARelayNeverComesWithTheOtherPairsDispatch() {
        for network in [LDKNode.Network.bitcoin, .testnet, .signet, .regtest] {
            for flags in 0 ..< 32 {
                let isDebug = flags & 1 != 0
                let pair = origins(
                    network, isDebug: isDebug, isPushTest: flags & 2 != 0, isE2E: flags & 4 != 0, isUnitTest: flags & 8 != 0,
                    isPreview: flags & 16 != 0
                )
                if pair.relay != nil {
                    XCTAssertTrue(pair == Self.staging || pair == Self.local, "\(pair)")
                    XCTAssertTrue(isDebug && network == .regtest, "\(network), \(flags)")
                } else {
                    XCTAssertNotEqual(pair.dispatch, Self.local.dispatch)
                }
            }
        }
    }

    #if !PAYKIT_PUSH_TEST
        func testUnitTestsHaveNoRelay() {
            XCTAssertNil(Env.paykitPushRelayOrigin)
            XCTAssertEqual(Env.paykitDispatchOrigin, Self.stagingDispatch)
        }
    #endif

    #if DEBUG || E2E_BUILD
        func testBackupFixtureRequiresAnExplicitValidPair() throws {
            let vss = "http://localhost:18657/vss"
            let auth = "http://localhost:18655/auth"
            XCTAssertNil(try Env.BackupTestEndpoints.resolve(enabled: false, vss: vss, auth: nil))
            XCTAssertNil(try Env.BackupTestEndpoints.resolve(enabled: true, vss: nil, auth: " "))
            XCTAssertEqual(
                try Env.BackupTestEndpoints.resolve(enabled: true, vss: " \(vss) ", auth: auth),
                Env.BackupTestEndpoints(vss: vss, auth: auth)
            )
            for invalid in [nil, "", "https://example.com/auth", "http://127.0.0.1:18655/auth",
                            "http://localhost/auth", "http://user@localhost:18655/auth",
                            "http://localhost:18655/auth?token=x", "http://localhost:18655/auth#fragment"]
            {
                XCTAssertThrowsError(try Env.BackupTestEndpoints.resolve(enabled: true, vss: vss, auth: invalid))
                XCTAssertThrowsError(try Env.BackupTestEndpoints.resolve(enabled: true, vss: invalid, auth: auth))
            }
        }

        func testBackupFixtureOverridesRequireExplicitEnablement() {
            let keys = ["E2E", "E2E_VSS_SERVER_URL", "E2E_LNURL_AUTH_SERVER_URL"]
            let original = keys.map { ProcessInfo.processInfo.environment[$0] }
            defer {
                for (key, value) in zip(keys, original) {
                    if let value {
                        setenv(key, value, 1)
                    } else {
                        unsetenv(key)
                    }
                }
            }
            setenv("E2E_VSS_SERVER_URL", "http://localhost:18657/vss", 1)
            setenv("E2E_LNURL_AUTH_SERVER_URL", "http://localhost:18655/auth", 1)
            #if !E2E_BUILD
                setenv("E2E", "false", 1)
                XCTAssertFalse(Env.vssServerUrl.contains("localhost"))
                XCTAssertFalse(Env.lnurlAuthServerUrl.contains("localhost"))
            #endif
            setenv("E2E", "true", 1)
            XCTAssertEqual(Env.vssServerUrl, "http://localhost:18657/vss")
            XCTAssertEqual(Env.lnurlAuthServerUrl, "http://localhost:18655/auth")
        }
    #endif
}
