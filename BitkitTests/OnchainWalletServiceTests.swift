@testable import Bitkit
import BitkitCore
import CryptoKit
import XCTest

/// `OnchainWalletService` on a stand-in for bitkit-core's wallet: what an open does on each error, the reveal floors,
/// and the recovery of a corrupt store.
final class OnchainWalletServiceTests: XCTestCase {
    private var directory: URL!
    private var log: CallLog!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)
    private let taproot = OnchainAccount(addressType: .taproot)
    private let legacy = OnchainAccount(addressType: .legacy)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        try settings.markCreated()
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func floorsUrl(_ walletIndex: Int = 0) -> URL {
        directory.appendingPathComponent("wallet\(walletIndex)/floors/floors.json")
    }

    private func storePath(_ walletIndex: Int = 0) -> String {
        directory.appendingPathComponent("wallet\(walletIndex)/onchain").path
    }

    private func makeFloorsUnreadable() throws {
        try FileManager.default.createDirectory(at: floorsUrl(), withIntermediateDirectories: true)
    }

    private func assertNotOpen(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await service.balance()
            XCTFail("the wallet is open", file: file, line: line)
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen, "\(error)", file: file, line: line)
        }
    }

    private func record(_ walletIndex: Int = 0) throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: walletIndex))
    }

    /// New addresses of the account are refused, and what needs none still answers.
    private func assertScanOwed(_ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        await assertNoNewAddress(account, file: file, line: line) { $0 is OnchainWalletScanOwed }
    }

    /// What ldk-node handed out of the account is not known, and it hands out no address before its scan.
    private func assertImportPending(_ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        await assertScanOwed(account, file: file, line: line)
        XCTAssertEqual(try? record().isImportOwed(account ?? nativeSegwit), true, file: file, line: line)
    }

    private func assertNoNewAddress(_ account: OnchainAccount?, file: StaticString, line: UInt, _ isExpected: (Error) -> Bool) async {
        do {
            let address = try await service.newAddress(account: account)
            XCTFail("index \(address.index) was handed out", file: file, line: line)
        } catch {
            XCTAssertTrue(isExpected(error), "\(error)", file: file, line: line)
        }
        do {
            _ = try await service.balance()
            _ = try await service.addressAt(account: nativeSegwit, keychain: .receive, index: 0)
            _ = try await service.spendableOutputs()
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    private func assertThrows(
        _ expected: OnchainWalletOpenError, file: StaticString = #filePath, line: UInt = #line, _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("no error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OnchainWalletOpenError, expected, "\(error)", file: file, line: line)
        }
    }

    // MARK: - Open

    func testOpenPassesTheSeedTheSettingsAndTheStorePath() async throws {
        settings.passphrase = "secret words"
        settings.addressTypes = (.taproot, [.nativeSegwit, .taproot, .legacy, .nativeSegwit])
        settings.electrumUrl = "ssl://electrum.example:50002"
        try settings.markCreated(walletIndex: 2)
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 2)

        let call = try XCTUnwrap(core.opens.first)
        XCTAssertEqual(call.mnemonic, FakeSettings.mnemonic)
        XCTAssertEqual(call.passphrase, "secret words")
        XCTAssertEqual(call.electrumUrl, "ssl://electrum.example:50002")
        XCTAssertEqual(call.storagePath, storePath(2))
        XCTAssertEqual(call.config.addressType, .taproot)
        XCTAssertEqual(call.config.addressTypesToMonitor, [.nativeSegwit, .legacy])
        XCTAssertTrue(call.config.onchainWalletAccounts.isEmpty)
        XCTAssertTrue(call.config.includeUntrustedPendingInSpendable)
        XCTAssertEqual(core.opens.count, 1)

        XCTAssertFalse(result.replacedCorruptStore)
        XCTAssertNil(result.owedScanStopGap)
        XCTAssertTrue(result.failedAccounts.isEmpty)
        XCTAssertNil(result.accountStoreError)
        XCTAssertFalse(wallet.calls.contains("fullScan(nil)"))
        XCTAssertFalse(wallet.calls.contains("sync"))
        XCTAssertTrue(core.deletes.isEmpty)
    }

    func testTheStoreDirectoryIsPreparedBeforeTheStoreIsOpened() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        XCTAssertEqual(log.entries.prefix(2), ["prepare \(storePath())", "open \(storePath())"])
    }

    func testAnOpenFailsWhenTheStoreDirectoryCannotBePrepared() async throws {
        settings.prepareError = CocoaError(.fileWriteNoPermission)
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("no error")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
        }
        XCTAssertTrue(core.opens.isEmpty)
    }

    func testAnEmptyPassphraseIsNoPassphrase() async throws {
        settings.passphrase = ""
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        XCTAssertNil(core.opens.first?.passphrase)
    }

    func testOpenLoadsTheTrackedWatchOnlyAccounts() async throws {
        let first = settings.addAccount(index: 1)
        let second = settings.addAccount(index: 4)
        core.willOpen()

        let result = try await service.open(walletIndex: 0)

        let accounts = try XCTUnwrap(core.opens.first?.config.onchainWalletAccounts)
        XCTAssertEqual(accounts.map(\.accountIndex), [1, 4])
        XCTAssertEqual(accounts.map(\.addressType), [.nativeSegwit, .nativeSegwit])
        XCTAssertEqual(accounts.map(\.xpub), [first.xpub, second.xpub])
        XCTAssertTrue(result.failedAccounts.isEmpty)
    }

    func testOpenStopsTheOpenWalletFirst() async throws {
        let first = core.willOpen()
        let second = core.willOpen()

        _ = try await service.open(walletIndex: 0)
        // The stand-in keeps one answer for every path, and wallet 1 has no store yet
        core.storeExists = false
        try settings.markCreated(walletIndex: 1)
        _ = try await service.open(walletIndex: 1)

        XCTAssertTrue(first.isStopped)
        XCTAssertFalse(second.isStopped)
        let stop = try XCTUnwrap(log.entries.firstIndex(of: "stop wallet1"))
        let reopen = try XCTUnwrap(log.entries.lastIndex(of: "open \(storePath(1))"))
        XCTAssertLessThan(stop, reopen)
        _ = try await service.newAddress(account: nil)
        XCTAssertEqual(second.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 0)
    }

    func testAnOpenWaitsForAnOpenThatIsRunning() async throws {
        let hold = Hold()
        let first = core.willOpen(hold: hold)
        let second = core.willOpen()
        let service = try XCTUnwrap(service)

        let firstOpen = Task { _ = try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        let secondOpen = Task { _ = try await service.open(walletIndex: 0) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(core.opens.count, 1, "the second open must not reach the store while the first holds it")

        hold.release()
        _ = try await firstOpen.value
        _ = try await secondOpen.value
        XCTAssertTrue(first.isStopped)
        XCTAssertFalse(second.isStopped)
    }

    /// A change of the address types asks first, and would be refused by a wallet that is about to be there.
    func testTheMonitoredTypesWaitForAWalletThatIsBeingOpened() async throws {
        let hold = Hold()
        core.willOpen(hold: hold)
        let service = try XCTUnwrap(service)
        let open = Task { _ = try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        let types = Task { try await service.monitoredAddressTypes() }
        try await Task.sleep(nanoseconds: 100_000_000)
        hold.release()
        try await open.value
        let monitored = try await types.value
        XCTAssertEqual(monitored, [.nativeSegwit])
    }

    func testAPendingRestoreKeepsTheWalletClosed() async {
        settings.isRestorePending = true
        await assertThrows(.restorePending) { _ = try await service.open(walletIndex: 0) }
        XCTAssertTrue(core.opens.isEmpty)
        XCTAssertTrue(log.entries.isEmpty)
    }

    func testAWipeThatIsAskedForKeepsTheWalletClosed() async {
        settings.allowsOpen = false
        await assertThrows(.wipePending) { _ = try await service.open(walletIndex: 0) }
        XCTAssertTrue(core.opens.isEmpty)
    }

    func testAMissingMnemonicKeepsTheWalletClosed() async {
        settings.hasMnemonic = false
        await assertThrows(.mnemonicNotFound) { _ = try await service.open(walletIndex: 0) }
        XCTAssertTrue(core.opens.isEmpty)
    }

    func testAKeychainErrorReachesTheCaller() async throws {
        settings.mnemonicError = KeychainError.failedToLoad
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is KeychainError, "\(error)")
        }
        XCTAssertTrue(core.opens.isEmpty)
    }

    // MARK: - Open: errors that leave the store alone

    func testAStoreOfAnotherSeedIsLeftAlone() async {
        core.willFail(.SeedMismatch)
        await assertThrows(.storeOfAnotherWallet) { _ = try await service.open(walletIndex: 0) }
        XCTAssertTrue(core.deletes.isEmpty)
        XCTAssertEqual(core.opens.count, 1)
        await assertNotOpen()
    }

    func testAStoreOfAnotherNetworkIsLeftAlone() async {
        core.willFail(.NetworkMismatch)
        await assertThrows(.storeOfAnotherWallet) { _ = try await service.open(walletIndex: 0) }
        XCTAssertTrue(core.deletes.isEmpty)
        XCTAssertEqual(core.opens.count, 1)
    }

    func testAStoreOfANewerVersionIsLeftAlone() async {
        core.willFail(.StoreUnsupportedVersion(found: 9))
        await assertThrows(.appUpdateRequired(storeVersion: 9)) { _ = try await service.open(walletIndex: 0) }
        XCTAssertTrue(core.deletes.isEmpty)
        XCTAssertEqual(core.opens.count, 1)
    }

    func testOtherErrorsReachTheCallerAndDeleteNothing() async throws {
        let errors: [OnchainWalletError] = [
            .Persistence(reason: "disk full"), .InvalidMnemonic, .InvalidServerUrl, .Internal(reason: "bug"), .InvalidInput(reason: "path"),
            .AccountXpubMismatch, .WalletStopped,
        ]
        for error in errors {
            core.willFail(error)
            do {
                _ = try await service.open(walletIndex: 0)
                XCTFail("no error for \(error)")
            } catch let thrown as OnchainWalletError {
                XCTAssertEqual(String(describing: thrown), String(describing: error))
            }
            await assertNotOpen()
        }
        XCTAssertEqual(core.opens.count, errors.count, "none of them is tried again without watch-only accounts to leave out")
        XCTAssertTrue(core.deletes.isEmpty)
    }

    // MARK: - Open: store in use

    func testAStoreInUseIsOpenedAfterTheLeftoverWalletIsStopped() async throws {
        let leftover = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        leftover.stopError = OnchainWalletError.Internal(reason: "runtime")
        do {
            try await service.stop()
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is OnchainWalletError)
        }
        await assertNotOpen()

        leftover.stopError = nil
        core.willFail(.StoreInUse)
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        XCTAssertEqual(leftover.calls.filter { $0 == "stop" }.count, 2)
        XCTAssertFalse(wallet.isStopped)
        XCTAssertTrue(core.deletes.isEmpty)
        _ = try await service.balance()
    }

    func testAStoreThatStaysInUseFailsTheOpenAndIsNotDeleted() async {
        core.willFail(.StoreInUse)
        core.willFail(.StoreInUse)
        await assertThrows(.storeInUse) { _ = try await service.open(walletIndex: 0) }
        XCTAssertEqual(core.opens.count, 2)
        XCTAssertTrue(core.deletes.isEmpty)
    }

    // MARK: - Open: corrupt store

    func testACorruptStoreIsReplacedRevealedToTheFloorsAndOwesAScan() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(floors: [nativeSegwit: 12, taproot: 3, legacy: 30])
        core.storeExists = true
        core.willFail(.StoreCorrupt(reason: "bad change set"))
        let wallet = core.willOpen()
        let floorStore = try XCTUnwrap(floorStore)
        var atDelete: OnchainWalletFloors?
        core.onDelete = { atDelete = try? floorStore.load(walletIndex: 0) }

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(core.deletes, [storePath()])
        XCTAssertEqual(atDelete?.requiredGap, 1000, "the scan the new store needs is on disk before the old store goes")
        XCTAssertEqual(
            log.entries,
            [
                "prepare \(storePath())", "open \(storePath())", "delete \(storePath())", "open \(storePath())",
                "wallet1 reveal nativeSegwit/0 to 12", "wallet1 reveal taproot/0 to 3",
            ],
            "an open makes no network call"
        )
        XCTAssertEqual(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 12)
        XCTAssertEqual(wallet.revealed[.init(addressType: .taproot, accountIndex: 0)], 3)
        XCTAssertNil(wallet.revealed[.init(addressType: .legacy, accountIndex: 0)], "legacy is not loaded")
        XCTAssertTrue(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        await assertScanOwed()
        await assertScanOwed(taproot)

        try await service.syncAndScan()

        XCTAssertEqual(wallet.calls.filter { $0 == "sync" || $0.hasPrefix("fullScan") }, ["sync", "fullScan(1000)"])
        let floors = try record()
        // Legacy is off, and is looked at because addresses of it were handed out
        XCTAssertEqual(floors.scanned, [nativeSegwit.floorKey, taproot.floorKey, legacy.floorKey])
        XCTAssertEqual(floors.floors, [nativeSegwit.floorKey: 12, taproot.floorKey: 3, legacy.floorKey: 30], "the floors outlive the store")
        // The next address is the one after the floor, not one handed out before
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 13)

        // The debt is paid: the next sync is a sync
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" || $0.hasPrefix("fullScan") }, ["sync", "fullScan(1000)", "sync"])
    }

    func testNoStoreIsOpenedOrDeletedWhileTheFloorsCannotBeRead() async throws {
        try makeFloorsUnreadable()
        core.willFail(.StoreCorrupt(reason: "bad"))

        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("no error")
        } catch {
            XCTAssertFalse(error is OnchainWalletError, "\(error)")
            XCTAssertFalse(error is OnchainWalletOpenError, "\(error)")
        }
        XCTAssertTrue(core.deletes.isEmpty)
        XCTAssertTrue(core.opens.isEmpty)
        await assertNotOpen()
    }

    func testACorruptStoreWhoseFloorsWereLostOwesTheWidestGap() async throws {
        try FileManager.default.createDirectory(at: floorsUrl().deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: floorsUrl())
        core.storeExists = true
        core.willFail(.StoreCorrupt(reason: "bad"))
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(core.deletes, [storePath()])
        XCTAssertTrue(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        try await service.syncAndScan()
        XCTAssertTrue(wallet.calls.contains("fullScan(1000)"), "\(wallet.calls)")
    }

    func testASecondCorruptStoreIsNotDeleted() async throws {
        core.willFail(.StoreCorrupt(reason: "first"))
        core.willFail(.StoreCorrupt(reason: "second"))

        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("no error")
        } catch let OnchainWalletError.StoreCorrupt(reason) {
            XCTAssertEqual(reason, "second")
        }
        XCTAssertEqual(core.deletes.count, 1)
        XCTAssertEqual(core.opens.count, 2)
        XCTAssertEqual(try record().requiredGap, 1000)
    }

    func testAFailedDeleteEndsTheOpen() async throws {
        core.willFail(.StoreCorrupt(reason: "bad"))
        core.deleteError = OnchainWalletError.StoreInUse

        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("no error")
        } catch OnchainWalletError.StoreInUse {}
        XCTAssertEqual(core.opens.count, 1)
        await assertNotOpen()
    }

    func testACorruptStoreAfterAPaidWideScanOwesTheWideGapAgain() async throws {
        try floorStore.seed(requiredGap: 1000, scanned: [nativeSegwit])
        core.storeExists = true
        core.willFail(.StoreCorrupt(reason: "bad"))
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertEqual(try record().scanned, [])
        await assertScanOwed()
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(1000)"])
    }

    func testAStoreReplacedAfterAPaidNarrowScanOwesTheRecoveryGap() async throws {
        try floorStore.seed(floors: [nativeSegwit: 5], requiredGap: 20, scanned: [nativeSegwit])
        core.storeExists = true
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.stop()

        core.willFail(.StoreCorrupt(reason: "bad"))
        core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000, "the replaced store knew payments a narrower scan does not reach")
    }

    // MARK: - Owed scans

    func testAFailedScanLeavesTheDebtAndTheNextSyncPaysIt() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        wallet.fullScanError = OnchainWalletError.Timeout
        _ = try await service.open(walletIndex: 0)

        do {
            try await service.syncAndScan()
            XCTFail("no error")
        } catch OnchainWalletError.Timeout {}
        await assertScanOwed()
        XCTAssertEqual(try record().scanned, [])

        wallet.fullScanError = nil
        try await service.syncAndScan()
        _ = try await service.newAddress(account: nil)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(50)", "fullScan(50)"])
    }

    func testADebtFromAnEarlierRunIsKeptAndTheOpenRunsNoScan() async throws {
        try floorStore.seed(requiredGap: 300)
        core.storeExists = true
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertFalse(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 300)
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
        await assertScanOwed()

        // Nor does a restart forget it
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
        core.willOpen()
        let again = try await service.open(walletIndex: 0)
        XCTAssertEqual(again.owedScanStopGap, 300)
        await assertScanOwed()
    }

    func testNoNewAddressIsHandedOutWhileTheScanRuns() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        await assertScanOwed()
        hold.release()
        try await sync.value

        _ = try await service.newAddress(account: nil)
    }

    func testASyncIsRefusedAtOnceWhileAScanRunsAndWorksRightAfterIt() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)

        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        do {
            try await service.sync()
            XCTFail("the sync ran beside the scan")
        } catch {
            XCTAssertTrue(error is OnchainScanRunning, "\(error)")
        }
        // Nor does a second scan
        let second = try await service.runOwedScan()
        XCTAssertFalse(second)
        XCTAssertFalse(wallet.calls.contains("sync"))
        // What needs no sync goes on
        _ = try await service.balance()
        try await service.drainEvents()
        hold.release()
        let ran = try await scan.value

        XCTAssertTrue(ran)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(50)"])
        try await service.sync()
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" }.count, 1)
        _ = try await service.newAddress(account: nil)
    }

    func testASyncNeverScansAndAScanThatIsNotOwedDoesNotRun() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.sync()
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
        await assertScanOwed()

        let first = try await service.runOwedScan()
        XCTAssertTrue(first)
        let second = try await service.runOwedScan()
        XCTAssertFalse(second)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }.count, 1)
    }

    func testNoScanStartsDuringASync() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.syncHold = hold
        let service = try XCTUnwrap(service)
        let sync = Task { try await service.sync() }
        await hold.waitUntilReached()
        let during = try await service.runOwedScan()
        XCTAssertFalse(during)
        hold.release()
        try await sync.value
        let after = try await service.runOwedScan()
        XCTAssertTrue(after)
    }

    func testASyncThatFailedLeavesTheWayFreeForAScan() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncError = OnchainWalletError.Timeout
        _ = try? await service.sync()
        let ran = try await service.runOwedScan()
        XCTAssertTrue(ran)
    }

    func testNoScanStartsDuringAServerChange() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.setServerHold = hold
        let service = try XCTUnwrap(service)
        let change = Task { _ = try await service.setElectrumServer("ssl://new.example:50002") }
        await hold.waitUntilReached()
        let during = try await service.runOwedScan()
        XCTAssertFalse(during)
        hold.release()
        try await change.value
        settings.electrumUrl = "ssl://new.example:50002"
        let after = try await service.runOwedScan()
        XCTAssertTrue(after)
    }

    func testAServerChangeRunsDuringAScanAndTheSameAddressChangesNothing() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()

        let askedServerInUse = try await service.setElectrumServer(settings.electrumUrl)
        XCTAssertFalse(askedServerInUse)
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("setServer") || $0 == "sync" })

        let askedNewServer = try await service.setElectrumServer("ssl://new.example:50002")
        XCTAssertTrue(askedNewServer)
        settings.electrumUrl = "ssl://new.example:50002"
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("setServer") || $0 == "sync" }.suffix(2), ["setServer ssl://new.example:50002", "sync"])

        // bitkit-core ends the scan, which stays owed and can start again
        wallet.fullScanError = OnchainWalletError.SyncSuperseded
        hold.release()
        do {
            _ = try await scan.value
            XCTFail("no error")
        } catch OnchainWalletError.SyncSuperseded {}
        await assertScanOwed()
        wallet.fullScanError = nil
        let again = try await service.runOwedScan()
        XCTAssertTrue(again)
    }

    func testAnAddressDoesNotWaitForARunningSync() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.syncHold = hold
        let service = try XCTUnwrap(service)
        let sync = Task { try await service.sync() }
        await hold.waitUntilReached()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        hold.release()
        try await sync.value
    }

    func testAScanRunsOnWhenItsCallerIsCancelled() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        wallet.failsScanWhenCancelled = true
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        scan.cancel()
        hold.release()
        _ = try? await scan.value

        XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey])
    }

    func testTheNextWalletSyncsWhileTheScanOfAStoppedOneStillEnds() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let first = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        first.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()

        let second = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.sync()
        let ran = try await service.runOwedScan()
        XCTAssertTrue(ran)
        XCTAssertEqual(second.calls.filter { $0 == "sync" || $0.hasPrefix("fullScan") }, ["sync", "fullScan(50)"])
        hold.release()
        _ = try? await scan.value
    }

    func testAScanThatFailsStaysOwedAndTheSyncBeforeItIsKept() async throws {
        try floorStore.seed(floors: [nativeSegwit: 5], requiredGap: 1000)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.fullScanError = OnchainWalletError.Timeout

        for _ in 0 ..< 3 {
            do {
                try await service.syncAndScan()
                XCTFail("the failed scan was not reported")
            } catch OnchainWalletError.Timeout {}
        }

        XCTAssertEqual(
            wallet.calls.filter { $0 == "sync" || $0.hasPrefix("fullScan") },
            ["sync", "fullScan(1000)", "sync", "fullScan(1000)", "sync", "fullScan(1000)"]
        )
        await assertScanOwed()
    }

    func testASyncThatFailsRunsNoScan() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncError = OnchainWalletError.Timeout

        do {
            try await service.syncAndScan()
            XCTFail("no error")
        } catch OnchainWalletError.Timeout {}

        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
    }

    func testAScanDoesNotCountForAnAccountThatWasNotRevealedToItsFloor() async throws {
        try floorStore.seed(floors: [nativeSegwit: 3, taproot: 200], requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.revealError = OnchainWalletError.Persistence(reason: "disk full")
        do {
            try await service.addMonitoredAddressType(.taproot)
            XCTFail("no error")
        } catch OnchainWalletError.Persistence {}

        // The reveal still fails when the scan starts: the scan looks from index 0 of taproot, not from 200
        try await service.syncAndScan()

        XCTAssertEqual(try record().scanned, [])
        await assertScanOwed(taproot)
        await assertScanOwed(nativeSegwit)

        // Once the account can be revealed, the scan starts from its floor and counts
        wallet.revealError = nil
        try await service.syncAndScan()
        XCTAssertEqual(wallet.revealed[.init(addressType: .taproot, accountIndex: 0)], 200)
        XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey, taproot.floorKey])
        let address = try await service.newAddress(account: taproot)
        XCTAssertEqual(address.index, 201)
    }

    func testARevealAtOrBelowTheFloorOwesNoScan() async throws {
        try floorStore.seed(floors: [nativeSegwit: 40], requiredGap: 20, scanned: [nativeSegwit])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let reveals = wallet.calls.filter { $0.hasPrefix("reveal") }

        // The import run a second time
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 40)
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 12)

        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("reveal") }, reveals)
        XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 41)
    }

    func testOnlyTheAccountsTheWalletSaysItScannedCount() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot, .legacy])
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        wallet.scanSkips = [.init(addressType: .taproot, accountIndex: 0)]
        wallet.scanSyncsOnly = [.init(addressType: .legacy, accountIndex: 0)]
        _ = try await service.open(walletIndex: 0)

        try await service.syncAndScan()

        XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey])
        _ = try await service.newAddress(account: nativeSegwit)
        await assertScanOwed(taproot)
        await assertScanOwed(legacy)
    }

    // MARK: - Requests that can go stale, and the balance of any address

    func testARequestThatWentStaleUsesUpNoAddress() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let before = wallet.calls.filter { $0.hasPrefix("newAddress") }.count

        do {
            _ = try await service.newAddress(account: nativeSegwit, isCurrent: { false })
            XCTFail("An address was handed out to a request that is no longer wanted")
        } catch is CancellationError {}

        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("newAddress") }.count, before)
        let address = try await service.newAddress(account: nativeSegwit, isCurrent: { true })
        let next = try await service.newAddress(account: nativeSegwit)
        XCTAssertEqual(next.index, address.index + 1)
    }

    func testAStaleRequestRevealsNothing() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let before = wallet.calls.filter { $0.hasPrefix("reveal") }

        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 7, isCurrent: { false })
            XCTFail("Addresses were revealed for a request that is no longer wanted")
        } catch is CancellationError {}
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("reveal") }, before)

        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 7, isCurrent: { true })
        XCTAssertGreaterThan(wallet.calls.filter { $0.hasPrefix("reveal") }.count, before.count)
    }

    func testTheBalanceOfAnAddressIsAskedOfTheWalletsServer() async throws {
        do {
            _ = try await service.addressBalanceSats(address: "someone")
            XCTFail("Asked without an open wallet")
        } catch is OnchainWalletNotOpen {}
        core.willOpen()
        _ = try await service.open(walletIndex: 0)

        let sats = try await service.addressBalanceSats(address: "someone")

        XCTAssertEqual(sats, 4321)
        XCTAssertTrue(log.entries.contains("balance of someone at \(settings.electrumUrl)"), "\(log.entries)")
        let server = try await service.serverUrl()
        XCTAssertEqual(server, settings.electrumUrl)
        _ = try await service.addressBalanceSats(address: "someone", electrumUrl: "tcp://other:50001")
        XCTAssertTrue(log.entries.contains("balance of someone at tcp://other:50001"), "\(log.entries)")
    }

    // MARK: - Accounts and reveals around a scan

    func testAnAddressTypeAddedDuringTheScanStillOwesOne() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        try await service.setPrimaryAddressType(.taproot)
        // bitkit-core plans its accounts when a scan starts, so taproot is not in the result
        hold.release()
        try await sync.value

        await assertScanOwed()
        await assertScanOwed(taproot)
        _ = try await service.newAddress(account: nativeSegwit)

        wallet.fullScanHold = nil
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }.count, 2)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.address, "taproot/0/0")
    }

    func testAWatchOnlyAccountAddedDuringTheScanStillOwesOne() async throws {
        let account = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        try await service.addAccount(account, xpub: FakeOnchainWallet.xpub)
        hold.release()
        try await sync.value

        await assertScanOwed(account)
        _ = try await service.newAddress(account: nil)
    }

    func testAnAddressTypeAddedAfterTheScanOwesOne() async throws {
        try floorStore.seed(requiredGap: 50, scanned: [nativeSegwit])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.addMonitoredAddressType(.taproot)

        await assertScanOwed(taproot)
        _ = try await service.newAddress(account: nativeSegwit)
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(50)"])
        _ = try await service.newAddress(account: taproot)
    }

    func testAScannedAddressTypeThatIsRemovedAndAddedAgainOwesNothing() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(floors: [nativeSegwit: 5, taproot: 7], requiredGap: 20, scanned: [nativeSegwit, taproot])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        // bitkit-core keeps the stored data of a type that is unloaded
        try await service.removeMonitoredAddressType(.taproot)
        try await service.addMonitoredAddressType(.taproot)

        let address = try await service.newAddress(account: taproot)
        XCTAssertEqual(address.index, 8)
        try await service.syncAndScan()
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
    }

    func testAnAddressTypeThatWasLoadedKeepsItsScan() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(requiredGap: 50, scanned: [nativeSegwit, taproot])
        core.storeExists = true
        core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.setPrimaryAddressType(.taproot)

        _ = try await service.newAddress(account: nil)
    }

    func testAnAddressTypeAddedToANewWalletIsNotBlocked() async throws {
        let wallet = core.willOpen()
        let result = try await service.open(walletIndex: 0)
        XCTAssertNil(result.owedScanStopGap)

        try await service.setPrimaryAddressType(.taproot)
        try await service.addAccount(OnchainAccount(addressType: .nativeSegwit, accountIndex: 1), xpub: FakeOnchainWallet.xpub)
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 5)
        try await service.sync()

        _ = try await service.newAddress(account: nil)
        _ = try await service.newAddress(account: nativeSegwit)
        _ = try await service.newAddress(account: OnchainAccount(addressType: .nativeSegwit, accountIndex: 1))
        try await service.syncAndScan()
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
        XCTAssertNil(try record().requiredGap)
    }

    func testARevealByTheCallerDuringTheScanStillOwesOne() async throws {
        // The scan is for taproot. Native segwit owes none, or the reveal would be refused.
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(requiredGap: 50, scanned: [nativeSegwit])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 30)
        hold.release()
        _ = try await sync.value

        await assertScanOwed()
        wallet.fullScanHold = nil
        try await service.syncAndScan()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
    }

    func testARevealByTheCallerAfterTheScanOwesASync() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(requiredGap: 50, scanned: [nativeSegwit, taproot])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 30)

        await assertScanOwed()
        _ = try await service.newAddress(account: taproot)
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, [])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
    }

    func testARevealOfAWatchOnlyAccountOwesTheScan() async throws {
        let watchOnly = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        try floorStore.seed(requiredGap: 1000, scanned: [nativeSegwit, watchOnly])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.addAccount(watchOnly, xpub: FakeOnchainWallet.xpub)

        try await service.revealReceiveAddresses(account: watchOnly, toIndex: 30)

        XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey])
        try await service.sync()
        await assertScanOwed(watchOnly)
        try await service.runOwedScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(1000)"])
        let address = try await service.newAddress(account: watchOnly)
        XCTAssertEqual(address.index, 31)
    }

    func testAnAccountWhoseRevealFailedHandsOutNothingBelowItsFloor() async throws {
        try floorStore.seed(floors: [taproot: 8])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.revealError = OnchainWalletError.Internal(reason: "store is busy")

        do {
            try await service.setPrimaryAddressType(.taproot)
            XCTFail("no error")
        } catch OnchainWalletError.Internal {}
        // The type is loaded and primary now, and not revealed
        XCTAssertNil(wallet.revealed[.init(addressType: .taproot, accountIndex: 0)])
        do {
            let address = try await service.newAddress(account: nil)
            XCTFail("handed out index \(address.index) below the floor")
        } catch OnchainWalletError.Internal {}

        wallet.revealError = nil
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 9)
    }

    func testARevealThatFailsLeavesTheSyncOwedAndNoScan() async throws {
        try floorStore.seed(requiredGap: 50, scanned: [nativeSegwit])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.revealError = OnchainWalletError.Persistence(reason: "disk full")
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 7)
            XCTFail("no error")
        } catch OnchainWalletError.Persistence {}
        // A sync does not pay for addresses the wallet does not have
        for _ in 0 ..< 2 {
            try await service.sync()
            XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey])
            XCTAssertEqual(try record().syncOwed, [nativeSegwit.floorKey])
        }
        wallet.revealError = nil
        await assertScanOwed()
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 8)
    }

    func testARevealOfAWatchOnlyAccountThatKeepsFailingTakesNoScanBack() async throws {
        let watchOnly = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        try floorStore.seed(requiredGap: 50, scanned: [nativeSegwit, watchOnly])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.addAccount(watchOnly, xpub: FakeOnchainWallet.xpub)
        wallet.revealError = OnchainWalletError.Persistence(reason: "disk full")
        for _ in 0 ..< 2 {
            do {
                try await service.revealReceiveAddresses(account: watchOnly, toIndex: 7)
                XCTFail("no error")
            } catch OnchainWalletError.Persistence {}
            XCTAssertTrue(try record().scanned.contains(watchOnly.floorKey))
            XCTAssertNil(try record().floors[watchOnly.floorKey])
        }
        wallet.revealError = nil
        try await service.revealReceiveAddresses(account: watchOnly, toIndex: 7)
        await assertScanOwed(watchOnly)
    }

    func testAnAccountLoadedWithAHighFloorIsRevealedToItAndBlocksNoOtherAccount() async throws {
        try floorStore.seed(floors: [nativeSegwit: 5, taproot: 20000])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.addMonitoredAddressType(.taproot)

        XCTAssertEqual(wallet.revealed[.init(addressType: .taproot, accountIndex: 0)], 20000)
        XCTAssertNil(try record().requiredGap)
        _ = try await service.newAddress(account: nativeSegwit)
        let address = try await service.newAddress(account: taproot)
        XCTAssertEqual(address.index, 20001)
    }

    // MARK: - Lost stores

    func testAnAppThatDiedBeforeTheDeleteRecoversAtTheNextOpen() async throws {
        try floorStore.seed(floors: [nativeSegwit: 4])
        core.storeExists = true
        core.willFail(.StoreCorrupt(reason: "bad"))
        core.deleteError = OnchainWalletError.Internal(reason: "the app died here")
        _ = try? await service.open(walletIndex: 0)
        XCTAssertEqual(try record().requiredGap, 1000)

        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
        core.deleteError = nil
        core.storeExists = true
        core.willFail(.StoreCorrupt(reason: "bad"))
        let wallet = core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertTrue(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertEqual(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 4)
        await assertScanOwed()
    }

    func testAnAppThatDiedAfterTheDeleteOwesTheWidestGap() async throws {
        try floorStore.seed(floors: [nativeSegwit: 4])
        core.storeExists = true
        core.willFail(.StoreCorrupt(reason: "bad"))
        core.willFail(.Internal(reason: "the app died here"))
        _ = try? await service.open(walletIndex: 0)
        XCTAssertEqual(core.deletes.count, 1)

        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
        let wallet = core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertFalse(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000, "a store that is gone owes the wide scan")
        XCTAssertEqual(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 4)
        await assertScanOwed()
    }

    func testAnAppThatDiedAfterTheScanAndBeforeItWasRecordedStillOwesIt() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        try FileManager.default.removeItem(at: floorsUrl())
        try makeFloorsUnreadable()
        hold.release()
        do {
            try await sync.value
            XCTFail("a scan that is not recorded was reported as done")
        } catch {}
    }

    func testAMissingStoreWithFloorsIsALostStore() async throws {
        try floorStore.seed(floors: [nativeSegwit: 8])
        core.storeExists = false
        let wallet = core.willOpen()
        let floorStore = try XCTUnwrap(floorStore)
        var atOpen: OnchainWalletFloors?
        core.onOpen = { atOpen = try? floorStore.load(walletIndex: 0) }

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(atOpen?.requiredGap, 1000, "the debt is on disk before bitkit-core makes a new store")
        XCTAssertFalse(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertTrue(core.deletes.isEmpty)
        await assertScanOwed()
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 9)
    }

    func testAMissingStoreOfAWalletThatWasOpenedBeforeIsALostStore() async throws {
        core.willOpen()
        let first = try await service.open(walletIndex: 0)
        XCTAssertNil(first.owedScanStopGap)
        try await service.stop()
        XCTAssertEqual(try record().floors, [:])

        // A sync reveals addresses in the store alone, so a store that was synced can be lost without a floor
        core.storeExists = false
        core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        await assertScanOwed()
    }

    func testAStoreLostAfterAPaidWideScanOwesTheScanAgain() async throws {
        core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        try await service.syncAndScan()
        _ = try await service.newAddress(account: nil)
        try await service.stop()
        XCTAssertEqual(try record().scanned, Set(OnchainLdkIndexImport.mainAccounts.map(\.floorKey)))

        core.storeExists = false
        let wallet = core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertEqual(try record().scanned, [])
        await assertScanOwed()
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 1)
    }

    func testAStoreWithoutItsFloorsOwesTheWidestGap() async throws {
        core.storeExists = true
        core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        await assertImportPending()
    }

    func testAStoreWhoseFloorsCannotBeMadeSenseOfOwesTheWidestGap() async throws {
        core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        try await service.stop()
        // The file was cut short
        let data = try Data(contentsOf: floorsUrl())
        try data.prefix(data.count / 2).write(to: floorsUrl())

        core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000, "the debt is not dropped with the file")
        await assertImportPending()
    }

    func testARecordThatBecomesUnreadableWhileTheWalletIsOpenReleasesNoAccount() async throws {
        try floorStore.seed(floors: [nativeSegwit: 5], requiredGap: 20)
        core.storeExists = true
        core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try Data("garbage".utf8).write(to: floorsUrl())

        await assertImportPending()
        var expected = OnchainWalletFloors.lost.raise(nativeSegwit, to: 5)
        expected.walletTag = FakeOnchainWallet.tag
        XCTAssertEqual(try record(), expected, "with the floors and the tag this session knows")
    }

    func testARecordDeletedWhileTheWalletIsOpenIsNotStartedAgainAsIfNothingWasHandedOut() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(floors: [nativeSegwit: 5, taproot: 70])
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try FileManager.default.removeItem(at: floorsUrl())

        // The floors of both types are gone, so neither hands out an address before a scan
        await assertImportPending()
        await assertImportPending(taproot)
        XCTAssertEqual(try record().requiredGap, 1000)
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(1000)"])
        _ = try await service.newAddress(account: nil)

        try await service.stop()
        core.willOpen()
        let result = try await service.open(walletIndex: 0)
        XCTAssertNil(result.owedScanStopGap)
        XCTAssertEqual(try record().requiredGap, 1000)
    }

    func testAWipeDuringASyncDoesNotBringTheRecordBack() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.syncHold = hold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        try await service.wipe(walletIndex: 0)
        hold.release()
        _ = try? await sync.value

        XCTAssertNil(try floorStore.load(walletIndex: 0))
    }

    func testAFloorOutOfRangeIsDroppedFromTheFileAndTheWalletOwesAScan() async throws {
        try floorStore.seed(floors: [nativeSegwit: UInt32.max, taproot: 6])
        core.storeExists = true
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000, "what the account handed out is not known")
        XCTAssertNil(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)])
        XCTAssertEqual(try record().floors, [taproot.floorKey: 6])
        // The floor is raised again from what the wallet hands out
        try await service.syncAndScan()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(try record().floors[nativeSegwit.floorKey], address.index)
    }

    func testALostStoreIsRevealedToAFloorPastWhatOneCallTakes() async throws {
        try floorStore.seed(floors: [nativeSegwit: 12000])
        core.storeExists = false
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertEqual(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 12000)
        XCTAssertEqual(
            wallet.calls.filter { $0.hasPrefix("reveal") },
            ["reveal nativeSegwit/0 to 12000", "reveal nativeSegwit/0 to 9999", "reveal nativeSegwit/0 to 12000"]
        )
        try await service.syncAndScan()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 12001, "no index that was handed out before the store was lost")
    }

    func testAnOpenCancelledBetweenTwoRevealStepsStopsTheWallet() async throws {
        try floorStore.seed(floors: [nativeSegwit: 50000])
        core.storeExists = true
        let wallet = core.willOpen()
        let hold = Hold()
        wallet.revealHold = hold
        let service = try XCTUnwrap(service)

        let open = Task { try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        open.cancel()
        hold.release()

        do {
            _ = try await open.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("reveal") }, ["reveal nativeSegwit/0 to 50000"])
        XCTAssertTrue(wallet.isStopped)
        await assertNotOpen()
    }

    // MARK: - Seeds used before

    func testASeedUsedBeforeOwesAScanFromItsFirstOpen() async throws {
        let wallet = core.willOpen()

        try settings.forgetCreation()
        let result = try await service.open(walletIndex: 0)

        XCTAssertFalse(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertTrue(core.deletes.isEmpty)
        await assertImportPending()

        // The indexes ldk-node handed out are imported by the sync, before its scan
        settings.ldkIndexes = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: 30, unidentifiedIndex: nil)]
        try await service.syncAndScan()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30])
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)

        // The gap is kept for good
        try await service.stop()
        core.willOpen()
        let again = try await service.open(walletIndex: 0)
        XCTAssertNil(again.owedScanStopGap)
        XCTAssertEqual(try record().requiredGap, 1000)
        try await service.addMonitoredAddressType(.taproot)
        await assertScanOwed(taproot)
    }

    func testARequestIsStillOwedWhenTheAppDiedBeforeTheOpenEnded() async throws {
        // bitkit-core has created the store, and the app dies before the record names the wallet
        let hold = Hold()
        let dying = core.willOpen()
        dying.xpubHold = hold
        let dead = try XCTUnwrap(service)
        try settings.forgetCreation()
        let open = Task { try await dead.open(walletIndex: 0) }
        await hold.waitUntilReached()
        XCTAssertTrue(core.storeExists)
        XCTAssertEqual(try record().requestedGap, 1000, "on disk before the store was opened")

        // The next start
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
        core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertNil(try record().requestedGap)
        await assertImportPending()
        hold.release()
        _ = try? await open.value
    }

    func testASeedThatWasNotCreatedHereOwesTheScanAfterEveryOpenThatFailed() async throws {
        try settings.forgetCreation()
        for _ in 0 ..< 2 {
            core.willFail(.InvalidServerUrl)
            _ = try? await service.open(walletIndex: 0)
            XCTAssertEqual(try record(), OnchainWalletFloors(requestedGap: 1000))
        }
        core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertTrue(result.importPending)
    }

    func testAnUnreadableRecordWithoutAStoreOwesTheRecoveryGap() async throws {
        try settings.forgetCreation()
        try FileManager.default.createDirectory(at: floorsUrl().deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: floorsUrl())
        try floorStore.seed(walletIndex: 1, floors: [nativeSegwit: 4])
        core.storeExists = false
        core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        await assertImportPending()
        XCTAssertEqual(try record(1), OnchainWalletFloors(floors: [nativeSegwit.floorKey: 4], walletTag: FakeOnchainWallet.tag))
    }

    func testARecordLostWhileTheWalletIsOpenKeepsTheFloorsOfTheSession() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        var last: UInt32 = 0
        for _ in 0 ..< 6 {
            last = try await service.newAddress(account: nil).index
        }
        try FileManager.default.removeItem(at: floorsUrl())
        try await service.syncAndScan()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: last])
        try await service.stop()

        // Then the store is lost too
        core.storeExists = false
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.syncAndScan()

        let next = try await service.newAddress(account: nil)
        XCTAssertEqual(next.index, last + 1)
    }

    func testTheRequestOfAnOpenThatFailedDoesNotReachANewWallet() async throws {
        try settings.forgetCreation()
        core.willFail(.InvalidServerUrl)
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("no error")
        } catch OnchainWalletError.InvalidServerUrl {}
        XCTAssertEqual(try record().requestedGap, 1000)

        // The restore was given up, and a new wallet is created at the same index
        try settings.markCreated()
        core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertNil(result.owedScanStopGap)
        XCTAssertFalse(result.importPending)
        _ = try await service.newAddress(account: nil)
    }

    func testAGapRaisedDuringAScanIsNotPaidByIt() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let floorStore = try XCTUnwrap(floorStore)

        let sync = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        try floorStore.update(walletIndex: 0) { $0?.requireGap(400) }
        hold.release()
        try await sync.value

        await assertScanOwed()
    }

    // MARK: - New wallets and wipes

    func testAFirstOpenOwesNoScan() async throws {
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertNil(result.owedScanStopGap)
        XCTAssertNil(try record().requiredGap)
        _ = try await service.newAddress(account: nil)
        try await service.syncAndScan()
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })

        // Nor does a wallet that is created after a wipe
        try await service.wipe(walletIndex: 0)
        XCTAssertNil(try floorStore.load(walletIndex: 0))
        try settings.markCreated()
        core.willOpen()
        let again = try await service.open(walletIndex: 0)
        XCTAssertNil(again.owedScanStopGap)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    func testAnAppThatDiedBetweenTheNewStoreAndItsRecordOwesOneScanTooMany() async throws {
        // The mark is gone by then, so that no address can have left while it was there
        let failing = core.willOpen()
        failing.xpubError = OnchainWalletError.Internal(reason: "the app died here")
        _ = try? await service.open(walletIndex: 0)
        XCTAssertTrue(core.storeExists)

        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
        core.willOpen()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
    }

    func testAWipeThatDiedHalfwayDoesNotBlockAnotherSeed() async throws {
        // The store of the wiped wallet is gone, its record is not
        try floorStore.seed(tag: "the wallet that was wiped", floors: [nativeSegwit: 300], requiredGap: 1000, scanned: [nativeSegwit])
        core.storeExists = false
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertNil(result.owedScanStopGap, "a new wallet owes nothing")
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("reveal") })
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        let floors = try record()
        XCTAssertEqual(floors.walletTag, FakeOnchainWallet.tag)
        XCTAssertEqual(floors.floors, [nativeSegwit.floorKey: 0])
        XCTAssertNil(floors.requiredGap)
        XCTAssertEqual(floors.scanned, [])
    }

    func testAWipeThatDiedHalfwayGivesARestoredSeedOnlyItsOwnDebts() async throws {
        try floorStore.seed(tag: "the wallet that was wiped", floors: [nativeSegwit: 300], requiredGap: 1000, scanned: [nativeSegwit, taproot])
        core.storeExists = false
        // ldk-node's store is there and has no index for the account
        settings.ldkIndexes = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: nil, unidentifiedIndex: nil)]
        let wallet = core.willOpen()

        try settings.forgetCreation()
        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("reveal") })
        await assertImportPending()
        try await service.syncAndScan()
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey])
    }

    func testAWipeThatDiedHalfwayOwesTheSameSeedTheWidestGap() async throws {
        try floorStore.seed(floors: [nativeSegwit: 300])
        core.storeExists = false
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertEqual(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 300)
    }

    func testAScanOfAWalletThatWasReplacedDoesNotCountForTheNewOne() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let first = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        first.fullScanHold = hold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        hold.release()
        _ = try? await sync.value

        await assertScanOwed()
    }

    func testAnOpenCancelledWhileTheOldWalletStopsOpensNothing() async throws {
        let hold = Hold()
        let first = core.willOpen()
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        first.stopHold = hold
        let service = try XCTUnwrap(service)

        let open = Task { try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        open.cancel()
        hold.release()

        do {
            _ = try await open.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(first.isStopped)
        XCTAssertEqual(core.opens.count, 1)
        await assertNotOpen()
    }

    // MARK: - Logs

    func testNoTransactionAndNoAddressReachesTheLogInAnError() {
        let txid = String(repeating: "0Fa1", count: 16)
        XCTAssertEqual(
            OnchainWalletService.redacted("\(txid):1 to bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080 failed at \(FakeOnchainWallet.xpub)"),
            "<txid>:1 to <address> failed at <key>"
        )
        XCTAssertEqual(OnchainWalletService.redacted("server 10.0.0.1:50001 timed out"), "server 10.0.0.1:50001 timed out")
    }

    func testNoSecretReachesTheLog() async throws {
        let passphrase = "correct horse battery staple"
        settings.passphrase = passphrase
        let good = settings.addAccount(index: 1)
        let bad = settings.addAccount(index: 2)
        settings.addAccount(index: 3, addressType: "futureType")
        let logFile = Bitkit.Logger.sessionLogFile
        let offset = (try? FileManager.default.attributesOfItem(atPath: logFile)[.size] as? UInt64) ?? 0

        core.willFail(.StoreCorrupt(reason: "descriptor \(FakeOnchainWallet.xpub) does not load"))
        core.willFail(.Internal(reason: "account \(FakeOnchainWallet.xpub)"))
        let wallet = core.willOpen()
        wallet.addAccountErrors[2] = OnchainWalletError.Internal(reason: "bad key \(FakeOnchainWallet.xpub)")
        wallet.fullScanError = OnchainWalletError.SyncFailed(reason: "server said \(FakeOnchainWallet.xpub)")
        let result = try await service.open(walletIndex: 0)
        XCTAssertEqual(result.failedAccounts.count, 2)
        wallet.stopError = OnchainWalletError.Internal(reason: "stop \(FakeOnchainWallet.xpub)")
        try? await service.stop()

        Bitkit.Logger.queue.sync {}
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: logFile))
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let written = try String(decoding: XCTUnwrap(handle.readToEnd()), as: UTF8.self)

        XCTAssertTrue(written.contains("is corrupt: descriptor <key> does not load"), "the reason is logged")
        XCTAssertTrue(written.contains("Failed to open on-chain wallet with watch-only accounts"))
        XCTAssertTrue(written.contains(bad.id.uuidString))
        XCTAssertFalse(written.contains(FakeSettings.mnemonic))
        XCTAssertFalse(written.contains("abandon"))
        XCTAssertFalse(written.contains(passphrase))
        XCTAssertFalse(written.contains(FakeOnchainWallet.xpub))
        XCTAssertFalse(written.contains(good.xpub))
        XCTAssertFalse(written.contains(bad.xpub))
    }

    func testExtendedKeysAreCutOutOfLoggedErrors() {
        let tpub = "tpubDC5FSnBiZDMmhiuCmWAYsLwgLYrrT9rAqvTySfuCCrgsWz8wxMXUS9Tb9iVMvcRbvFcAHGkMD5Kx8koh4GquNGNTfohfk7pgjhaPCdXpoba"
        let xprv = "xprv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi"
        for key in [FakeOnchainWallet.xpub, tpub, xprv] {
            let text = OnchainWalletService.redacted(OnchainWalletError.StoreCorrupt(reason: "wpkh([73c5da0a/84'/0'/0']\(key)/0/*) mismatch"))
            XCTAssertFalse(text.contains(key), text)
            XCTAssertTrue(text.contains("<key>/0/*) mismatch"), text)
        }
        XCTAssertEqual(OnchainWalletService.redacted("database disk image is malformed"), "database disk image is malformed")
    }

    // MARK: - Open: watch-only accounts

    func testAnAccountThatDoesNotLoadIsLeftOutAndReported() async throws {
        let good = settings.addAccount(index: 1)
        let bad = settings.addAccount(index: 2)
        let alsoGood = settings.addAccount(index: 3)
        core.willFail(.AccountXpubMismatch)
        let wallet = core.willOpen()
        wallet.addAccountErrors[2] = OnchainWalletError.AccountXpubMismatch

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(core.opens.map(\.config.onchainWalletAccounts.count), [3, 0])
        XCTAssertEqual(result.failedAccounts.map(\.recordId), [bad.id])
        guard case .AccountXpubMismatch = result.failedAccounts.first?.error as? OnchainWalletError else {
            return XCTFail("\(result.failedAccounts)")
        }
        XCTAssertEqual(wallet.accounts.map(\.accountIndex), [good.accountIndex, alsoGood.accountIndex])
        XCTAssertTrue(core.deletes.isEmpty)
        _ = try await service.balance()
    }

    func testAnyOpenErrorIsTriedAgainWithoutTheAccounts() async throws {
        settings.addAccount(index: 1)
        core.willFail(.Internal(reason: "account key derivation failed"))
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertTrue(result.failedAccounts.isEmpty, "the account loads on its own")
        XCTAssertEqual(wallet.accounts.map(\.accountIndex), [1])
    }

    func testAnErrorThatStaysWithoutTheAccountsReachesTheCaller() async throws {
        settings.addAccount(index: 1)
        core.willFail(.Persistence(reason: "disk"))
        core.willFail(.Persistence(reason: "disk again"))

        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("no error")
        } catch let OnchainWalletError.Persistence(reason) {
            XCTAssertEqual(reason, "disk again")
        }
        XCTAssertEqual(core.opens.map(\.config.onchainWalletAccounts.count), [1, 0])
        XCTAssertTrue(core.deletes.isEmpty)
    }

    func testErrorsThatAreNotAboutAnAccountAreNotTriedAgainWithoutThem() async throws {
        for error in [OnchainWalletError.InvalidMnemonic, .InvalidServerUrl, .SeedMismatch, .StoreUnsupportedVersion(found: 7)] {
            settings.addAccount(index: UInt32(settings.accounts.count + 1))
            let opensBefore = core.opens.count
            core.willFail(error)
            do {
                _ = try await service.open(walletIndex: 0)
                XCTFail("no error for \(error)")
            } catch {}
            XCTAssertEqual(core.opens.count, opensBefore + 1, "\(error)")
        }
        XCTAssertTrue(core.deletes.isEmpty)
    }

    func testACorruptStoreWithAccountsIsReplacedWithThem() async throws {
        settings.addAccount(index: 1)
        core.willFail(.StoreCorrupt(reason: "bad"))
        core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(core.opens.map(\.config.onchainWalletAccounts.count), [1, 1])
        XCTAssertTrue(result.replacedCorruptStore)
        XCTAssertTrue(result.failedAccounts.isEmpty)
    }

    func testARecordOfAnUnknownAddressTypeIsReported() async throws {
        let unknown = settings.addAccount(index: 1, addressType: "futureType")
        settings.addAccount(index: 2)
        core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(core.opens.first?.config.onchainWalletAccounts.map(\.accountIndex), [2])
        XCTAssertEqual(result.failedAccounts.map(\.recordId), [unknown.id])
        XCTAssertEqual(result.failedAccounts.first?.error as? OnchainWalletOpenError, .unsupportedAccount)
    }

    func testRecordsThatCannotBeReadDoNotKeepTheWalletClosed() async throws {
        settings.accountsError = CocoaError(.coderReadCorrupt)
        core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual((result.accountStoreError as? CocoaError)?.code, .coderReadCorrupt)
        XCTAssertEqual(core.opens.first?.config.onchainWalletAccounts.count, 0)
        _ = try await service.balance()
    }

    // MARK: - Open: failures after the store opened

    func testAFailedRevealToAFloorBlocksOnlyThatAccount() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(floors: [nativeSegwit: 3, taproot: 5])
        core.storeExists = true
        let wallet = core.willOpen()
        wallet.revealErrors = ["taproot/0": OnchainWalletError.Persistence(reason: "disk full")]

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.accountsBelowFloor, [taproot])
        XCTAssertFalse(wallet.isStopped)
        _ = try await service.balance()
        try await service.syncAndScan()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 4)
        do {
            let address = try await service.newAddress(account: taproot)
            XCTFail("handed out index \(address.index) below the floor")
        } catch OnchainWalletError.Persistence {}

        wallet.revealErrors = [:]
        let later = try await service.newAddress(account: taproot)
        XCTAssertEqual(later.index, 6)
    }

    func testAnOpenCancelledWhileTheStoreOpensStopsTheWallet() async throws {
        let hold = Hold()
        let wallet = core.willOpen(hold: hold)
        let service = try XCTUnwrap(service)

        let open = Task { _ = try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        open.cancel()
        hold.release()

        do {
            _ = try await open.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(wallet.isStopped)
        await assertNotOpen()

        // The store is free for the next open
        let next = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        XCTAssertFalse(next.isStopped)
    }

    func testACancelledOpenIsNotTriedAgain() async throws {
        let service = try XCTUnwrap(service)
        let hold = Hold()
        let first = core.willOpen(hold: hold)
        core.willOpen()

        // An account error would be tried again without the accounts
        settings.addAccount(index: 1)
        first.failsOpen = OnchainWalletError.AccountXpubMismatch
        let open = Task { _ = try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        open.cancel()
        hold.release()

        do {
            _ = try await open.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(core.opens.count, 1)
    }

    // MARK: - Floors

    func testANewAddressWritesItsFloor() async throws {
        settings.addressTypes = (.taproot, [.nativeSegwit])
        core.willOpen()
        _ = try await service.open(walletIndex: 0)

        let first = try await service.newAddress(account: nil)
        let second = try await service.newAddress(account: nil)
        let other = try await service.newAddress(account: nativeSegwit)

        XCTAssertEqual([first.index, second.index, other.index], [0, 1, 0])
        XCTAssertEqual(first.keychain, .receive)
        XCTAssertEqual(first.address, "taproot/0/0")
        XCTAssertEqual(try record().floors, [taproot.floorKey: 1, nativeSegwit.floorKey: 0])
    }

    func testFloorsAreKeptPerWalletIndex() async throws {
        try settings.markCreated(walletIndex: 3)
        core.willOpen()
        _ = try await service.open(walletIndex: 3)
        _ = try await service.newAddress(account: nil)

        XCTAssertEqual(try record(3).floors, [nativeSegwit.floorKey: 0])
        XCTAssertNil(try floorStore.load(walletIndex: 0))
    }

    func testNoAddressIsHandedOutWhenItsFloorCannotBeWritten() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try FileManager.default.removeItem(at: floorsUrl())
        try makeFloorsUnreadable()

        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("an address left without its floor")
        } catch {
            XCTAssertFalse(error is OnchainWalletNotOpen)
        }
    }

    func testANewAddressIsRefusedWhileNoWalletIsOpen() async throws {
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen)
        }
    }

    func testARevealRaisesTheFloor() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 40)

        XCTAssertEqual(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 40)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 40])
        await assertScanOwed()
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 41)
    }

    func testARevealTheWalletRefusesFailsNoLaterOpen() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.revealError = OnchainWalletError.InvalidIndex
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 9000)
            XCTFail("no error")
        } catch OnchainWalletError.InvalidIndex {}

        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
        let next = core.willOpen()
        next.revealError = OnchainWalletError.InvalidIndex
        _ = try await service.open(walletIndex: 0)
        _ = try await service.balance()
        try await service.sync()
        await assertScanOwed()
    }

    func testARevealOfATypeThatIsNotLoadedLeavesItsFloorAndHandsOutNothing() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        do {
            try await service.revealReceiveAddresses(account: legacy, toIndex: 9)
            XCTFail("no error")
        } catch OnchainWalletError.AccountNotRegistered {}
        XCTAssertEqual(try record().floors, [legacy.floorKey: 9])
        XCTAssertEqual(try record().syncOwed, [legacy.floorKey])
        // Syncs of the types that are loaded do not pay for it, and those types are not held back
        try await service.sync()
        XCTAssertEqual(try record().syncOwed, [legacy.floorKey])
        _ = try await service.newAddress(account: nil)

        try await service.addMonitoredAddressType(.legacy)
        await assertScanOwed(legacy)
        try await service.sync()
        let address = try await service.newAddress(account: legacy)
        XCTAssertEqual(address.index, 10)
    }

    func testARevealPastWhatOneCallTakesGoesThereInSteps() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 25000)

        XCTAssertEqual(wallet.revealed[.init(addressType: .nativeSegwit, accountIndex: 0)], 25000)
        XCTAssertEqual(
            wallet.calls.filter { $0.hasPrefix("reveal") },
            [
                "reveal nativeSegwit/0 to 25000", "reveal nativeSegwit/0 to 9999", "reveal nativeSegwit/0 to 25000",
                "reveal nativeSegwit/0 to 19999", "reveal nativeSegwit/0 to 25000",
            ]
        )
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 25000])
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 25001)
    }

    func testARevealPastTheLimitIsRefusedAndChangesNothing() async throws {
        let wallet = core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        try await service.syncAndScan()

        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 100_001)
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is OnchainRevealLimitError, "\(error)")
        }

        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("reveal") })
        XCTAssertEqual(try record().floors, [:])
        _ = try await service.newAddress(account: nil)
    }

    func testEveryOpenRevealsTheLoadedAccountsToTheirFloors() async throws {
        let watchOnly = OnchainAccount(addressType: .nativeSegwit, accountIndex: 2)
        settings.addAccount(index: 2)
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.seed(walletIndex: 0, tag: FakeOnchainWallet.tag)
        try floorStore.update(walletIndex: 0) { ($0 ?? OnchainWalletFloors()).raise(nativeSegwit, to: 7) }
        try floorStore.update(walletIndex: 0) { ($0 ?? OnchainWalletFloors()).raise(watchOnly, to: 999) }
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertFalse(result.replacedCorruptStore)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("reveal") }, ["reveal nativeSegwit/0 to 7", "reveal nativeSegwit/2 to 999"])
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
    }

    func testFloorsOfAnotherWalletAreNotRevealed() async throws {
        try floorStore.seed(walletIndex: 0, tag: "the wallet that was wiped")
        try floorStore.update(walletIndex: 0) { ($0 ?? OnchainWalletFloors()).raise(nativeSegwit, to: 300) }
        let wallet = core.willOpen()

        _ = try await service.open(walletIndex: 0)

        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("reveal") })
        let floors = try record()
        XCTAssertEqual(floors.floors, [:])
        XCTAssertEqual(floors.walletTag, FakeOnchainWallet.tag)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    func testTheWalletTagIsNotTheAccountKey() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)

        let stored = try XCTUnwrap(String(data: Data(contentsOf: floorsUrl()), encoding: .utf8))
        XCTAssertFalse(stored.contains(FakeOnchainWallet.xpub))
        XCTAssertEqual(try record().walletTag, FakeOnchainWallet.tag)
        XCTAssertEqual(FakeOnchainWallet.tag.count, 32)
    }

    func testAnAddressTypeThatIsLoadedIsRevealedToItsFloor() async throws {
        try floorStore.seed(walletIndex: 0, tag: FakeOnchainWallet.tag)
        try floorStore.update(walletIndex: 0) { ($0 ?? OnchainWalletFloors()).raise(taproot, to: 6) }
        try floorStore.update(walletIndex: 0) { ($0 ?? OnchainWalletFloors()).raise(legacy, to: 2) }
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("reveal") })

        try await service.addMonitoredAddressType(.taproot)
        try await service.setPrimaryAddressType(.legacy)

        XCTAssertEqual(
            wallet.calls.filter { !$0.hasPrefix("list") }.suffix(4),
            ["addAddressType taproot", "reveal taproot/0 to 6", "setPrimary legacy", "reveal legacy/0 to 2"]
        )
        let monitored = try await service.monitoredAddressTypes()
        XCTAssertEqual(monitored, [.legacy, .taproot, .nativeSegwit])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address, OnchainAddress(address: "legacy/0/3", index: 3, keychain: .receive))
    }

    func testAnAccountThatIsAddedIsRevealedToItsFloor() async throws {
        let account = OnchainAccount(addressType: .nativeSegwit, accountIndex: 5)
        try floorStore.seed(walletIndex: 0, tag: FakeOnchainWallet.tag)
        try floorStore.update(walletIndex: 0) { ($0 ?? OnchainWalletFloors()).raise(account, to: 999) }
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.addAccount(account, xpub: "xpub-5")

        XCTAssertEqual(wallet.calls.suffix(2), ["addAccount nativeSegwit/5", "reveal nativeSegwit/5 to 999"])
        let accounts = try await service.accounts()
        XCTAssertEqual(accounts, [account])

        try await service.removeAccount(account)
        let left = try await service.accounts()
        XCTAssertEqual(left, [])
        XCTAssertEqual(try record().floors, [account.floorKey: 999], "a removed account keeps its floor")
    }

    func testAnAccountThatFailsToLoadIsNotRevealed() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.addAccountErrors[5] = OnchainWalletError.AccountXpubMismatch

        do {
            try await service.addAccount(OnchainAccount(addressType: .nativeSegwit, accountIndex: 5), xpub: "wrong")
            XCTFail("no error")
        } catch OnchainWalletError.AccountXpubMismatch {}
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("reveal") })
    }

    // MARK: - Stop and wipe

    func testStopStopsTheWalletAndEveryCallFailsAfterIt() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.stop()
        try await service.stop()

        XCTAssertEqual(wallet.calls.filter { $0 == "stop" }.count, 1)
        await assertNotOpen()
        do {
            try await service.syncAndScan()
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen)
        }
    }

    func testWipeStopsTheWalletDeletesTheStoreAndForgetsTheFloors() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        _ = try await service.newAddress(account: nil)
        try floorStore.update(walletIndex: 1) { ($0 ?? OnchainWalletFloors()).raise(nativeSegwit, to: 4) }

        try await service.wipe(walletIndex: 0)

        XCTAssertTrue(wallet.isStopped)
        XCTAssertEqual(core.deletes, [storePath()])
        XCTAssertEqual(log.entries.suffix(2), ["stop wallet1", "delete \(storePath())"])
        XCTAssertNil(try floorStore.load(walletIndex: 0))
        XCTAssertEqual(try record(1).floors, [nativeSegwit.floorKey: 4])
        await assertNotOpen()
    }

    func testWipeFinishesWhileTheFloorsCannotBeRead() async throws {
        core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        _ = try? await service.newAddress(account: nil)
        // Not a file any more, so it cannot be read
        try FileManager.default.removeItem(at: floorsUrl())
        try makeFloorsUnreadable()

        try await service.wipe(walletIndex: 0)

        XCTAssertEqual(core.deletes, [storePath()])
        XCTAssertFalse(FileManager.default.fileExists(atPath: floorsUrl().path))
        // The next wallet at this index is a new one
        try settings.markCreated()
        core.willOpen()
        let result = try await service.open(walletIndex: 0)
        XCTAssertNil(result.owedScanStopGap)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    func testWipeRemovesTheTemporaryCopyOfAWriteThatDied() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        _ = try await service.newAddress(account: nil)
        let temporaryUrl = floorsUrl().appendingPathExtension("tmp")
        try Data(contentsOf: floorsUrl()).write(to: temporaryUrl)

        try await service.wipe(walletIndex: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryUrl.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: floorsUrl().path))
    }

    func testWipeRemovesATemporaryCopyWithoutARecord() async throws {
        let temporaryUrl = floorsUrl().appendingPathExtension("tmp")
        try FileManager.default.createDirectory(at: floorsUrl().deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: temporaryUrl)

        try await service.wipe(walletIndex: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryUrl.path))
    }

    func testARecordLostWhileTheWalletIsOpenGetsItsTagBack() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        for _ in 0 ..< 4 {
            _ = try await service.newAddress(account: nil)
        }
        try floorStore.remove(walletIndex: 0)

        await assertImportPending()

        XCTAssertEqual(try record().walletTag, FakeOnchainWallet.tag)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 3])
    }

    func testFloorsWithoutATagAreDroppedAndTheRecoveryScanIsOwed() async throws {
        for gap in [UInt32?.none, 50, 1000] {
            try floorStore.seed(tag: nil, floors: [nativeSegwit: 3], requiredGap: gap, scanned: gap == nil ? [] : [nativeSegwit])
            core.storeExists = true
            let wallet = core.willOpen()

            let result = try await service.open(walletIndex: 0)

            XCTAssertEqual(result.owedScanStopGap, 1000, "\(String(describing: gap))")
            XCTAssertEqual(try record().floors, [:])
            XCTAssertEqual(try record().scanned, [])
            XCTAssertEqual(try record().walletTag, FakeOnchainWallet.tag)
            XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("reveal") })
            // What was imported went with the floors
            XCTAssertTrue(try record().importOwed)
            await assertImportPending()
            try await service.wipe(walletIndex: 0)
        }
    }

    func testARecordWithoutATagSaysNothingOfItsScans() async throws {
        try floorStore.seed(tag: nil, requiredGap: 1000, scanned: [nativeSegwit])
        core.storeExists = true
        try settings.forgetCreation()
        core.willOpen()

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000, "no open of the wallet wrote that")
    }

    func testAStopDuringTheSyncBeforeAnOwedScanRunsNoScan() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let syncHold = Hold()
        let stopHold = Hold()
        wallet.syncHold = syncHold
        wallet.stopHold = stopHold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.syncAndScan() }
        await syncHold.waitUntilReached()
        let stop = Task { try await service.stop() }
        await stopHold.waitUntilReached()
        // The sync returns while the stop has the wallet, and the scan would be created now
        syncHold.release()
        try await Task.sleep(nanoseconds: 50_000_000)
        stopHold.release()
        do {
            try await sync.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen, "\(error)")
        }
        try await stop.value

        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
        XCTAssertEqual(try record().scanned, [])
    }

    func testWipeOfAnotherWalletLeavesTheOpenOne() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.wipe(walletIndex: 1)

        XCTAssertFalse(wallet.isStopped)
        XCTAssertEqual(core.deletes, [storePath(1)])
        _ = try await service.balance()
    }

    func testWipeKeepsTheFloorsWhenTheStoreCannotBeDeleted() async throws {
        core.willOpen()
        _ = try await service.open(walletIndex: 0)
        _ = try await service.newAddress(account: nil)
        core.deleteError = OnchainWalletError.Persistence(reason: "busy")

        do {
            try await service.wipe(walletIndex: 0)
            XCTFail("no error")
        } catch OnchainWalletError.Persistence {}

        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 0])
    }

    func testWipeStopsAWalletWhoseStopFailedBefore() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.stopError = OnchainWalletError.Internal(reason: "runtime")
        try? await service.stop()
        wallet.stopError = nil

        try await service.wipe(walletIndex: 0)

        XCTAssertEqual(wallet.calls.filter { $0 == "stop" }.count, 2)
        XCTAssertEqual(log.entries.suffix(2), ["stop wallet1", "delete \(storePath())"])
    }

    // MARK: - Electrum server

    func testAServerChangeSyncsWithTheNewServer() async throws {
        try settings.forgetCreation()
        settings.ldkReadError = nil
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        try await service.importLdkIndexes()
        try await service.setElectrumServer("ssl://new.example:50002")

        XCTAssertEqual(wallet.electrumUrl, "ssl://new.example:50002")
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("setServer") || $0 == "sync" }.suffix(2), ["setServer ssl://new.example:50002", "sync"])
        // It is a sync as any other: the wallet is complete now
        let facts = try await service.facts()
        XCTAssertTrue(facts.syncedOnce)
        XCTAssertTrue(facts.completeOnce)
    }

    func testAServerChangeGoesBackWhenTheSyncFails() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncError = OnchainWalletError.ServerNetworkMismatch

        do {
            try await service.setElectrumServer("ssl://other-network.example:50002")
            XCTFail("no error")
        } catch OnchainWalletError.ServerNetworkMismatch {}

        XCTAssertEqual(wallet.electrumUrl, settings.electrumUrl)
        XCTAssertEqual(
            wallet.calls.filter { $0.hasPrefix("setServer") || $0 == "sync" }.suffix(3), [
                "setServer ssl://other-network.example:50002",
                "sync",
                "setServer \(settings.electrumUrl)",
            ]
        )
    }

    func testAServerTheWalletRefusesChangesNothing() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.setServerError = OnchainWalletError.InvalidServerUrl

        do {
            try await service.setElectrumServer("nonsense")
            XCTFail("no error")
        } catch OnchainWalletError.InvalidServerUrl {}

        XCTAssertEqual(wallet.electrumUrl, settings.electrumUrl)
        XCTAssertFalse(wallet.calls.contains("sync"))
    }

    func testAServerChangeCancelledBeforeTheSyncGoesBackWithoutSyncing() async throws {
        let hold = Hold()
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.setServerHold = hold
        let service = try XCTUnwrap(service)

        let change = Task { _ = try await service.setElectrumServer("ssl://new.example:50002") }
        await hold.waitUntilReached()
        change.cancel()
        hold.release()

        do {
            try await change.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(wallet.electrumUrl, settings.electrumUrl)
        XCTAssertEqual(wallet.calls.suffix(2), ["setServer ssl://new.example:50002", "setServer \(settings.electrumUrl)"])
    }

    func testAServerChangeGoesBackWhenTheCallerWasCancelled() async throws {
        let hold = Hold()
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncHold = hold
        let service = try XCTUnwrap(service)

        let change = Task { _ = try await service.setElectrumServer("ssl://new.example:50002") }
        await hold.waitUntilReached()
        change.cancel()
        hold.release()

        do {
            try await change.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(wallet.electrumUrl, settings.electrumUrl)
    }

    // MARK: - The server the settings name

    /// A replayed or restored setting names another server than the wallet has.
    func testASyncMovesTheWalletToTheServerOfTheSettings() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let old = settings.electrumUrl
        settings.electrumUrl = "ssl://new.example:50002"

        wallet.syncError = OnchainWalletError.Connection(reason: "")
        do {
            try await service.sync()
            XCTFail("no error")
        } catch OnchainWalletError.Connection {}
        XCTAssertEqual(wallet.electrumUrl, old)
        XCTAssertEqual(wallet.serverCalls, ["setServer ssl://new.example:50002", "sync", "setServer \(old)"], "nothing more is asked of the old one")

        wallet.syncError = nil
        try await service.sync()
        XCTAssertEqual(wallet.electrumUrl, "ssl://new.example:50002")
        XCTAssertEqual(wallet.serverCalls.suffix(2), ["setServer ssl://new.example:50002", "sync"])

        // On the server of the settings it is a sync as before
        try await service.sync()
        XCTAssertEqual(wallet.serverCalls.suffix(2), ["sync", "sync"])
    }

    func testNoScanStartsOnAServerTheSettingsDoNotName() async throws {
        try floorStore.seed(requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        settings.electrumUrl = "ssl://new.example:50002"
        let before = try await service.runOwedScan()
        XCTAssertFalse(before)
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
        try await service.sync()
        let after = try await service.runOwedScan()
        XCTAssertTrue(after)
    }

    /// The settings screen moves the wallet first and saves the server when the node took it too.
    func testASyncDoesNotUndoAChoiceThatIsNotSavedYet() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let service = try XCTUnwrap(service)
        let old = settings.electrumUrl
        try await service.whileChoosingServer {
            try await service.setElectrumServer("ssl://new.example:50002")
            try await service.sync()
            XCTAssertEqual(wallet.electrumUrl, "ssl://new.example:50002")
        }
        // Not saved: the next sync takes it back
        try await service.sync()
        XCTAssertEqual(wallet.electrumUrl, old)
    }

    // MARK: - Calls that forward

    func testTheListedTransactionsHaveTheirHeights() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        func listed(_ txid: String, _ isConfirmed: Bool, _ height: UInt32?) -> OnchainWalletTransaction {
            OnchainWalletTransaction(
                txid: txid, amountSats: 0, feeSats: nil, isConfirmed: isConfirmed, confirmationHeight: height, confirmationBlockHash: nil,
                confirmationTime: nil, firstSeen: nil, lastSeen: nil
            )
        }
        wallet.listedTransactions = [listed("AA", true, 7), listed("bb", false, nil), listed("cc", false, 9)]
        let transactions = try await service.listedTransactions()
        XCTAssertEqual(transactions, ["aa": 7, "bb": 0, "cc": 0])
    }

    func testTheTipIsUnknownBeforeTheFirstSync() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let before = try await service.tipHeight()
        XCTAssertNil(before)
        wallet.tipHeight = 120
        let after = try await service.tipHeight()
        XCTAssertEqual(after, 120)
    }

    func testBalancesComeFromTheWallet() async throws {
        let wallet = core.willOpen()
        wallet.walletBalance = (1500, 1200)
        wallet.accountBalances["taproot/0"] = (700, 600)
        _ = try await service.open(walletIndex: 0)

        let whole = try await service.balance()
        let account = try await service.balance(account: taproot)

        XCTAssertEqual(whole, OnchainBalance(totalSats: 1500, spendableSats: 1200))
        XCTAssertEqual(account, OnchainBalance(totalSats: 700, spendableSats: 600))
    }

    func testAddressesAreDerivedWithoutRevealingThem() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)

        let change = try await service.addressAt(account: taproot, keychain: .change, index: 7)
        let range = try await service.addresses(account: nativeSegwit, keychain: .receive, start: 3, count: 2)

        XCTAssertEqual(change, OnchainAddress(address: "taproot/0/change/7", index: 7, keychain: .change))
        XCTAssertEqual(range.map(\.index), [3, 4])
        XCTAssertEqual(range.map(\.keychain), [.receive, .receive])
        XCTAssertTrue(wallet.revealed.isEmpty)
        XCTAssertEqual(try record().floors, [:])
    }

    func testCoinsAndQuotesUseSatPerKwu() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let coin = OnchainOutpoint(txid: String(repeating: "ab", count: 32), vout: 1)

        let coins = try await service.spendableOutputs()
        let selected = try await service.selectUtxos(targetSats: 500, satsPerVByte: 2, algorithm: .oldestFirst, from: [coin])
        let total = try await service.totalFee(address: "bcrt1qto", amountSats: 900, satsPerVByte: 3, utxos: nil)
        let quote = try await service.quoteSendAll(address: "bcrt1qto", satsPerVByte: 5, utxos: [coin])
        let cpfp = try await service.cpfpFeeRate(parentTxid: coin.txid, ownSatsPerVByte: 9)

        XCTAssertEqual(coins, [OnchainUtxo(outpoint: coin, valueSats: 1000)])
        XCTAssertEqual(selected, [OnchainUtxo(outpoint: coin, valueSats: 1000)])
        XCTAssertEqual(total, 750)
        XCTAssertEqual(quote, Bitkit.OnchainSendAllQuote(feeSats: 1250, recipientAmountSats: 5000, leftOutInputs: 2, leftOutSats: 300))
        XCTAssertEqual(cpfp, 3, "501 sat/kwu is rounded up to a whole sat/vB")
        XCTAssertEqual(
            wallet.calls.suffix(5),
            [
                "spendable", "select 500 @500 oldestFirst [\(coin.txid):1]", "totalFee bcrt1qto 900 @750 nil",
                "quoteSendAll bcrt1qto @1250 [\(coin.txid):1]", "cpfpRate \(coin.txid) urgent",
            ]
        )
    }

    /// A server without an estimate, as on regtest: the app's own rate is the target, and no other error asks for it.
    func testABoostUsesTheAppsRateOnlyWhenTheServerHasNoEstimate() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let txid = String(repeating: "ab", count: 32)

        wallet.cpfpRateError = .FeeEstimateUnavailable
        let rate = try await service.cpfpFeeRate(parentTxid: txid, ownSatsPerVByte: 4)
        XCTAssertEqual(rate, 9, "The rate for the target 4 sat/vB, rounded up")
        XCTAssertEqual(wallet.calls.suffix(2), ["cpfpRate \(txid) urgent", "cpfpRate \(txid) @1000"])

        for own in [nil, 0] as [UInt64?] {
            do {
                _ = try await service.cpfpFeeRate(parentTxid: txid, ownSatsPerVByte: own)
                XCTFail("There is no rate to use")
            } catch OnchainWalletError.FeeEstimateUnavailable {}
            XCTAssertEqual(wallet.calls.last, "cpfpRate \(txid) urgent")
        }

        wallet.cpfpRateError = .TransactionAlreadyConfirmed
        do {
            _ = try await service.cpfpFeeRate(parentTxid: txid, ownSatsPerVByte: 4)
            XCTFail("Another error is not for the app's rate")
        } catch OnchainWalletError.TransactionAlreadyConfirmed {}
        XCTAssertEqual(wallet.calls.last, "cpfpRate \(txid) urgent")
    }

    /// A payment whose inputs the server did not hand out. bitkit-core names no rate for it, and takes the one it is given.
    func testABoostOfAPaymentWithAnUnknownFeePaysTheAppsRate() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let txid = String(repeating: "ab", count: 32)
        wallet.cpfpRateError = .TransactionFeeUnknown

        let rate = try await service.cpfpFeeRate(parentTxid: txid, ownSatsPerVByte: 4)
        XCTAssertEqual(rate, 4)
        XCTAssertEqual(wallet.calls.last, "cpfpRate \(txid) urgent", "a target rate would be refused for the same reason")
        for own in [nil, 0] as [UInt64?] {
            do {
                _ = try await service.cpfpFeeRate(parentTxid: txid, ownSatsPerVByte: own)
                XCTFail("There is no rate to use")
            } catch OnchainWalletError.TransactionFeeUnknown {}
        }

        // Without an estimate the target is asked for first, and refused
        wallet.cpfpRateError = .FeeEstimateUnavailable
        wallet.cpfpTargetError = .TransactionFeeUnknown
        let unestimated = try await service.cpfpFeeRate(parentTxid: txid, ownSatsPerVByte: 4)
        XCTAssertEqual(unestimated, 4)
    }

    func testFeeRatesConvertBetweenVirtualBytesAndWeight() {
        XCTAssertEqual(OnchainWalletService.feeRate(satsPerVByte: 1).satPerKwu, 250)
        XCTAssertEqual(OnchainWalletService.feeRate(satsPerVByte: 5000).satPerKwu, 1_250_000)
        XCTAssertEqual(OnchainWalletService.feeRate(satsPerVByte: 0).satPerKwu, 0)
        XCTAssertEqual(OnchainWalletService.feeRate(satsPerVByte: .max).satPerKwu, .max, "saturates, and the wallet refuses it")

        XCTAssertEqual(OnchainWalletService.satsPerVByteCeil(OnchainFeeRate(satPerKwu: 250)), 1)
        XCTAssertEqual(OnchainWalletService.satsPerVByteCeil(OnchainFeeRate(satPerKwu: 251)), 2)
        XCTAssertEqual(OnchainWalletService.satsPerVByteCeil(OnchainFeeRate(satPerKwu: 500)), 2)
        XCTAssertEqual(OnchainWalletService.satsPerVByteCeil(OnchainFeeRate(satPerKwu: 0)), 0)
        XCTAssertEqual(OnchainWalletService.satsPerVByteCeil(OnchainFeeRate(satPerKwu: .max)), UInt64.max / 250 + 1)
    }

    func testAddressTypesConvertToTheWalletsAndBack() {
        let pairs: [(Bitkit.AddressType, OnchainAddressType)] = [
            (.legacy, .legacy), (.nestedSegwit, .nestedSegwit), (.nativeSegwit, .nativeSegwit), (.taproot, .taproot),
        ]
        XCTAssertEqual(pairs.count, Bitkit.AddressType.allAddressTypes.count)
        for (app, core) in pairs {
            XCTAssertEqual(app.core, core)
            XCTAssertEqual(Bitkit.AddressType(core: core), app)
        }
        XCTAssertEqual(OnchainKeychain.receive.core, .external)
        XCTAssertEqual(OnchainKeychain.change.core, .internal)
        XCTAssertEqual(OnchainKeychain(core: .external), .receive)
        XCTAssertEqual(OnchainKeychain(core: .internal), .change)
    }

    // MARK: - Where the store is

    func testTheStoreIsOutsideTheAppGroupAndPerNetworkAndWallet() throws {
        let store = OnchainWalletStorage.storeUrl(walletIndex: 2)
        let floors = OnchainWalletStorage.revealFloorsUrl(walletIndex: 2)
        let applicationSupport = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let group = try XCTUnwrap(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.bitkit"))

        for url in [store, floors] {
            XCTAssertTrue(url.standardizedFileURL.path.hasPrefix(applicationSupport.standardizedFileURL.path + "/"), url.path)
            XCTAssertFalse(url.resolvingSymlinksInPath().path.hasPrefix(group.resolvingSymlinksInPath().path), url.path)
            XCTAssertFalse(url.resolvingSymlinksInPath().path.hasPrefix(Env.appStorageUrl.resolvingSymlinksInPath().path), url.path)
        }
        XCTAssertTrue(store.path.hasSuffix("/unit-tests/\(Env.networkName)/wallet2/onchain"), store.path)
        XCTAssertNotEqual(store, OnchainWalletStorage.storeUrl(walletIndex: 0))
        XCTAssertFalse(floors.path.hasPrefix(store.path + "/"), "deleting the store must not take the floors with it")
    }

    func testTheStoreDirectoryIsProtectedUntilTheFirstUnlock() throws {
        let store = directory.appendingPathComponent("protected")
        try OnchainWalletStorage.prepareDirectory(store, isBackedUp: false)
        let file = store.appendingPathComponent("onchain_wallet.sqlite")
        try Data("x".utf8).write(to: file)

        // The simulator does not keep protection classes, so this only shows something on a device
        guard let directoryClass = try FileManager.default.attributesOfItem(atPath: store.path)[.protectionKey] as? FileProtectionType else {
            throw XCTSkip("this system reports no file protection class")
        }
        XCTAssertEqual(directoryClass, .completeUntilFirstUserAuthentication)
        let fileClass = try FileManager.default.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType
        XCTAssertEqual(fileClass, .completeUntilFirstUserAuthentication, "a file takes the class of its directory")
    }

    func testTheStoreDirectoryIsKeptOutOfBackups() throws {
        let store = directory.appendingPathComponent("store")
        try OnchainWalletStorage.prepareDirectory(store, isBackedUp: false)
        try OnchainWalletStorage.prepareDirectory(store, isBackedUp: false)

        XCTAssertEqual(try store.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }
}

// MARK: - Stand-ins

/// The calls in the order they were made, across the wallets and the store calls.
final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var entries: [String] {
        lock.withLock { stored }
    }

    func add(_ entry: String) {
        lock.withLock { stored.append(entry) }
    }
}

/// Suspends a stand-in call until the test lets it go on.
/// Names the task a test started, so that a fake can hold one caller and let another pass.
enum TestCaller {
    @TaskLocal static var name: String?
}

final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var isReleased = false
    private var isReached = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var reachedWaiter: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            isReached = true
            let reached = reachedWaiter
            reachedWaiter = nil
            if isReleased {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
            reached?.resume()
        }
    }

    func waitUntilReached() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isReached {
                lock.unlock()
                continuation.resume()
            } else {
                reachedWaiter = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        isReleased = true
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume()
    }
}

final class FakeSettings: @unchecked Sendable {
    static let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    var allowsOpen = true
    var isRestorePending = false
    var hasMnemonic = true
    var mnemonic = FakeSettings.mnemonic
    var mnemonicError: Error?
    var passphrase: String?
    var addressTypes: (selected: Bitkit.AddressType, monitored: [Bitkit.AddressType]) = (.nativeSegwit, [.nativeSegwit])
    var accounts: [Bitkit.WatchOnlyAccountRecord] = []
    var accountsError: Error?
    /// The highest indexes the reservation ledger holds, and an error when it cannot be read.
    var reservedIndexes: [Bitkit.AddressType: UInt32] = [:]
    var reservedError: Error?
    var electrumUrl = "ssl://electrum.example:50001"
    var prepareError: Error?

    /// What the read of ldk-node's indexes answers. An account that was asked for and is not named here is absent,
    /// so empty stands for a store ldk-node never wrote to.
    var ldkIndexes: [OnchainLdkRevealIndex] = []
    /// Answers `ldkIndexes` as it is, without the absent accounts.
    var ldkAnswerIsRaw = false
    var ldkReadError: Error?
    var ldkReadHold: Hold?
    var ldkNodeRan = false
    var ldkImportTimeout: TimeInterval = 30
    var ldkImportGrace: TimeInterval = 0.2
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var ldkReads: [(walletIndex: Int, suffixes: [String], mnemonic: String, passphrase: String?)] = []

    private let lock = NSLock()
    private let directory: URL
    private let log: CallLog

    init(directory: URL, log: CallLog) {
        self.directory = directory
        self.log = log
    }

    /// In the test's own directory.
    var createdMark: OnchainCreatedMark {
        let directory = directory
        return OnchainCreatedMark(fileUrl: { Self.markUrl(directory, $0) })
    }

    static func markUrl(_ directory: URL, _ walletIndex: Int = 0) -> URL {
        directory.appendingPathComponent("wallet\(walletIndex)/created/mark")
    }

    /// As the create flow does before it saves the seed: the wallet's next open is the first one of a new wallet.
    func markCreated(walletIndex: Int = 0) throws {
        try createdMark.write(walletIndex: walletIndex, mnemonic: mnemonic, passphrase: passphrase)
    }

    /// The seed was used before, as a restored one or one ldk-node ran.
    func forgetCreation(walletIndex: Int = 0) throws {
        try createdMark.delete(walletIndex: walletIndex)
    }

    @discardableResult
    func addAccount(index: UInt32, addressType: String = "nativeSegwit") -> Bitkit.WatchOnlyAccountRecord {
        let record = Bitkit.WatchOnlyAccountRecord(
            id: UUID(), walletIndex: 0, accountIndex: index, addressType: addressType, xpub: "xpub-\(index)", requestFingerprint: "request-\(index)",
            createdAt: 0, name: "Account \(index)", isTrackingEnabled: true, setupState: .active
        )
        accounts.append(record)
        return record
    }

    var seam: OnchainWalletEnvironment {
        OnchainWalletEnvironment(
            allowsOpen: { self.allowsOpen },
            isRestorePending: { self.isRestorePending },
            mnemonic: { _ in
                if let error = self.mnemonicError {
                    throw error
                }
                return self.hasMnemonic ? self.mnemonic : nil
            },
            passphrase: { _ in self.passphrase },
            addressTypes: { self.addressTypes },
            watchOnlyAccounts: { _ in
                if let error = self.accountsError {
                    throw error
                }
                return self.accounts
            },
            reservedIndexes: {
                if let error = self.reservedError {
                    throw error
                }
                return self.reservedIndexes
            },
            electrumUrl: { self.electrumUrl },
            storeUrl: { self.directory.appendingPathComponent("wallet\($0)/onchain") },
            prepareStoreDirectory: {
                if let error = self.prepareError {
                    throw error
                }
                self.log.add("prepare \($0.path)")
            },
            ldkNodeRan: { _ in self.ldkNodeRan },
            readLdkIndexes: { walletIndex, suffixes, mnemonic, passphrase in
                self.lock.withLock { self.ldkReads.append((walletIndex, suffixes, mnemonic, passphrase)) }
                self.log.add("readLdkIndexes")
                await self.ldkReadHold?.wait()
                if let error = self.ldkReadError {
                    throw error
                }
                let indexes = self.ldkIndexes
                if self.ldkAnswerIsRaw {
                    return indexes
                }
                let named = Set(indexes.map(\.storageSuffix))
                return indexes + suffixes.filter { !named.contains($0) }.map { OnchainLdkRevealIndex(storageSuffix: $0, state: .absent) }
            },
            ldkImportTimeout: ldkImportTimeout,
            ldkImportGrace: ldkImportGrace,
            now: { self.now }
        )
    }
}

final class FakeOnchainCore: @unchecked Sendable {
    struct OpenCall {
        let mnemonic: String
        let passphrase: String?
        let config: OnchainWalletConfig
        let electrumUrl: String
        let storagePath: String
    }

    private enum Outcome {
        case wallet(FakeOnchainWallet, Hold?)
        case failure(OnchainWalletError)
    }

    private let log: CallLog
    private let lock = NSLock()
    private var outcomes: [Outcome] = []
    private var storedOpens: [OpenCall] = []
    private var storedDeletes: [String] = []
    private var walletCount = 0

    var deleteError: Error?
    var onDelete: (() -> Void)?
    var onOpen: (() -> Void)?
    /// Whether a store file is there. bitkit-core makes one at an open when it is not.
    var storeExists = false

    init(log: CallLog) {
        self.log = log
    }

    var opens: [OpenCall] {
        lock.withLock { storedOpens }
    }

    var deletes: [String] {
        lock.withLock { storedDeletes }
    }

    /// The next open returns this wallet, after `hold` lets it.
    @discardableResult
    func willOpen(hold: Hold? = nil) -> FakeOnchainWallet {
        lock.withLock {
            walletCount += 1
            let wallet = FakeOnchainWallet(name: "wallet\(walletCount)", log: log)
            outcomes.append(.wallet(wallet, hold))
            return wallet
        }
    }

    func willFail(_ error: OnchainWalletError) {
        lock.withLock { outcomes.append(.failure(error)) }
    }

    var seam: OnchainWalletCore {
        OnchainWalletCore(
            open: { mnemonic, passphrase, config, electrumUrl, storagePath in
                let outcome: Outcome? = self.lock.withLock {
                    self.storedOpens.append(
                        OpenCall(mnemonic: mnemonic, passphrase: passphrase, config: config, electrumUrl: electrumUrl, storagePath: storagePath)
                    )
                    return self.outcomes.isEmpty ? nil : self.outcomes.removeFirst()
                }
                self.log.add("open \(storagePath)")
                self.onOpen?()
                switch outcome {
                case let .wallet(wallet, hold):
                    await hold?.wait()
                    if let error = wallet.failsOpen {
                        throw error
                    }
                    wallet.open(config: config, electrumUrl: electrumUrl)
                    self.storeExists = true
                    return wallet
                case let .failure(error):
                    throw error
                case nil:
                    throw OnchainWalletError.Internal(reason: "the test planned no further open")
                }
            },
            deleteStore: { storagePath in
                self.log.add("delete \(storagePath)")
                self.lock.withLock { self.storedDeletes.append(storagePath) }
                self.onDelete?()
                if let error = self.deleteError {
                    throw error
                }
                self.storeExists = false
            },
            storeExists: { _ in self.storeExists },
            addressBalanceSats: { address, electrumUrl in
                self.log.add("balance of \(address) at \(electrumUrl)")
                return 4321
            }
        )
    }
}

/// Keeps what bitkit-core's wallet would keep for the calls the service makes: the loaded accounts, the last revealed
/// index of each and the server.
final class FakeOnchainWallet: OnchainWalletHandle, @unchecked Sendable {
    static let xpub = "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYVUhLv1VMrjPC7PW6V"
    /// The first 16 bytes of the SHA-256 of `xpub`, in hex.
    static let tag = tag(of: xpub)

    static func tag(of xpub: String) -> String {
        SHA256.hash(data: Data(xpub.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private let name: String
    private let log: CallLog
    private let lock = NSLock()
    private var storedCalls: [String] = []
    private var state = State()

    private struct State {
        var primary = OnchainAddressType.nativeSegwit
        var monitored: [OnchainAddressType] = []
        var accounts: [OnchainWalletAccount] = []
        var revealed: [OnchainWalletAccount: UInt32] = [:]
        var electrumUrl = ""
        var isStopped = false
    }

    /// Another one stands for another seed.
    var accountXpub = FakeOnchainWallet.xpub
    var failsOpen: Error?
    var stopError: Error?
    var stopHold: Hold?
    var syncError: Error?
    var syncHold: Hold?
    /// Runs when a sync has its answer and has not returned it yet.
    var onSyncAnswered: (() async -> Void)?
    var fullScanError: Error?
    /// As a call that ends with its task: the service must not run the scan in its caller's.
    var failsScanWhenCancelled = false
    /// The highest paid index a full scan finds for native segwit, and reveals up to.
    var scanReveals: UInt32?
    /// The paid indexes of native segwit, found by a sync as far as bitkit-core asks: the first one until 20 addresses past
    /// the last revealed or paid one are unused, a later one the 25 past the last revealed one, once.
    var paid: Set<UInt32> = []
    private var foundPaid: Set<UInt32> = []
    /// The number of a sync that fails with the connection.
    var failingSync: Int?
    private var syncs = 0
    /// The highest paid index of native segwit a sync finds within its gap.
    var syncReveals: UInt32?
    var fullScanHold: Hold?
    /// Holds the listing of the accounts for the callers that run under this `TestCaller.name`.
    var listHolds: [String: Hold] = [:]
    var setServerHold: Hold?
    var revealError: Error?
    /// Reveals that fail for one account, by its label.
    var revealErrors: [String: Error] = [:]
    var xpubError: Error?
    var xpubHold: Hold?
    /// Accounts a full scan leaves out of its result or reports as synced only.
    var scanSkips: [OnchainWalletAccount] = []
    var scanSyncsOnly: [OnchainWalletAccount] = []
    var revealHold: Hold?
    var setServerError: Error?
    /// What adding an address type fails with, and what removing one does.
    var addTypeErrors: [String: Error] = [:]
    var removeTypeError: Error?
    /// What the server's estimate for a boost answers instead of a rate.
    var cpfpRateError: OnchainWalletError?
    var cpfpTargetError: OnchainWalletError?
    var addAccountErrors: [UInt32: Error] = [:]
    var walletBalance: (total: UInt64, spendable: UInt64) = (0, 0)
    var accountBalances: [String: (total: UInt64, spendable: UInt64)] = [:]

    init(name: String, log: CallLog) {
        self.name = name
        self.log = log
    }

    var calls: [String] {
        lock.withLock { storedCalls }
    }

    var serverCalls: [String] {
        calls.filter { $0.hasPrefix("setServer") || $0 == "sync" }
    }

    var tipHeight: UInt32 = 0
    /// Asked at every read of the status.
    var tipHash: () -> String = { "" }

    // The events are kept out of `calls`, so that the tests of the other calls read as they did before the pump

    private var storedEvents: [OnchainWalletEvent] = []
    private var storedEventCalls: [String] = []
    private var lastEventId: UInt64 = 0
    var listEventsError: Error?
    var acknowledgeError: Error?
    /// The acknowledgements that work before every later one fails, as for an app that died.
    var acknowledgeFailsAfter: Int?
    var listEventsHold: Hold?
    /// Reached after a read that found nothing and before it is answered.
    var listedNoEventsHold: Hold?
    /// Reached after the events were applied and before the wallet forgets them.
    var acknowledgeHold: Hold?
    /// The events the next sync and the next full scan store.
    var syncEvents: [OnchainWalletEvent] = []
    var fullScanEvents: [OnchainWalletEvent] = []

    var pendingEvents: [OnchainWalletEvent] {
        lock.withLock { storedEvents }
    }

    /// `list <count>` and `acknowledge <id>`, in the order they were called.
    var eventCalls: [String] {
        lock.withLock { storedEventCalls }
    }

    /// Stores the events as the wallet does: each gets the next id of the store.
    func addEvents(_ events: [OnchainWalletEvent]) {
        lock.withLock {
            for var event in events {
                lastEventId += 1
                event.id = lastEventId
                storedEvents.append(event)
            }
        }
    }

    /// The txids the wallet lists, apart from those of its pending `Received` and `Confirmed` events.
    var listedTxids: [String] = []
    var listTransactionsError: Error?
    /// Reached after the list was read.
    var listTransactionsHold: Hold?

    enum ListRead: CaseIterable {
        case records, transactions
    }

    /// Runs after the list was read and before it is returned.
    var onListRead: ((ListRead) async -> Void)?

    func listTransactions() async throws -> [OnchainWalletTransaction] {
        let listed = try readTransactions()
        await listTransactionsHold?.wait()
        await onListRead?(.transactions)
        return listed
    }

    private func readTransactions() throws -> [OnchainWalletTransaction] {
        try lock.withLock {
            guard !state.isStopped else { throw OnchainWalletError.WalletStopped }
            if let listTransactionsError {
                throw listTransactionsError
            }
            storedEventCalls.append("transactions")
            if let listedTransactions {
                return listedTransactions
            }
            return listedTxids.map {
                OnchainWalletTransaction(
                    txid: $0, amountSats: 0, feeSats: nil, isConfirmed: false, confirmationHeight: nil, confirmationBlockHash: nil,
                    confirmationTime: nil, firstSeen: nil, lastSeen: nil
                )
            }
        }
    }

    /// The most events one read returns, when that is less than was asked for.
    var eventsPerRead = Int.max

    func listPendingEvents(limit: UInt32) async throws -> [OnchainWalletEvent] {
        await listEventsHold?.wait()
        let events = try readEvents(limit)
        if events.isEmpty {
            await listedNoEventsHold?.wait()
        }
        return events
    }

    private func readEvents(_ limit: UInt32) throws -> [OnchainWalletEvent] {
        try lock.withLock {
            guard !state.isStopped else { throw OnchainWalletError.WalletStopped }
            if let listEventsError {
                throw listEventsError
            }
            let events = Array(storedEvents.prefix(min(Int(limit), eventsPerRead)))
            storedEventCalls.append("list \(events.count)")
            return events
        }
    }

    func acknowledgeEvents(upToId: UInt64) async throws {
        await acknowledgeHold?.wait()
        try lock.withLock {
            guard !state.isStopped else { throw OnchainWalletError.WalletStopped }
            if let acknowledgeError {
                throw acknowledgeError
            }
            if let left = acknowledgeFailsAfter {
                guard left > 0 else { throw OnchainWalletError.Persistence(reason: "died") }
                acknowledgeFailsAfter = left - 1
            }
            storedEventCalls.append("acknowledge \(upToId)")
            storedEvents.removeAll { $0.id <= upToId }
        }
    }

    var isStopped: Bool {
        lock.withLock { state.isStopped }
    }

    var revealed: [OnchainWalletAccount: UInt32] {
        lock.withLock { state.revealed }
    }

    var accounts: [OnchainWalletAccount] {
        lock.withLock { state.accounts }
    }

    var electrumUrl: String {
        lock.withLock { state.electrumUrl }
    }

    /// The store as an earlier run left it.
    func restore(_ revealed: [OnchainWalletAccount: UInt32]) {
        lock.withLock { state.revealed = revealed }
    }

    func open(config: OnchainWalletConfig, electrumUrl: String) {
        lock.withLock {
            state.primary = config.addressType
            state.monitored = config.addressTypesToMonitor
            state.accounts = config.onchainWalletAccounts.map { OnchainWalletAccount(addressType: $0.addressType, accountIndex: $0.accountIndex) }
            state.electrumUrl = electrumUrl
        }
    }

    /// Records the call and runs `work` on the state, unless the wallet is stopped.
    private func call<T>(_ entry: String, logsAcrossWallets: Bool = false, _ work: (inout State) throws -> T) throws -> T {
        if logsAcrossWallets {
            log.add("\(name) \(entry)")
        }
        return try lock.withLock {
            storedCalls.append(entry)
            guard !state.isStopped else { throw OnchainWalletError.WalletStopped }
            return try work(&state)
        }
    }

    private static func label(_ addressType: OnchainAddressType, _ accountIndex: UInt32) -> String {
        "\(Bitkit.AddressType(core: addressType).stringValue)/\(accountIndex)"
    }

    private func requireLoaded(_ state: State, _ addressType: OnchainAddressType, _ accountIndex: UInt32) throws {
        let isLoaded = accountIndex == 0
            ? state.primary == addressType || state.monitored.contains(addressType)
            : state.accounts.contains(OnchainWalletAccount(addressType: addressType, accountIndex: accountIndex))
        guard isLoaded else { throw OnchainWalletError.AccountNotRegistered }
    }

    func sync() async throws -> OnchainSyncResult {
        let planned = lock.withLock { loadedAccounts(state) }
        await syncHold?.wait()
        // What a sync finds is stored with its events, also when the sync fails after that
        addEvents(syncEvents)
        syncEvents = []
        let result = try answerSync()
        // As bitkit-core does when an account was unloaded meanwhile, after it stored what it found for the others
        guard lock.withLock({ planned.isSubset(of: loadedAccounts(state)) }) else { throw OnchainWalletError.SyncSuperseded }
        await onSyncAnswered?()
        return result
    }

    private func loadedAccounts(_ state: State) -> Set<OnchainWalletAccount> {
        Set(([state.primary] + state.monitored).map { OnchainWalletAccount(addressType: $0, accountIndex: 0) } + state.accounts)
    }

    private func answerSync() throws -> OnchainSyncResult {
        try call("sync") { state in
            if let syncError {
                throw syncError
            }
            if let syncReveals {
                let account = OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)
                state.revealed[account] = max(state.revealed[account] ?? 0, syncReveals)
            }
            syncs += 1
            if syncs == failingSync {
                throw OnchainWalletError.Connection(reason: "")
            }
            let account = OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)
            let isFirst = syncs == 1
            var reach = state.revealed[account].map { $0 + (isFirst ? 20 : 25) } ?? (isFirst ? 19 : 24)
            if isFirst {
                while let last = paid.filter({ $0 <= reach }).max(), last + 20 > reach {
                    reach = last + 20
                }
            }
            let found = paid.filter { $0 <= reach }.subtracting(foundPaid)
            foundPaid.formUnion(found)
            listedTxids += found.sorted().map { "paid-\($0)" }
            if let last = found.max() {
                state.revealed[account] = max(state.revealed[account] ?? 0, last)
            }
            return OnchainSyncResult(
                syncedAccounts: [OnchainAccountSyncResult(account: account, kind: isFirst ? .fullScan : .incremental)], tipHeight: tipHeight,
                joined: false
            )
        }
    }

    /// The accounts are the ones loaded when the scan begins, as in bitkit-core.
    func fullScan(stopGap: UInt32?) async throws -> OnchainSyncResult {
        let planned = lock.withLock {
            ([state.primary] + state.monitored).map { OnchainWalletAccount(addressType: $0, accountIndex: 0) } + state.accounts
        }
        await fullScanHold?.wait()
        if failsScanWhenCancelled {
            try Task.checkCancellation()
        }
        addEvents(fullScanEvents)
        fullScanEvents = []
        return try call("fullScan(\(stopGap.map(String.init) ?? "nil"))", logsAcrossWallets: true) { state in
            if let fullScanError {
                throw fullScanError
            }
            if let scanReveals {
                let account = OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)
                state.revealed[account] = max(state.revealed[account] ?? 0, scanReveals)
            }
            let synced = planned.filter { !scanSkips.contains($0) }.map {
                OnchainAccountSyncResult(account: $0, kind: scanSyncsOnly.contains($0) ? .incremental : .fullScan)
            }
            return OnchainSyncResult(syncedAccounts: synced, tipHeight: tipHeight, joined: false)
        }
    }

    func setElectrumServer(electrumUrl: String) async throws {
        await setServerHold?.wait()
        setServerHold = nil
        try call("setServer \(electrumUrl)") { state in
            if let setServerError {
                throw setServerError
            }
            state.electrumUrl = electrumUrl
        }
    }

    func status() async throws -> OnchainWalletStatus {
        try call("status") { OnchainWalletStatus(tipHeight: tipHeight, tipHash: tipHash(), latestSyncTimestamp: nil, electrumUrl: $0.electrumUrl) }
    }

    func stop() async throws {
        await stopHold?.wait()
        log.add("stop \(name)")
        try lock.withLock {
            storedCalls.append("stop")
            if let stopError {
                throw stopError
            }
            state.isStopped = true
        }
    }

    func balance() async throws -> OnchainWalletBalance {
        try call("balance") { _ in
            OnchainWalletBalance(
                totalSats: walletBalance.total, spendableSats: walletBalance.spendable, confirmedSats: 0, trustedPendingSats: 0,
                untrustedPendingSats: 0, immatureSats: 0
            )
        }
    }

    func getBalanceForOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> OnchainAddressTypeBalance {
        try call("accountBalance") { _ in
            let balance = accountBalances[Self.label(addressType, accountIndex)] ?? (0, 0)
            return OnchainAddressTypeBalance(totalSats: balance.total, spendableSats: balance.spendable)
        }
    }

    func newAddressInfoForAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> OnchainAddressInfo {
        try call("newAddress \(Self.label(addressType, accountIndex))") { state in
            try requireLoaded(state, addressType, accountIndex)
            let account = OnchainWalletAccount(addressType: addressType, accountIndex: accountIndex)
            let index = state.revealed[account].map { $0 + 1 } ?? 0
            state.revealed[account] = index
            return OnchainAddressInfo(index: index, address: "\(Self.label(addressType, accountIndex))/\(index)", keychain: .external)
        }
    }

    func addressInfoForAccountAtIndex(
        addressType: OnchainAddressType, accountIndex: UInt32, keychain: OnchainKeychainKind, index: UInt32
    ) async throws -> OnchainAddressInfo {
        try call("addressAt") { _ in
            let chain = keychain == .internal ? "change/" : ""
            return OnchainAddressInfo(index: index, address: "\(Self.label(addressType, accountIndex))/\(chain)\(index)", keychain: keychain)
        }
    }

    func addressInfosForAccount(
        addressType: OnchainAddressType, accountIndex: UInt32, keychain: OnchainKeychainKind, startIndex: UInt32, count: UInt32
    ) async throws -> [OnchainAddressInfo] {
        try call("addresses") { _ in
            (startIndex ..< startIndex + count).map {
                OnchainAddressInfo(
                    index: $0, address: "\(Self.label(addressType, accountIndex))/\(keychain == .internal ? "change/" : "")\($0)", keychain: keychain
                )
            }
        }
    }

    /// One call goes 10,000 addresses past the last revealed one, as in bitkit-core.
    func revealReceiveAddressesToAccount(addressType: OnchainAddressType, accountIndex: UInt32, index: UInt32) async throws {
        // bitkit-core does nothing for an index it has
        if revealError == nil,
           lock.withLock({ state.revealed[OnchainWalletAccount(addressType: addressType, accountIndex: accountIndex)].map { $0 >= index } }) == true
        {
            return
        }
        await revealHold?.wait()
        try call("reveal \(Self.label(addressType, accountIndex)) to \(index)", logsAcrossWallets: true) { state in
            if let revealError = revealError ?? revealErrors[Self.label(addressType, accountIndex)] {
                throw revealError
            }
            try requireLoaded(state, addressType, accountIndex)
            let account = OnchainWalletAccount(addressType: addressType, accountIndex: accountIndex)
            let maxIndex = state.revealed[account].map { $0 + 10000 } ?? 9999
            guard index <= maxIndex else { throw OnchainWalletError.RevealLimitExceeded(maxIndex: maxIndex) }
            state.revealed[account] = max(state.revealed[account] ?? 0, index)
        }
    }

    func listMonitoredAddressTypes() async throws -> [OnchainAddressType] {
        if let caller = TestCaller.name {
            await listHolds[caller]?.wait()
        }
        return try call("listAddressTypes") { [$0.primary] + $0.monitored }
    }

    func addAddressTypeToMonitor(addressType: OnchainAddressType) async throws {
        try call("addAddressType \(Self.label(addressType, 0).dropLast(2))") { state in
            if let error = addTypeErrors[Bitkit.AddressType(core: addressType).stringValue] {
                throw error
            }
            guard state.primary != addressType else { throw OnchainWalletError.AddressTypeIsPrimary }
            guard !state.monitored.contains(addressType) else { throw OnchainWalletError.AddressTypeAlreadyMonitored }
            state.monitored.append(addressType)
        }
    }

    func removeAddressTypeFromMonitor(addressType: OnchainAddressType) async throws {
        try call("removeAddressType") { state in
            if let removeTypeError {
                throw removeTypeError
            }
            guard state.monitored.contains(addressType) else { throw OnchainWalletError.AddressTypeNotMonitored }
            state.monitored.removeAll { $0 == addressType }
        }
    }

    func setPrimaryAddressType(addressType: OnchainAddressType) async throws {
        try call("setPrimary \(Self.label(addressType, 0).dropLast(2))") { state in
            guard state.primary != addressType else { return }
            state.monitored.removeAll { $0 == addressType }
            state.monitored.append(state.primary)
            state.primary = addressType
        }
    }

    func exportOnchainWalletAccountXpub(addressType _: OnchainAddressType, accountIndex _: UInt32) async throws -> String {
        await xpubHold?.wait()
        return try call("exportXpub") { _ in
            if let xpubError {
                throw xpubError
            }
            return accountXpub
        }
    }

    func addOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32, xpub _: String) async throws {
        try call("addAccount \(Self.label(addressType, accountIndex))") { state in
            if let error = addAccountErrors[accountIndex] {
                throw error
            }
            let account = OnchainWalletAccount(addressType: addressType, accountIndex: accountIndex)
            if !state.accounts.contains(account) {
                state.accounts.append(account)
            }
        }
    }

    func removeOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws {
        try call("removeAccount") { state in
            state.accounts.removeAll { $0 == OnchainWalletAccount(addressType: addressType, accountIndex: accountIndex) }
        }
    }

    func listOnchainWalletAccounts() async throws -> [OnchainWalletAccount] {
        try call("listAccounts") { $0.accounts }
    }

    static func coin(_ txid: String, vout: UInt32 = 1) -> OnchainWalletUtxo {
        OnchainWalletUtxo(
            txid: txid, vout: vout, valueSats: 1000, address: nil, account: OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0),
            keychain: .external, derivationIndex: 0, isConfirmed: true, confirmationHeight: 1
        )
    }

    private static func label(_ coins: [OnchainOutPoint]?) -> String {
        coins.map { "[" + $0.map { "\($0.txid):\($0.vout)" }.joined(separator: ",") + "]" } ?? "nil"
    }

    func listSpendableOutputs() async throws -> [OnchainWalletUtxo] {
        try call("spendable") { _ in spendableCoins ?? [Self.coin(String(repeating: "ab", count: 32))] }
    }

    // Sending. The prepare calls are kept out of `calls`, as the events are.

    /// The transactions the wallet lists, in place of `listedTxids`.
    var listedTransactions: [OnchainWalletTransaction]?
    var spendableCoins: [OnchainWalletUtxo]?
    var broadcastRecords: [OnchainPendingBroadcast] = []
    var listBroadcastsError: Error?
    /// What a rebroadcast answers or throws. A dropped record is `unknown` from an answer on, as in bitkit-core.
    var onRebroadcast: (String) throws -> OnchainRebroadcastResult = { .accepted(txid: $0) }
    private var storedRebroadcasts: [String] = []

    var rebroadcasts: [String] {
        lock.withLock { storedRebroadcasts }
    }

    /// What a prepare call returns or throws, by its label.
    var onPrepare: (String) throws -> FakePreparedSend = { _ in FakePreparedSend() }
    private var storedPrepares: [String] = []

    /// `send <address> <sats> @<rate> <coins>`, `sendAll <address> @<rate> <coins>`, `bump <txid> @<rate>` and
    /// `child <txid> @<rate> <destination>`, in the order they were called.
    var prepares: [String] {
        lock.withLock { storedPrepares }
    }

    static func transaction(_ txid: String, confirmed: Bool = false, feeSats: UInt64? = nil, height: UInt32? = nil) -> OnchainWalletTransaction {
        OnchainWalletTransaction(
            txid: txid, amountSats: 0, feeSats: feeSats, isConfirmed: confirmed, confirmationHeight: confirmed ? height ?? 100 : nil,
            confirmationBlockHash: nil, confirmationTime: nil, firstSeen: nil, lastSeen: nil
        )
    }

    static func spendableCoin(_ outpoint: OnchainOutpoint) -> OnchainWalletUtxo {
        var coin = coin(outpoint.txid)
        coin.vout = outpoint.vout
        return coin
    }

    private func prepare(_ label: String) throws -> any PreparedOnchainSendProtocol {
        try lock.withLock {
            guard !state.isStopped else { throw OnchainWalletError.WalletStopped }
            storedPrepares.append(label)
        }
        return try onPrepare(label)
    }

    func listPendingBroadcasts() async throws -> [OnchainPendingBroadcast] {
        let records = try lock.withLock {
            guard !state.isStopped else { throw OnchainWalletError.WalletStopped }
            if let listBroadcastsError {
                throw listBroadcastsError
            }
            return broadcastRecords
        }
        await onListRead?(.records)
        return records
    }

    func rebroadcastTransaction(txid: String) async throws -> OnchainRebroadcastResult {
        try lock.withLock {
            guard !state.isStopped else { throw OnchainWalletError.WalletStopped }
            storedRebroadcasts.append(txid)
        }
        let result = try onRebroadcast(txid)
        lock.withLock {
            guard let index = broadcastRecords.firstIndex(where: { $0.txid == txid }) else { return }
            if broadcastRecords[index].state == .dropped {
                broadcastRecords[index].state = .unknown
            }
            if case .accepted = result {
                broadcastRecords[index].state = .accepted
            }
        }
        return result
    }

    func preparedSend(
        address: String, amountSats: UInt64, feeRate: OnchainFeeRate, utxos: [OnchainOutPoint]?
    ) async throws -> any PreparedOnchainSendProtocol {
        try prepare("send \(address) \(amountSats) @\(feeRate.satPerKwu) \(Self.label(utxos))")
    }

    func preparedSendAll(address: String, feeRate: OnchainFeeRate, utxos: [OnchainOutPoint]?) async throws -> any PreparedOnchainSendProtocol {
        try prepare("sendAll \(address) @\(feeRate.satPerKwu) \(Self.label(utxos))")
    }

    func preparedBump(txid: String, feeRate: OnchainFeeRate) async throws -> any PreparedOnchainSendProtocol {
        try prepare("bump \(txid) @\(feeRate.satPerKwu)")
    }

    func preparedChild(txid: String, feeRate: OnchainFeeRate, destinationAddress: String?) async throws -> any PreparedOnchainSendProtocol {
        try prepare("child \(txid) @\(feeRate.satPerKwu) \(destinationAddress ?? "nil")")
    }

    func selectUtxosWithAlgorithm(
        targetAmountSats: UInt64, feeRate: OnchainFeeRate, algorithm: OnchainCoinSelectionAlgorithm, utxos: [OnchainOutPoint]?
    ) async throws -> [OnchainWalletUtxo] {
        try call("select \(targetAmountSats) @\(feeRate.satPerKwu) \(algorithm) \(Self.label(utxos))") { _ in
            (utxos ?? []).map { Self.coin($0.txid) }
        }
    }

    func calculateTotalFee(address: String, amountSats: UInt64, feeRate: OnchainFeeRate, utxosToSpend: [OnchainOutPoint]?) async throws -> UInt64 {
        try call("totalFee \(address) \(amountSats) @\(feeRate.satPerKwu) \(Self.label(utxosToSpend))") { _ in feeRate.satPerKwu }
    }

    func quoteSendAll(address: String, feeRate: OnchainFeeRate, utxosToSpend: [OnchainOutPoint]?) async throws -> BitkitCore.OnchainSendAllQuote {
        try call("quoteSendAll \(address) @\(feeRate.satPerKwu) \(Self.label(utxosToSpend))") { _ in
            BitkitCore.OnchainSendAllQuote(feeSats: feeRate.satPerKwu, recipientAmountSats: 5000, leftOutInputs: 2, leftOutSats: 300)
        }
    }

    func calculateCpfpFeeRate(parentTxid: String, urgent: Bool, destinationAddress _: String?) async throws -> OnchainFeeRate {
        try call("cpfpRate \(parentTxid) \(urgent ? "urgent" : "normal")") { _ in
            if let cpfpRateError {
                throw cpfpRateError
            }
            return OnchainFeeRate(satPerKwu: 501)
        }
    }

    func calculateCpfpFeeRateForTarget(
        parentTxid: String, targetFeeRate: OnchainFeeRate, destinationAddress _: String?
    ) async throws -> OnchainFeeRate {
        try call("cpfpRate \(parentTxid) @\(targetFeeRate.satPerKwu)") { _ in
            if let cpfpTargetError {
                throw cpfpTargetError
            }
            return OnchainFeeRate(satPerKwu: 2 * targetFeeRate.satPerKwu + 1)
        }
    }
}

/// A send bitkit-core built and holds the coins of.
final class FakePreparedSend: PreparedOnchainSendProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var broadcastCount = 0
    private var cancelCount = 0
    var id = String(repeating: "ab", count: 32)
    var coins = [OnchainOutPoint(txid: String(repeating: "ef", count: 32), vout: 0)]
    var amount: UInt64 = 1234
    var fee: UInt64 = 500
    /// What `broadcast` returns, nil for `Accepted`.
    var result: OnchainSendResult?
    var broadcastError: Error?
    /// Runs inside `broadcast`, as bitkit-core's own work does.
    var onBroadcast: (() async -> Void)?

    var broadcasts: Int {
        lock.withLock { broadcastCount }
    }

    var cancels: Int {
        lock.withLock { cancelCount }
    }

    func broadcast() async throws -> OnchainSendResult {
        lock.withLock { broadcastCount += 1 }
        await onBroadcast?()
        if let broadcastError {
            throw broadcastError
        }
        return result ?? .accepted(txid: id, feeSats: fee)
    }

    func cancel() async throws {
        lock.withLock { cancelCount += 1 }
    }

    func feeRate() -> OnchainFeeRate {
        OnchainFeeRate(satPerKwu: 250)
    }

    func inputs() -> [OnchainOutPoint] {
        coins
    }

    func leftOutInputs() -> UInt32 {
        0
    }

    func leftOutSats() -> UInt64 {
        0
    }

    func miningFeeSats() -> UInt64 {
        fee
    }

    func recipientAmountSats() -> UInt64 {
        amount
    }

    func txid() -> String {
        id
    }

    func weightUnits() -> UInt64 {
        564
    }
}

extension OnchainWalletService {
    /// What the app does when it is in front: a sync, then the scan the wallet owes.
    func syncAndScan() async throws {
        try await sync()
        try await runOwedScan()
    }
}

extension OnchainRevealFloorStore {
    /// The record of a wallet that was opened before, as an earlier run of the app left it.
    func seed(
        walletIndex: Int = 0, tag: String? = FakeOnchainWallet.tag, floors: [OnchainAccount: UInt32] = [:], requiredGap: UInt32? = nil,
        scanned: [OnchainAccount] = [], importOwed: Bool = false
    ) throws {
        try update(walletIndex: walletIndex) { _ in
            OnchainWalletFloors(
                floors: Dictionary(uniqueKeysWithValues: floors.map { ($0.key.floorKey, $0.value) }), requiredGap: requiredGap,
                scanned: Set(scanned.map(\.floorKey)), walletTag: tag, importOwed: importOwed
            )
        }
    }
}
