@testable import Bitkit
import XCTest

/// Runs the wipe's node and storage steps for real and leaves out the ones that reset the host app's own state (its
/// preferences, services and Paykit endpoints), which a test must never touch.
@MainActor
private final class NodeWipeExecutor: WipeStepExecutor {
    let wallet: WalletViewModel
    let store: FakePinLockoutStore
    private(set) var finishedReasons: [WipeReason?] = []

    init(wallet: WalletViewModel, store: FakePinLockoutStore) {
        self.wallet = wallet
        self.store = store
    }

    func withWipeScope(_ steps: () async throws -> Void) async throws {
        wallet.closeStartAdmissionForWipe()
        try await steps()
    }

    func withLocalStateWipeScope(_ steps: () async throws -> Void) async throws {
        try await steps()
    }

    func run(_ step: WipeStep) async throws {
        switch step {
        case .stopNode:
            try await wallet.stopForWipe()
        case .wipeLightningStorage:
            try await wallet.wipe()
        case .wipeKeychain:
            try await AppReset.wipeKeychainAndResetVssClient()
        case .commit:
            store.intent = nil
        default:
            break
        }
    }

    func finish(reason: WipeReason?) {
        finishedReasons.append(reason)
    }
}

/// A node built against a reachable VSS whose `start()` then fails to reach Electrum is left built but not running, and
/// ldk-node's `stop()` refuses it with `NotRunning`. The wipe must still release it and delete its storage.
@MainActor
final class WalletWipeAfterFailedStartIntegrationTests: XCTestCase {
    private let walletIndex = 0
    private let unreachableElectrumServerUrl = "tcp://127.0.0.1:1"
    private let lightning = Bitkit.LightningService.shared

    override func setUp() async throws {
        try await super.setUp()
        try skipIfNotRegtest()
        // Creating the wallet and wiping it write the address types and cached balances to the host app's preferences.
        snapshotAppDefaultsDomain()
        // Teardown blocks run last added first, so the wallet is wiped before the preferences are put back.
        addTeardownBlock { [lightning, walletIndex] in
            try? await lightning.stop()
            try? await lightning.wipeStorage(walletIndex: walletIndex)
            try Keychain.wipeEntireKeychain()
        }
        keepExitReminders()
        // A start would otherwise run the one-time routing data cleanup against VSS.
        UserDefaults.standard.set(true, forKey: WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0))
        try Keychain.wipeEntireKeychain()
    }

    private func skipIfNotRegtest() throws {
        guard Env.network == .regtest else {
            throw XCTSkip("Wallet wipe integration tests require regtest")
        }
    }

    func testWipeCompletesForANodeWhoseStartFailed() async throws {
        _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex)
        // The wallet's own start would set up the node with the configured Electrum server; built here first, it keeps
        // the unreachable one. The node is started directly, as the wallet's start would start Spark too, which goes on
        // by itself and could sync into its folder while the wipe deletes it.
        try await lightning.setup(walletIndex: walletIndex, electrumServerUrl: unreachableElectrumServerUrl)
        let wallet = WalletViewModel()
        do {
            try await lightning.start()
            return XCTFail("The node started without its Electrum server")
        } catch {
            wallet.nodeLifecycleState = .errorStarting(cause: error)
        }
        XCTAssertTrue(lightning.hasNode, "A failed start leaves the node built")
        // Spark didn't run here, so its folder is made for the wipe to delete.
        let sparkStorage = Env.sparkStorage(walletIndex: walletIndex)
        try FileManager.default.createDirectory(at: sparkStorage, withIntermediateDirectories: true)
        try Data().write(to: sparkStorage.appendingPathComponent("left-behind"))

        let store = FakePinLockoutStore()
        let executor = NodeWipeExecutor(wallet: wallet, store: store)
        let coordinator = WipeCoordinator(store: store, makeExecutor: { executor }, retryDelays: [])
        try coordinator.begin(.userReset)
        await coordinator.waitForCurrentAttempt()

        XCTAssertEqual(coordinator.gate, .none)
        XCTAssertEqual(executor.finishedReasons, [.userReset])
        XCTAssertNil(store.intent)
        XCTAssertFalse(lightning.hasNode)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Env.ldkStorage(walletIndex: walletIndex).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sparkStorage.path))
        XCTAssertNil(try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)))
    }
}
