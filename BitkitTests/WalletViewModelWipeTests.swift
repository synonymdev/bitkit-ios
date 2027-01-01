@testable import Bitkit
import os
import XCTest

private struct StepFailure: Error {}

@MainActor
final class WalletViewModelWipeTests: XCTestCase {
    private func makeWallet(
        onchainReader: (any OnchainReader)? = nil,
        onchainReadiness: OnchainReadinessSource? = nil,
        openOnchainWallet: @escaping @MainActor () async -> Void = {},
        startSpark: @escaping @MainActor (Int) async -> Void = { _ in },
        syncOnchainWallet: @escaping @MainActor () async -> Void = {},
        wipeOnchainWallet: @escaping @Sendable (Int) async throws -> Void = { _ in }
    ) -> WalletViewModel {
        // A start sets it, and the app's own wallet goes on after the tests
        addTeardownBlock { Bitkit.LightningService.shared.clearEventCallback() }
        return WalletViewModel(
            onchainReader: onchainReader ?? FakeOnchainReader(),
            transferService: Bitkit.TransferService(),
            feeEstimatesManager: FeeEstimatesManager(),
            onchainReadiness: onchainReadiness ?? OnchainReadinessSource(),
            openOnchainWallet: openOnchainWallet,
            startSpark: startSpark,
            syncOnchainWallet: syncOnchainWallet,
            wipeOnchainWallet: wipeOnchainWallet
        )
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Timed out waiting", file: file, line: line)
    }

    // MARK: - Start

    /// Savings and Spark open side by side, and Home shows before either answers.
    func testAStartWaitsForNeitherSavingsNorSpark() async throws {
        snapshotAppDefaultsDomain()
        let (savings, spark, sync) = (Hold(), Hold(), Hold())
        let wallet = makeWallet(
            openOnchainWallet: { await savings.wait() }, startSpark: { _ in await spark.wait() }, syncOnchainWallet: { await sync.wait() }
        )
        wallet.isInitializing = true
        try wallet.start()
        XCTAssertTrue(wallet.isStarted)
        XCTAssertFalse(wallet.isInitializing)
        await savings.waitUntilReached()
        await spark.waitUntilReached()
        for hold in [savings, spark, sync] {
            hold.release()
        }
    }

    func testASecondStartOpensNothingAndTriesSparkAgainOnlyAfterItFailed() async throws {
        snapshotAppDefaultsDomain()
        var (opens, sparkStarts) = (0, 0)
        var hasFailed = false
        let wallet = makeWallet(openOnchainWallet: { opens += 1 }, startSpark: { _ in sparkStarts += 1 })
        wallet.hasSparkStartFailed = { hasFailed }
        try wallet.start()
        await waitUntil { sparkStarts == 1 && opens == 1 }

        try wallet.start()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sparkStarts, 1)

        hasFailed = true
        try wallet.start()
        await waitUntil { sparkStarts == 2 }
        XCTAssertEqual(opens, 1)
    }

    /// The network can return while a start that began without it still waits for its failure.
    func testARetryDuringAStartOfSparkRunsWhenThatOneFailed() async throws {
        snapshotAppDefaultsDomain()
        for fails in [true, false] {
            let hold = Hold()
            var sparkStarts = 0
            let wallet = makeWallet(startSpark: { _ in
                sparkStarts += 1
                if sparkStarts == 1 {
                    await hold.wait()
                }
            })
            wallet.hasSparkStartFailed = { fails && sparkStarts == 1 }
            try wallet.start()
            await hold.waitUntilReached()
            wallet.retrySparkIfItFailed()
            wallet.retrySparkIfItFailed()
            XCTAssertEqual(sparkStarts, 1)
            hold.release()
            if fails {
                await waitUntil { sparkStarts == 2 }
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(sparkStarts, fails ? 2 : 1)
        }
    }

    func testStartIsRefusedOnceAWipeHasBegun() async throws {
        snapshotAppDefaultsDomain()
        var calls = 0
        let wallet = makeWallet(openOnchainWallet: { calls += 1 }, startSpark: { _ in calls += 1 }, syncOnchainWallet: { calls += 1 })
        wallet.closeStartAdmissionForWipe()
        XCTAssertThrowsError(try wallet.start()) { error in
            XCTAssertEqual((error as? Bitkit.AppError)?.underlyingError as? Bitkit.CustomServiceError, .wipeInProgress)
        }
        wallet.retrySparkIfItFailed()
        await wallet.retrySpark()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(wallet.isStarted)
        XCTAssertEqual(calls, 0)
    }

    /// Spark is not tried again for the wallet that goes.
    func testAWipeDuringAStartEndsItsRetries() async throws {
        snapshotAppDefaultsDomain()
        let hold = Hold()
        var sparkStarts = 0
        let wallet = makeWallet(startSpark: { _ in
            sparkStarts += 1
            await hold.wait()
        })
        wallet.hasSparkStartFailed = { true }
        try wallet.start()
        await hold.waitUntilReached()
        wallet.retrySparkIfItFailed()
        try await wallet.wipe()
        XCTAssertFalse(wallet.isStarted)
        hold.release()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sparkStarts, 1)
    }

    // MARK: - Events

    /// What the wallet's events ask for: the new balance is shown at once, and private Paykit looks at the contacts that
    /// were paid, or at all of them.
    func testAnOnchainEventPublishesTheBalanceAndPrivatePaykitLooksAtItsContacts() async {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(true, forKey: PaykitFeatureFlags.uiEnabledKey)
        let reader = FakeOnchainReader()
        let wallet = makeWallet(onchainReader: reader)
        var calls: [[String]?] = []
        wallet.privatePaykitOnchainActivity.received = { addresses, _ in calls.append(addresses) }
        wallet.privatePaykitOnchainActivity.changed = { _ in calls.append(nil) }
        let actions = wallet.onchainRouterActions(notice: { _ in })

        for spendable in [1000, 2000] {
            reader.set(total: UInt64(spendable), spendable: UInt64(spendable))
            await actions.refreshBalance()
            XCTAssertEqual(wallet.spendableOnchainBalanceSats, spendable)
        }
        XCTAssertTrue(calls.isEmpty)
        await actions.replacePaidContactAddresses(["first"])
        await actions.replaceUsedContactAddresses()
        XCTAssertEqual(calls, [["first"], nil])
    }

    // MARK: - Wipe

    /// A wipe can give up before the store is gone, or after it. The wallet is still there in the first case, and in both
    /// the next start opens one.
    func testAWipeThatGivesUpLetsTheOnchainWalletOpenAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-wipe-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let log = CallLog()
        let core = FakeOnchainCore(log: log)
        let settings = FakeSettings(directory: directory, log: log)
        let service = OnchainWalletService(
            core: core.seam, environment: settings.seam,
            floorStore: OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") }),
            createdMark: settings.createdMark
        )
        let starter = OnchainWalletStarter(wallet: service, environment: OnchainWalletStarterEnvironment(
            allowsWork: { true }, addressTypes: { (.nativeSegwit, [.nativeSegwit]) }, reconcileAccounts: {}
        ))
        starter.start()
        _ = core.willOpen()
        var isOpen = await starter.ensureOpen()
        XCTAssertTrue(isOpen)

        core.deleteError = StepFailure()
        await assertThrowsAsync { try await WalletViewModel.wipeOnchainWallet(0, service: service, starter: starter) }
        XCTAssertTrue(starter.readiness.isOpen, "Its store is still there")
        core.deleteError = nil
        _ = core.willOpen()
        isOpen = await starter.ensureOpen()
        XCTAssertTrue(isOpen)
        XCTAssertEqual(core.opens.count, 2)

        // A later step of the wipe fails
        try await WalletViewModel.wipeOnchainWallet(0, service: service, starter: starter)
        XCTAssertFalse(starter.readiness.isOpen)
        _ = core.willOpen()
        isOpen = await starter.ensureOpen()
        XCTAssertTrue(isOpen)
        XCTAssertEqual(core.opens.count, 3)
        await starter.stop()
    }

    /// The header shows errors from the first sync of a wallet on, and the wallet after a wipe starts over.
    func testTheHeaderShowsErrorsFromTheFirstSyncOfEachWalletOn() async throws {
        snapshotAppDefaultsDomain()
        let source = OnchainReadinessSource()
        let reader = FakeOnchainReader()
        reader.set(total: 5000, spendable: 4000)
        let wallet = makeWallet(onchainReader: reader, onchainReadiness: source)
        func header() -> HealthStatus {
            AppStatusHelper.headerStatus(
                internet: .ready,
                savings: AppStatusHelper.bitcoinNodeStatus(isOnline: true, hasReachedElectrum: true, savings: source.current),
                spark: .ready, hasSynced: wallet.hasSyncedOnchainSinceStart
            )
        }
        func sync(succeeds: Bool) async {
            source.current.lastSyncFailed = !succeeds
            if succeeds {
                source.current.lastSyncAt = Date()
            }
            await wallet.publishSavings()
        }
        for name in ["first wallet", "wallet after a wipe"] {
            await sync(succeeds: false)
            XCTAssertEqual(header(), .ready, name)
            await sync(succeeds: true)
            XCTAssertEqual(header(), .ready, name)
            await sync(succeeds: false)
            XCTAssertEqual(header(), .error, name)

            // Opened again, or moved to a server that does not answer
            source.current = OnchainReadiness()
            await sync(succeeds: false)
            XCTAssertEqual(header(), .error, name)

            // As the starter leaves it when its wallet is wiped
            source.current = OnchainReadiness()
            try await wallet.wipe()
        }
    }

    /// What was sent to Spark and is not claimed yet is the wiped wallet's money, in the app's memory and in its preferences.
    func testAWipeForgetsTheDepositsSentToSpark() async throws {
        snapshotAppDefaultsDomain()
        let spark = SparkManager.shared
        addTeardownBlock { await SparkManager.shared.forgetDeposits() }
        spark.forgetDeposits()
        spark.onDepositBroadcast(txid: String(repeating: "ab", count: 32), amountSats: 30000, generation: spark.walletGeneration)
        XCTAssertEqual(spark.pendingDepositSats, 30000)
        XCTAssertEqual(SparkSentDeposits().load().count, 1)
        let wallet = makeWallet()

        try await wallet.wipe()

        XCTAssertEqual(spark.pendingDepositSats, 0)
        XCTAssertTrue(spark.deposits.isEmpty)
        XCTAssertTrue(SparkSentDeposits().load().isEmpty)
    }

    /// The funding is paid, and the mark of its activity still hangs when the wallet is wiped.
    func testAHandOffThatWaitsWhenAWipeBeginsKeepsNoDeposit() async throws {
        snapshotAppDefaultsDomain()
        let spark = SparkManager.shared
        addTeardownBlock { await SparkManager.shared.forgetDeposits() }
        for isWiped in [false, true] {
            spark.forgetDeposits()
            let gate = AsyncGate()
            let waits = expectation(description: "The mark waits")
            let handOff = Task {
                await SparkFundingRecovery.handOff(
                    txid: String(repeating: "ab", count: 32), amountSats: 30000, limit: .seconds(60),
                    markTransfer: { _ in
                        waits.fulfill()
                        await gate.wait()
                    }
                )
            }
            await fulfillment(of: [waits], timeout: 5)
            if isWiped {
                try await makeWallet().wipe()
            }

            gate.open()
            let isKept = await handOff.value

            XCTAssertEqual(isKept, !isWiped)
            XCTAssertEqual(spark.pendingDepositSats, isWiped ? 0 : 30000)
            XCTAssertEqual(SparkSentDeposits().load().count, isWiped ? 0 : 1)
        }
    }

    /// A created wallet has no history, so its first open owes no scan. A restored or imported one owes it.
    func testACreatedWalletOpensWithoutAScanAndARestoredOneOwesIt() async throws {
        snapshotAppDefaultsDomain()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-flows-\(UUID().uuidString)")
        let seed = KeychainEntryType.bip39Mnemonic(index: 0)
        let passphrase = KeychainEntryType.bip39Passphrase(index: 0)
        let earlier = try (Keychain.loadString(key: seed), Keychain.loadString(key: passphrase))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            for (key, value) in [(seed, earlier.0), (passphrase, earlier.1)] {
                try? Keychain.delete(key: key)
                if let value {
                    try? Keychain.saveString(key: key, str: value)
                }
            }
        }
        try? Keychain.delete(key: seed)

        let log = CallLog()
        let core = FakeOnchainCore(log: log)
        let settings = FakeSettings(directory: directory, log: log)
        let service = OnchainWalletService(
            core: core.seam, environment: settings.seam,
            floorStore: OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") }),
            createdMark: settings.createdMark
        )
        let writer = WalletSeedWriter(
            stopOnchainWallet: { try await service.stop(within: $0) },
            replaceOnchainWallet: { try await service.wipeForUsedSeed(walletIndex: $0, within: $1) },
            markCreated: { try settings.createdMark.write(walletIndex: $0, mnemonic: $1, passphrase: $2) },
            openOnchainWallet: { _ = try? await service.open(walletIndex: $0) },
            markRestore: {}, forgetRestore: {}
        )
        let wallet = makeWallet(wipeOnchainWallet: { try await service.wipe(walletIndex: $0) })
        let markUrl = FakeSettings.markUrl(directory)
        // The fake settings answer their own seed at the open, so the mark is made with it
        let opensSettingsSeed = WalletSeedWriter(
            stopOnchainWallet: writer.stopOnchainWallet, replaceOnchainWallet: writer.replaceOnchainWallet,
            markCreated: { index, _, passphrase in
                try settings.createdMark.write(walletIndex: index, mnemonic: FakeSettings.mnemonic, passphrase: passphrase)
            },
            openOnchainWallet: writer.openOnchainWallet, markRestore: {}, forgetRestore: {}
        )

        // What the wallet before left, as on a phone set up from a device backup
        func leaveOpenPayment() {
            UserDefaults.standard.set(Data(#"[{"txids":["ab"],"isAnotherMade":false}]"#.utf8), forKey: OnchainOpenPayments.storedKey)
            UserDefaults.standard.set(true, forKey: OnchainOpenPayments.wasReadKey)
        }

        _ = core.willOpen()
        leaveOpenPayment()
        _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil, writer: opensSettingsSeed)
        XCTAssertNil(UserDefaults.standard.data(forKey: OnchainOpenPayments.storedKey))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: OnchainOpenPayments.wasReadKey))
        XCTAssertEqual(core.opens.count, 1)
        let created = try await service.facts()
        XCTAssertFalse(created.scanOwed)
        XCTAssertFalse(created.importOwed)

        try await wallet.wipe()
        try Keychain.delete(key: seed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markUrl.path))
        for (index, isImport) in [false, true].enumerated() {
            // The second one is what the import from React Native runs
            _ = core.willOpen()
            leaveOpenPayment()
            try await StartupHandler.restoreWallet(
                mnemonic: FakeSettings.mnemonic, bip39Passphrase: nil, isImport: isImport, writer: writer
            )
            XCTAssertNil(UserDefaults.standard.data(forKey: OnchainOpenPayments.storedKey))
            XCTAssertFalse(UserDefaults.standard.bool(forKey: OnchainOpenPayments.wasReadKey))
            XCTAssertEqual(core.opens.count, index + 1, "The start opens it, after the restore of the backup")
            XCTAssertFalse(FileManager.default.fileExists(atPath: markUrl.path))
            _ = try await service.open(walletIndex: 0)
            let restored = try await service.facts()
            XCTAssertTrue(restored.scanOwed)
            XCTAssertTrue(restored.isRestored, "import: \(isImport)")
            try Keychain.delete(key: seed)
        }
    }

    /// Without its record, the next wallet would pass for one updated in place as long as ldk-node's files are there.
    func testAWipeWhoseOnchainStoreCannotBeDeletedStopsThereAndCanRunAgain() async throws {
        snapshotAppDefaultsDomain()
        let fails = OSAllocatedUnfairLock(initialState: true)
        let wallet = makeWallet(wipeOnchainWallet: { _ in
            if fails.withLock({ $0 }) {
                throw StepFailure()
            }
        })
        wallet.totalOnchainSats = 5000
        await assertThrowsAsync { try await wallet.wipe() } _: { XCTAssertTrue($0 is StepFailure) }
        XCTAssertEqual(wallet.totalOnchainSats, 5000, "Nothing after it ran")

        fails.withLock { $0 = false }
        try await wallet.wipe()
        XCTAssertEqual(wallet.totalOnchainSats, 0)
    }

    func testASecondTapOnRetryDoesNothingWhileTheFirstRuns() async {
        let wallet = makeWallet()
        let hold = Hold()
        var retries = 0
        let retry: () async -> Void = {
            retries += 1
            await hold.wait()
        }
        let first = wallet.retryPaymentOnce(retry)
        XCTAssertNil(wallet.retryPaymentOnce(retry))
        hold.release()
        await first?.value
        XCTAssertEqual(retries, 1)
        XCTAssertFalse(wallet.isRetryingLightningPayment, "The next failure can be tried again")
    }

    /// An update from a version with ldk-node leaves its files, which only a wipe deletes.
    func testTheWipeDeletesTheFilesOfLdkNode() async throws {
        let walletIndex = 97
        let directory = Env.ldkStorage(walletIndex: walletIndex)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: directory.appendingPathComponent("ldk_node_data.sqlite"))
        try await Bitkit.LightningService.shared.wipeStorage(walletIndex: walletIndex)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        // A wallet made without the node has none
        try await Bitkit.LightningService.shared.wipeStorage(walletIndex: walletIndex)
    }
}
