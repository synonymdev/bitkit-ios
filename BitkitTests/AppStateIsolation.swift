@testable import Bitkit
import BitkitCore
import Foundation
import os
import XCTest

/// Helpers that keep a test suite off the host app's own state.
///
/// `BitkitTests` is hosted in the Bitkit app (`TEST_HOST` in the project settings), so
/// `UserDefaults.standard` *is* the app's preferences and anything a test writes there lands in the
/// developer's wallet. Issue #733 is what that looks like in practice: mock transfer records left
/// behind by a test run pinned a permanent "TRANSFER IN PROGRESS" banner on the real wallet.
///
/// Reach for these in order of preference:
/// 1. `makeIsolatedDefaults()` when the code under test accepts injected defaults — nothing touches
///    the app's domain at all.
/// 2. `snapshotAppDefaults(_:)` when it does not, so the keys are put back afterwards.
/// 3. `guardAppDefaults(_:)` on suites that should write nothing, to keep it that way.
///
/// All three register their work with `addTeardownBlock`, which XCTest runs **before** `tearDown()`.
/// So a `tearDown` that also clears the same key wins, and silently defeats the restore — if a suite
/// has one, delete it and let the restore be the cleanup.
extension XCTestCase {
    /// A wallet made here takes over the callbacks the app's own wallet set.
    @MainActor
    func restoreSharedCallbacks() {
        let (node, spark) = (Bitkit.LightningService.shared, SparkManager.shared)
        let (received, confirmed, activity) = (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored)
        let (started, urls, supported) = (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported)
        let (sparkAlone, stateChanged) = (node.sparkPaysWithoutNode, spark.onStateChanged)
        addTeardownBlock { @MainActor in
            (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored) = (received, confirmed, activity)
            (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported) = (started, urls, supported)
            (node.sparkPaysWithoutNode, spark.onStateChanged) = (sparkAlone, stateChanged)
            // As the app's wallet set it, which can't be read back.
            Bitkit.CoreService.shared.activity.setOnchainActivitiesSynced { await PaykitPublicEndpoints.shared.markStale() }
        }
    }

    /// A `UserDefaults` suite unique to this test, emptied before it runs and removed afterwards.
    func makeIsolatedDefaults(_ label: String = #function, file: StaticString = #filePath, line: UInt = #line) throws -> UserDefaults {
        let suiteName = "\(type(of: self)).\(label).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName), "Could not open suite \(suiteName)", file: file, line: line)
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    /// Restores the app's entire persistent domain when the test ends. For suites that call
    /// `SettingsViewModel.resetToDefaults()`, which writes ~30 real keys in one go — including
    /// `pinEnabled`, `useBiometrics` and `requirePinForPayments` — or that otherwise touch more keys
    /// than are worth enumerating. Restoring the whole domain also removes keys the test added.
    func snapshotAppDefaultsDomain(file: StaticString = #filePath, line: UInt = #line) {
        guard let domain = Bundle.main.bundleIdentifier else {
            XCTFail("No bundle identifier to snapshot", file: file, line: line)
            return
        }
        let defaults = UserDefaults.standard
        let snapshot = defaults.persistentDomain(forName: domain) ?? [:]
        addTeardownBlock { defaults.setPersistentDomain(snapshot, forName: domain) }
    }

    /// Runs the test without the Paykit store this app keeps, and puts that back when the test ends.
    func isolatePaykitStorage() throws {
        let (storage, aside) = (Env.paykitStorage, Env.paykitStorage.appendingPathExtension("aside"))
        let fileManager = FileManager.default
        let isKept = fileManager.fileExists(atPath: storage.path)
        if isKept {
            try fileManager.moveItem(at: storage, to: aside)
        }
        // What a new approval or the end of an app leaves beside it.
        let left = [PaykitRingWallet.pendingStorage, PaykitRingRemoval.endedStorage].filter { !fileManager.fileExists(atPath: $0.path) }
        addTeardownBlock {
            for directory in left + [storage] {
                try? fileManager.removeItem(at: directory)
            }
            if isKept {
                try fileManager.moveItem(at: aside, to: storage)
            }
        }
    }

    /// Runs the test without the keychain entries this app keeps under `keys`, and puts them back when the test ends.
    func isolateKeychain(_ keys: KeychainEntryType...) throws {
        let saved = try keys.map { try (key: $0, data: Keychain.load(key: $0)) }
        addTeardownBlock {
            for entry in saved {
                if let data = entry.data {
                    try Keychain.upsert(key: entry.key, data: data)
                } else {
                    try Keychain.delete(key: entry.key)
                }
            }
        }
        for key in keys {
            try Keychain.delete(key: key)
        }
    }

    /// Puts back, when the test ends, what this app keeps about its own Spark payments, which `SparkManager.wipe`
    /// deletes: its records in the preferences and the files of its sends and of an emergency exit.
    func keepSparkRecords() throws {
        snapshotAppDefaults(
            "sparkOptimizationActivityAt", "sparkSentDeposits", "sparkSendAttempts", "sparkPendingContactWithdrawal",
            "sparkContactWithdrawalTxIds", "sparkKeptWithdrawals", "sparkExitReminders"
        )
        let network = Env.appStorageUrl.appendingPathComponent(Env.networkName)
        let directories = [network, network.appendingPathComponent("wallet0")]
        let records: @Sendable () -> [URL] = {
            directories.flatMap {
                (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
            }.filter {
                $0.lastPathComponent.hasPrefix("spark-") && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
        }
        let saved = try records().map { try (url: $0, data: Data(contentsOf: $0)) }
        addTeardownBlock {
            for url in records() {
                try FileManager.default.removeItem(at: url)
            }
            for file in saved {
                try FileManager.default.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.data.write(to: file.url, options: .atomic)
            }
        }
    }

    /// Keeps a wipe in a test from removing the reminders in the app's notification center, until the test ends.
    /// Returns how often it tried.
    @MainActor
    @discardableResult
    func keepExitReminders() -> () -> Int {
        let remove = SparkExitManager.removePendingReminders
        let tries = OSAllocatedUnfairLock(initialState: 0)
        SparkExitManager.removePendingReminders = { tries.withLock { $0 += 1 } }
        addTeardownBlock { @MainActor in SparkExitManager.removePendingReminders = remove }
        return { tries.withLock { $0 } }
    }

    /// Restores `keys` in `UserDefaults.standard` when the test ends, removing any that are absent
    /// now. Use when the code under test has no seam for injected defaults.
    func snapshotAppDefaults(_ keys: String...) {
        snapshotAppDefaults(keys)
    }

    func snapshotAppDefaults(_ keys: [String]) {
        let defaults = UserDefaults.standard
        let snapshot = keys.map { (key: $0, value: defaults.object(forKey: $0)) }
        addTeardownBlock {
            for entry in snapshot {
                if let value = entry.value {
                    defaults.set(value, forKey: entry.key)
                } else {
                    defaults.removeObject(forKey: entry.key)
                }
            }
        }
    }

    /// Restores `keys` in the shared `group.bitkit` suite when the test ends. Constructing a
    /// `CurrencyViewModel` syncs the display currency into that suite from its initializer, so any
    /// suite that builds one writes state the widget extension reads.
    func snapshotAppGroupDefaults(_ keys: String...) {
        guard let defaults = UserDefaults(suiteName: "group.bitkit") else { return }
        let snapshot = keys.map { (key: $0, value: defaults.object(forKey: $0)) }
        addTeardownBlock {
            for entry in snapshot {
                if let value = entry.value {
                    defaults.set(value, forKey: entry.key)
                } else {
                    defaults.removeObject(forKey: entry.key)
                }
            }
        }
    }

    /// Waits for work already queued on the core service queue to finish.
    ///
    /// `CoreService.init` calls `initDb` against the app's real storage twice — once synchronously and
    /// once queued — and `initDb` is last-one-wins. Touching `CoreService.shared` and then calling
    /// `initDb` against a temp directory is therefore not enough on its own: the queued call can land
    /// afterwards and point the globals back at the app's database. The queue is serial, so enqueueing
    /// a no-op and awaiting it drains whatever was queued ahead of it.
    func drainCoreServiceQueue() async {
        // Both copies: `ServiceQueue` is compiled into the test target as well as the app, so each has
        // its own `coreQueue`. `CoreService.shared` reached through `Bitkit.` queues onto the app
        // module's, which the test target's drain would not wait on.
        _ = try? await ServiceQueue.background(.core) { true }
        _ = try? await Bitkit.ServiceQueue.background(.core) { true }
    }

    /// Points bitkit-core's global connections back at the app's own storage, for a suite that moved
    /// them to a temp directory. Call it before unlinking that directory: the connections stay open on
    /// the old path, and a later write through core then fails with `attempt to write a readonly
    /// database`. The app's storage is namespaced under test, so this is a safe target.
    ///
    /// `init_db` also rebuilds the Blocktank client with bitkit-core's default URL, which is mainnet
    /// (`api1.blocktank.to`). Without restoring `Env.blocktankClientServer`, every later suite's
    /// regtest faucet call 404s.
    func repointCoreToAppStorage() async {
        _ = try? initDb(basePath: Env.bitkitCoreStorage(walletIndex: 0).path)
        try? await updateBlocktankUrl(newUrl: Env.blocktankClientServer)
    }

    /// Skips the test unless `BITKIT_DESTRUCTIVE_TESTS=1` is set. For the handful of suites that
    /// deliberately operate on real, un-namespaceable state — the React-Native migration source under
    /// `~/Documents`, for instance — and so can only run on a simulator that may be erased afterwards.
    /// `integration-tests.yml` sets it; a plain `xcodebuild test` does not.
    ///
    /// To run one of these locally, set it as `TEST_RUNNER_BITKIT_DESTRUCTIVE_TESTS=1`. xcodebuild
    /// forwards only variables named `TEST_RUNNER_<VAR>` into the simulator-hosted runner, stripping
    /// the prefix; the unprefixed name never arrives, and the tests skip while the run reports green.
    func skipUnlessDestructiveTestsEnabled(file: StaticString = #filePath, line: UInt = #line) throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BITKIT_DESTRUCTIVE_TESTS"] == "1",
            "Destroys real on-disk state; set BITKIT_DESTRUCTIVE_TESTS=1 to run.",
            file: file,
            line: line
        )
    }

    /// Fails the test if it leaves any of `keys` in `UserDefaults.standard` changed. The regression
    /// guard for #733: a suite that should be writing to an isolated suite goes red here instead of
    /// silently corrupting the wallet on the simulator.
    func guardAppDefaults(_ keys: String..., file: StaticString = #filePath, line: UInt = #line) {
        let defaults = UserDefaults.standard
        let before = keys.map { (key: $0, value: defaults.object(forKey: $0) as? NSObject) }
        addTeardownBlock {
            for entry in before where defaults.object(forKey: entry.key) as? NSObject != entry.value {
                // Deliberately not interpolating the values: these keys hold large encoded blobs, and
                // dumping both of them buries the one line that says what to do about it.
                XCTFail(
                    """
                    '\(entry.key)' in UserDefaults.standard was modified by this test, which writes to the host app's \
                    own preferences. Inject an isolated suite with makeIsolatedDefaults(), or snapshot the key with \
                    snapshotAppDefaults(_:) if the code under test has no seam for it.
                    """,
                    file: file,
                    line: line
                )
            }
        }
    }
}

extension SettingsViewModel {
    /// Stores QuickPay settings the way a restore does, since their setters are private: write the defaults, then
    /// re-read them. A value left nil keeps the one the settings report now.
    func storeQuickpaySettings(enabled: Bool? = nil, amount: Double? = nil, dailyLimitMultiplier: Double? = nil) {
        let defaults = UserDefaults.standard
        defaults.set(enabled ?? enableQuickpay, forKey: "enableQuickpay")
        defaults.set(amount ?? quickpayAmount, forKey: "quickpayAmount")
        defaults.set(dailyLimitMultiplier ?? quickpayDailyLimitMultiplier, forKey: "quickpayDailyLimitMultiplier")
        reloadQuickpaySettingsFromDefaults()
    }
}

/// A `CurrencyService` that never reaches the network.
///
/// `CurrencyViewModel` starts polling from its initializer, and `refresh()` writes `cached_fx_rates`
/// and mirrors the display currency into the shared app group — but only on success. Failing the
/// fetch keeps both writes from ever happening, which a snapshot cannot do on its own: the refresh
/// is unstructured and can complete after the restore has already run.
final class OfflineCurrencyService: CurrencyService {
    struct Offline: Error {}

    override func fetchLatestRates() async throws -> [FxRate] {
        throw Offline()
    }
}
