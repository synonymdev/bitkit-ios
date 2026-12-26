@testable import Bitkit
import BitkitCore
import XCTest

/// The import of the address indexes ldk-node revealed, on stand-ins for bitkit-core's wallet and for the VSS read:
/// which wallets owe it, what is asked for, what each answer does to the floors, and that no account hands out an
/// address before it succeeded, whatever interrupts it.
final class OnchainLdkIndexImportTests: XCTestCase {
    private var directory: URL!
    private var log: CallLog!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)
    private let taproot = OnchainAccount(addressType: .taproot)
    private let nestedSegwit = OnchainAccount(addressType: .nestedSegwit)
    private let legacy = OnchainAccount(addressType: .legacy)
    private let mainSuffixes = ["native_segwit", "taproot", "nested_segwit", "legacy"]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-import-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        service = makeService()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeService() -> OnchainWalletService {
        OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore)
    }

    private func floorsUrl() -> URL {
        directory.appendingPathComponent("wallet0/floors/floors.json")
    }

    private func record() throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: 0))
    }

    private func index(_ suffix: String, _ receive: UInt32?, unidentified: UInt32? = nil) -> OnchainLdkRevealIndex {
        OnchainLdkRevealIndex(storageSuffix: suffix, receiveIndex: receive, unidentifiedIndex: unidentified)
    }

    private func unreadable(_ suffix: String) -> OnchainLdkRevealIndex {
        OnchainLdkRevealIndex(storageSuffix: suffix, state: .unreadable(reason: "length exceeds the data"))
    }

    private func keys(_ accounts: OnchainAccount...) -> Set<String> {
        Set(accounts.map(\.floorKey))
    }

    private var mainKeys: Set<String> {
        keys(nativeSegwit, taproot, nestedSegwit, legacy)
    }

    /// Opens a seed that was used before: the caller asks for a gap.
    @discardableResult
    private func openUsedSeed(gap: UInt32 = 20) async throws -> FakeOnchainWallet {
        let wallet = core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: gap)
        XCTAssertTrue(result.importPending)
        return wallet
    }

    private func newAddressError(_ account: OnchainAccount? = nil) async -> Error? {
        do {
            let address = try await service.newAddress(account: account)
            XCTFail("index \(address.index) was handed out")
            return nil
        } catch {
            return error
        }
    }

    private func assertImportPending(_ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        let error = await newAddressError(account)
        XCTAssertTrue(error is OnchainWalletImportPending, "\(String(describing: error))", file: file, line: line)
    }

    private func assertScanOwed(_ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        let error = await newAddressError(account)
        XCTAssertTrue(error is OnchainWalletScanOwed, "\(String(describing: error))", file: file, line: line)
    }

    private func importError(reread: Bool = false) async -> Error? {
        do {
            try await service.importLdkIndexes(reread: reread)
            return nil
        } catch {
            return error
        }
    }

    private func reveals(_ wallet: FakeOnchainWallet) -> [String] {
        wallet.calls.filter { $0.hasPrefix("reveal") }
    }

    private func scans(_ wallet: FakeOnchainWallet) -> [String] {
        wallet.calls.filter { $0.hasPrefix("fullScan") }
    }

    // MARK: - Which wallets owe it

    func testANewWalletOwesNoImportAndReadsNothing() async throws {
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertFalse(result.importPending)
        let pending = try await service.isImportPending()
        XCTAssertFalse(pending)
        // No sync, no scan and no network before the first address
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        try await service.sync()
        try await service.importLdkIndexes()
        XCTAssertTrue(settings.ldkReads.isEmpty)
        XCTAssertFalse(try record().importOwed)
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" }.count, 1)
    }

    func testARereadAlsoReadsForAWalletThatOwesNoImport() async throws {
        // A wallet created while ldk-node is still in the app: the node reveals addresses of its own
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        let first = try await service.newAddress(account: nil)
        XCTAssertEqual(first.index, 0)
        settings.ldkIndexes = [index("native_segwit", 3)]

        try await service.importLdkIndexes(reread: true)

        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)], 3)
        XCTAssertFalse(try record().importOwed)
        // It owes no scan: it has no gap to cover, and its syncs watch every revealed address
        let next = try await service.newAddress(account: nil)
        XCTAssertEqual(next.index, 4)

        // A failed reread holds nothing back
        settings.ldkReadError = URLError(.timedOut)
        let error = await importError(reread: true)
        XCTAssertNotNil(error)
        _ = try await service.newAddress(account: nil)
    }

    func testAnUpdateFromAVersionWithLdkNodeImportsBeforeItsScan() async throws {
        settings.ldkNodeRan = true
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = try await openUsedSeed()
        await assertImportPending()
        let pending = try await service.isImportPending()
        XCTAssertTrue(pending)

        try await service.sync()

        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(settings.ldkReads.first?.suffixes, mainSuffixes)
        XCTAssertEqual(settings.ldkReads.first?.mnemonic, FakeSettings.mnemonic)
        XCTAssertNil(settings.ldkReads.first?.passphrase)
        // The sync, then the import, then the scan that covers what the import revealed
        XCTAssertEqual(
            wallet.calls.filter { $0 == "sync" || $0.hasPrefix("reveal") || $0.hasPrefix("fullScan") },
            ["sync", "reveal nativeSegwit/0 to 30", "reveal nativeSegwit/0 to 30", "fullScan(1000)"]
        )
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30])
        XCTAssertEqual(try record().imported, mainKeys)
        let after = try await service.isImportPending()
        XCTAssertFalse(after)
        // ldk-node's last index was 30, so 30 is taken and the next one is 31
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
    }

    func testTheIndexIsTheLastRevealedOneAndNotTheNextOne() async throws {
        settings.ldkIndexes = [index("native_segwit", 0)]
        let wallet = try await openUsedSeed()
        try await service.sync()

        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)], 0)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 1, "index 0 was handed out by ldk-node")
    }

    func testAnAccountWithoutAnIndexHandedOutNothing() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("taproot", 4), index("native_segwit", nil)]
        let wallet = try await openUsedSeed()
        try await service.sync()

        XCTAssertEqual(reveals(wallet), ["reveal taproot/0 to 4", "reveal taproot/0 to 4"])
        XCTAssertEqual(try record().floors, [taproot.floorKey: 4])
        let first = try await service.newAddress(account: nativeSegwit)
        XCTAssertEqual(first.index, 0)
        let fifth = try await service.newAddress(account: taproot)
        XCTAssertEqual(fifth.index, 5)
    }

    func testARestoredSeedWithAnEmptyStoreOwesTheRecoveryScan() async throws {
        // No wallet data of ldk-node in VSS: a seed only the React Native app used, or a store that was lost
        settings.ldkIndexes = []
        let wallet = try await openUsedSeed()

        try await service.sync()

        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertTrue(reveals(wallet).isEmpty)
        XCTAssertEqual(try record().imported, mainKeys)
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1, "nothing is read once it is done")
    }

    func testAnEmptyAnswerAfterTheRecoveryScanOwesNoSecondOne() async throws {
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await openUsedSeed(gap: 1000)
        try await service.sync()
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        await assertImportPending()

        settings.ldkReadError = nil
        settings.ldkIndexes = []
        try await service.importLdkIndexes()

        XCTAssertEqual(try record().scanned, keys(nativeSegwit))
        _ = try await service.newAddress(account: nil)
        try await service.sync()
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
    }

    func testAWalletLdkNodeRanOwesTheImportWhateverTheCallerPasses() async throws {
        settings.ldkNodeRan = true
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = core.willOpen()

        // No gap: the caller takes the wallet for a new one
        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertTrue(result.importPending)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        await assertImportPending()
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)

        // Only the first open asks the device: the record knows from then on
        try await service.stop()
        settings.ldkNodeRan = false
        core.willOpen()
        let reopened = try await service.open(walletIndex: 0, requiredGap: nil)
        XCTAssertFalse(reopened.importPending)
        XCTAssertNil(reopened.owedScanStopGap)
    }

    func testAnOpenThatDiedKeepsWhatTheDeviceSaidAboutLdkNode() async throws {
        settings.ldkNodeRan = true
        core.willFail(.Internal(reason: "disk"))
        do {
            _ = try await service.open(walletIndex: 0, requiredGap: nil)
            XCTFail("opened")
        } catch {}
        // ldk-node's files are gone by the next try, as after a removal of the node
        settings.ldkNodeRan = false
        core.willOpen()

        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertTrue(result.importPending)
        XCTAssertEqual(result.owedScanStopGap, 1000)
    }

    func testTheReadIsForTheWalletIndexThatIsOpen() async throws {
        settings.ldkIndexes = [index("native_segwit", 5)]
        core.willOpen()
        _ = try await service.open(walletIndex: 1, requiredGap: 20)

        try await service.sync()

        XCTAssertEqual(settings.ldkReads.map(\.walletIndex), [1])
        XCTAssertEqual(try XCTUnwrap(floorStore.load(walletIndex: 1)).floors, [nativeSegwit.floorKey: 5])
        XCTAssertNil(try floorStore.load(walletIndex: 0))
    }

    func testAWalletIndexTheReaderDoesNotServeIsLeftToTheRecoveryScan() async throws {
        // What the app's reader answers for a wallet index other than 0
        settings.ldkReadError = OnchainLdkImportError.unsupportedWallet
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 1, requiredGap: 20)

        try await service.sync()

        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    func testAnEmptyStoreOfAWalletThatLdkNodeRanIsLeftToTheRecoveryScan() async throws {
        settings.ldkNodeRan = true
        settings.addAccount(index: 1)
        settings.ldkIndexes = []
        let wallet = try await openUsedSeed()

        // What ldk-node handed out is not known and never will be: the wallet does not wait for ever
        try await service.sync()

        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let account1 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        XCTAssertEqual(try record().imported, mainKeys.union(keys(account1)))
        XCTAssertEqual(try record().requiredGap, 1000)
        // Released versions revealed a watch-only account to 999 in advance
        XCTAssertEqual(try record().floors, [account1.floorKey: 999])
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 1)], 999)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        let watched = try await service.newAddress(account: account1)
        XCTAssertEqual(watched.index, 1000)
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
    }

    func testThePassphraseGoesToTheRead() async throws {
        settings.passphrase = "TREZOR"
        try await openUsedSeed()
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.first?.passphrase, "TREZOR")
        XCTAssertEqual(settings.ldkReads.first?.mnemonic, FakeSettings.mnemonic)
    }

    func testAnEmptyPassphraseIsNoPassphraseForTheRead() async throws {
        settings.passphrase = ""
        try await openUsedSeed()
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertNil(settings.ldkReads.first?.passphrase)
    }

    func testAMissingMnemonicKeepsTheImportPending() async throws {
        try await openUsedSeed()
        settings.hasMnemonic = false

        let error = await importError()

        XCTAssertEqual(error as? OnchainWalletOpenError, .mnemonicNotFound)
        XCTAssertTrue(settings.ldkReads.isEmpty)
        await assertImportPending()
    }

    // MARK: - Accounts

    func testAnAddressTypeThatIsNotLoadedGetsItsFloor() async throws {
        settings.ldkIndexes = [index("native_segwit", 3), index("taproot", 12), index("legacy", 7)]
        let wallet = try await openUsedSeed()
        try await service.sync()

        // Only the loaded type is revealed in the wallet; the others have their floor for when they load
        XCTAssertEqual(Set(reveals(wallet)), ["reveal nativeSegwit/0 to 3"])
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 3, taproot.floorKey: 12, legacy.floorKey: 7])
        XCTAssertEqual(try record().imported, mainKeys)

        try await service.addMonitoredAddressType(.taproot)
        XCTAssertTrue(reveals(wallet).contains("reveal taproot/0 to 12"))
        // It was never scanned, so it owes the scan and not the import
        await assertScanOwed(taproot)
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)
        let address = try await service.newAddress(account: taproot)
        XCTAssertEqual(address.index, 13)
    }

    func testATypeThatWasScannedAndUnloadedOwesAScanForWhatTheImportAdds() async throws {
        // An earlier session scanned taproot and turned it off; then the record of the import was lost
        try floorStore.update(walletIndex: 0) { _ in
            var floors = OnchainWalletFloors(requiredGap: 20, walletTag: FakeOnchainWallet.tag, importOwed: true)
            floors.scanned = self.keys(self.nativeSegwit, self.taproot)
            return floors
        }
        core.storeExists = true
        settings.ldkIndexes = [index("taproot", 12)]
        core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)

        try await service.importLdkIndexes()

        XCTAssertEqual(try record().scanned, keys(nativeSegwit), "the addresses taproot now has were not scanned")
        try await service.addMonitoredAddressType(.taproot)
        await assertScanOwed(taproot)
    }

    func testWatchOnlyAccountsAreAskedForByLdkNodesNames() async throws {
        settings.addAccount(index: 1)
        settings.addAccount(index: 7, addressType: "taproot")
        settings.ldkIndexes = [index("native_segwit", 2), index("native_segwit_1", 999), index("taproot_7", 5)]
        let wallet = try await openUsedSeed()

        try await service.sync()

        XCTAssertEqual(settings.ldkReads.first?.suffixes, mainSuffixes + ["native_segwit_1", "taproot_7"])
        let account1 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        let account7 = OnchainAccount(addressType: .taproot, accountIndex: 7)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 2, account1.floorKey: 999, account7.floorKey: 5])
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 1)], 999)
        let address = try await service.newAddress(account: account1)
        XCTAssertEqual(address.index, 1000)
    }

    func testAWatchOnlyAccountThatDidNotLoadStillGetsItsFloor() async throws {
        settings.addAccount(index: 1)
        settings.addAccount(index: 2)
        settings.ldkIndexes = [index("native_segwit", 2), index("native_segwit_1", 10), index("native_segwit_2", 20)]
        // The open with the accounts fails, and account 2 fails again on its own
        core.willFail(.AccountXpubMismatch)
        let wallet = core.willOpen()
        wallet.addAccountErrors[2] = OnchainWalletError.AccountXpubMismatch
        let result = try await service.open(walletIndex: 0, requiredGap: 20)
        XCTAssertEqual(result.failedAccounts.count, 1)

        try await service.sync()

        let account2 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 2)
        XCTAssertEqual(try record().floorOf(account2), 20)
        XCTAssertFalse(reveals(wallet).contains { $0.hasPrefix("reveal nativeSegwit/2") })
        XCTAssertTrue(try record().imported.contains(account2.floorKey))
    }

    func testAWatchOnlyAccountGetsItsFloorWhenTheAccountStoreCannotBeRead() async throws {
        settings.addAccount(index: 1)
        settings.ldkIndexes = []
        let wallet = try await openUsedSeed()
        // The account is loaded; the store of the records fails from here on
        settings.accountsError = URLError(.cannotOpenFile)

        try await service.sync()

        let account1 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        XCTAssertEqual(try record().floors, [account1.floorKey: 999])
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 1)], 999)
        let address = try await service.newAddress(account: account1)
        XCTAssertEqual(address.index, 1000)
    }

    func testAnAccountAddedAfterTheImportIsImportedOnItsOwn() async throws {
        settings.ldkNodeRan = true
        settings.ldkIndexes = [index("native_segwit", 2)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        _ = try await service.newAddress(account: nil)

        let account = OnchainAccount(addressType: .nativeSegwit, accountIndex: 3)
        try await service.addAccount(account, xpub: "xpub-3")
        await assertImportPending(account)
        // The accounts that were imported are not held back with it
        _ = try await service.newAddress(account: nil)

        // ldk-node has nothing for the new account. The answer is not empty, because account 0 is always asked for.
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 2)
        XCTAssertEqual(settings.ldkReads.last?.suffixes, mainSuffixes + ["native_segwit_3"])
        XCTAssertTrue(try record().imported.contains(account.floorKey))
        XCTAssertEqual(reveals(wallet).filter { $0.contains("nativeSegwit/3") }, [])
        let address = try await service.newAddress(account: account)
        XCTAssertEqual(address.index, 0)
    }

    func testAnAccountAddedWithItsAddressesRevealedInAdvanceCostsOneScan() async throws {
        settings.ldkIndexes = [index("native_segwit", 3)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        XCTAssertEqual(scans(wallet).count, 1)

        // The account owes its scan and its import, and is revealed all the same
        let account = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        try await service.addAccount(account, xpub: "xpub-1", revealToIndex: 999)

        XCTAssertEqual(try record().floorOf(account), 999)
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 1)], 999)
        await assertImportPending(account)
        try await service.sync()
        XCTAssertEqual(scans(wallet).count, 2, "one scan for the account and what was revealed")
        let address = try await service.newAddress(account: account)
        XCTAssertEqual(address.index, 1000)

        // At or below the floor nothing is revealed and no scan is owed
        try await service.removeAccount(account)
        try await service.addAccount(account, xpub: "xpub-1", revealToIndex: 999)
        _ = try await service.newAddress(account: account)
    }

    func testLdkNodesHigherIndexOfAnAccountRevealedInAdvanceIsCoveredByTheSameScan() async throws {
        settings.ldkIndexes = [index("native_segwit", 3)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        settings.ldkIndexes = [index("native_segwit", 3), index("native_segwit_1", 1200)]
        let account = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)

        try await service.addAccount(account, xpub: "xpub-1", revealToIndex: 999)
        try await service.sync()

        XCTAssertEqual(try record().floorOf(account), 1200)
        XCTAssertEqual(scans(wallet).count, 2)
        let address = try await service.newAddress(account: account)
        XCTAssertEqual(address.index, 1201)
    }

    func testAnAccountAddedToANewWalletWithItsAddressesRevealedHandsOutTheNextOne() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        let account = OnchainAccount(addressType: .taproot, accountIndex: 2)

        try await service.addAccount(account, xpub: "xpub-2", revealToIndex: 999)

        let address = try await service.newAddress(account: account)
        XCTAssertEqual(address.index, 1000)
        XCTAssertTrue(settings.ldkReads.isEmpty)

        // An index no wallet reaches is refused before the account is loaded
        let other = OnchainAccount(addressType: .taproot, accountIndex: 3)
        do {
            try await service.addAccount(other, xpub: "xpub-3", revealToIndex: OnchainWalletService.maxRevealIndex + 1)
            XCTFail("added")
        } catch {
            XCTAssertTrue(error is OnchainRevealLimitError, "\(error)")
        }
        XCTAssertFalse(wallet.calls.contains { $0.contains("taproot/3") })
        let loaded = try await service.accounts()
        XCTAssertEqual(loaded, [account])
    }

    func testAnEntryOfNeitherKeychainCountsAsAReceiveIndex() async throws {
        settings.ldkIndexes = [index("native_segwit", 5, unidentified: 9), index("taproot", nil, unidentified: 4)]
        try await openUsedSeed()
        try await service.sync()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 9, taproot.floorKey: 4])
        XCTAssertEqual(index("legacy", 9, unidentified: 5).revealIndex, 9)
        XCTAssertNil(index("legacy", nil).revealIndex)
        XCTAssertEqual(index("legacy", nil).storedIndexes, [])
        XCTAssertEqual(OnchainLdkRevealIndex(storageSuffix: "legacy", state: .absent).storedIndexes, [])
        XCTAssertNil(unreadable("legacy").storedIndexes)
    }

    func testStorageSuffixesAreTheOnesLdkNodeWrites() {
        XCTAssertEqual(OnchainAccount(addressType: .legacy).ldkStorageSuffix, "legacy")
        XCTAssertEqual(OnchainAccount(addressType: .nestedSegwit).ldkStorageSuffix, "nested_segwit")
        XCTAssertEqual(OnchainAccount(addressType: .nativeSegwit).ldkStorageSuffix, "native_segwit")
        XCTAssertEqual(OnchainAccount(addressType: .taproot).ldkStorageSuffix, "taproot")
        XCTAssertEqual(OnchainAccount(addressType: .nativeSegwit, accountIndex: 1).ldkStorageSuffix, "native_segwit_1")
        XCTAssertEqual(OnchainAccount(addressType: .nestedSegwit, accountIndex: 7).ldkStorageSuffix, "nested_segwit_7")
        // Native segwit is asked for whatever is pending, and no suffix twice
        let taproot2 = OnchainAccount(addressType: .taproot, accountIndex: 2)
        XCTAssertEqual(OnchainLdkIndexImport.storageSuffixes([taproot2, taproot, taproot2]), mainSuffixes + ["taproot_2"])
        XCTAssertEqual(OnchainLdkIndexImport.storageSuffixes([]), mainSuffixes)
    }

    // MARK: - While it is pending

    func testAVssServerThatCannotBeReachedBlocksOnlyNewAddresses() async throws {
        try floorStore.seed(floors: [nativeSegwit: 5])
        core.storeExists = true
        settings.ldkReadError = URLError(.notConnectedToInternet)
        let wallet = try await openUsedSeed()
        wallet.walletBalance = (1000, 900)

        // The sync does not fail for it, and its scan runs
        try await service.sync()
        XCTAssertEqual(scans(wallet), ["fullScan(20)"])
        let balance = try await service.balance()
        XCTAssertEqual(balance.totalSats, 1000)
        _ = try await service.spendableOutputs()
        _ = try await service.addressAt(account: nativeSegwit, keychain: .receive, index: 5)

        // The account was scanned, and still hands out nothing
        XCTAssertEqual(try record().scanned, keys(nativeSegwit))
        await assertImportPending()
        // A caller that reveals does so to hand the addresses out
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 6)
            XCTFail("revealed")
        } catch {
            XCTAssertTrue(error is OnchainWalletImportPending, "\(error)")
        }
        // At or below the floor nothing new is handed out
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 5)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 5])

        // Once the server answers, the next try imports
        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 8)]
        try await service.importLdkIndexes()
        await assertScanOwed()
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 9)
    }

    func testAFailedImportIsNotTriedAgainByEverySync() async throws {
        settings.ldkReadError = URLError(.timedOut)
        try await openUsedSeed()

        try await service.sync()
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)

        settings.now += OnchainWalletService.importRetryInterval - 1
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)

        settings.now += 1
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 2)

        // A clock that was set back does not put the import off for longer than the pause
        settings.now -= 86400
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 3)
        settings.now += 86400 + OnchainWalletService.importRetryInterval

        // A caller that asks is not put off
        let error = await importError()
        XCTAssertEqual((error as? URLError)?.code, .timedOut)
        XCTAssertEqual(settings.ldkReads.count, 4)

        // And a new open tries at its first sync
        try await service.stop()
        core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 5)
    }

    func testTheImportIsTriedWhenTheElectrumServerIsDown() async throws {
        settings.ldkIndexes = [index("native_segwit", 6)]
        let wallet = try await openUsedSeed()
        wallet.syncError = OnchainWalletError.Connection(reason: "refused")

        do {
            try await service.sync()
            XCTFail("no error")
        } catch {
            guard case OnchainWalletError.Connection = error else { return XCTFail("\(error)") }
        }

        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 6])
        XCTAssertTrue(scans(wallet).isEmpty)
        await assertScanOwed()
    }

    func testASlowVssServerHoldsNeitherTheSyncNorItsScan() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        settings.ldkImportTimeout = 0.6
        settings.ldkIndexes = [index("native_segwit", 6)]
        service = makeService()
        let wallet = try await openUsedSeed()

        // The sync and its scan end while the read is still waiting
        try await service.sync()

        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(scans(wallet), ["fullScan(20)"])
        XCTAssertEqual(try record().imported, [])
        await assertImportPending()

        // The read is given up at its deadline; the next one answers 4
        settings.ldkReadHold = nil
        settings.ldkIndexes = [index("native_segwit", 4)]
        let error = await importError()
        XCTAssertNil(error)
        XCTAssertEqual(settings.ldkReads.count, 2)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 4])

        // The answer that comes after the wait was given up changes nothing
        settings.ldkIndexes = [index("native_segwit", 6), index("taproot", 6)]
        let before = try record()
        hold.release()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(try record(), before)
    }

    func testAnAccountTheScanLeavesUncoveredCostsOneScanForEachSyncOnceAllIsImported() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", 3)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        XCTAssertEqual(scans(wallet).count, 1)
        XCTAssertEqual(try record().imported, mainKeys)
        try await service.stop()

        // A used seed stays one that owed the import. Its scans leave taproot out, so that account keeps owing one.
        let reopened = core.willOpen()
        reopened.scanSkips = [.init(addressType: .taproot, accountIndex: 0)]
        _ = try await service.open(walletIndex: 0, requiredGap: 1000)
        for round in 1 ... 3 {
            try await service.sync()
            XCTAssertEqual(scans(reopened).count, round, "one scan for each sync")
        }
        XCTAssertEqual(settings.ldkReads.count, 1)
        await assertScanOwed(taproot)
    }

    func testAnImportThatEndsWithinTheGraceIsCoveredByTheOneScan() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", 6), index("taproot", 2)]
        // The read answers at once, so the wait ends long before the grace does, on a slow machine too
        settings.ldkImportGrace = 20
        service = makeService()
        let wallet = try await openUsedSeed()
        // Taproot still owes a scan after the first one; that is no reason for a second in the same sync
        wallet.scanSkips = [.init(addressType: .taproot, accountIndex: 0)]

        try await service.sync()

        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 6, taproot.floorKey: 2])
        XCTAssertEqual(scans(wallet), ["fullScan(20)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 7)
        await assertScanOwed(taproot)
    }

    func testAnImportThatEndsDuringTheScanIsCoveredByTheSameSync() async throws {
        let readHold = Hold()
        let scanHold = Hold()
        settings.ldkReadHold = readHold
        settings.ldkIndexes = [index("native_segwit", 6)]
        let wallet = try await openUsedSeed()
        wallet.fullScanHold = scanHold
        let service = try XCTUnwrap(service)

        let sync = Task { try await service.sync() }
        await scanHold.waitUntilReached()
        // The scan began without the answer; now it comes
        readHold.release()
        for _ in 0 ..< 200 where try record().floors.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        wallet.fullScanHold = nil
        scanHold.release()
        try await sync.value

        XCTAssertEqual(scans(wallet).count, 2)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 7)
    }

    func testASyncThatJoinsOneScanAfterAnotherDoesNotSettleForOneFromBeforeTheImport() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", 12), index("taproot", 2)]
        let readHold = Hold()
        settings.ldkReadHold = readHold
        let wallet = try await openUsedSeed()
        let service = try XCTUnwrap(service)
        // Taproot keeps owing a scan, so each look of the two syncs finds one to run or to join
        wallet.scanSkips = [.init(addressType: .taproot, accountIndex: 0)]
        let scanHolds = [Hold(), Hold(), Hold()]

        // The read outlives the grace of both syncs. The first is in its scan, the other joins it.
        wallet.fullScanHold = scanHolds[0]
        let first = Task { try await TestCaller.$name.withValue("first") { try await service.sync() } }
        await scanHolds[0].waitUntilReached()
        let other = Task { try await TestCaller.$name.withValue("other") { try await service.sync() } }
        try await Task.sleep(nanoseconds: 500_000_000)

        // Twice the other sync runs the next scan, and the first one, held in its look until then, joins it
        for next in 1 ... 2 {
            let look = Hold()
            wallet.listHolds["first"] = look
            wallet.fullScanHold = scanHolds[next]
            scanHolds[next - 1].release()
            await scanHolds[next].waitUntilReached()
            wallet.listHolds["first"] = nil
            look.release()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(scans(wallet).count, 2)

        // The answer comes during the third scan, which so began before the import revealed
        readHold.release()
        for _ in 0 ..< 200 where try record().floors.count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 12, taproot.floorKey: 2])
        try await Task.sleep(nanoseconds: 30_000_000)
        wallet.scanSkips = []
        wallet.fullScanHold = nil
        scanHolds[2].release()
        try await first.value
        try await other.value

        // The first sync joined the second and the third scan, and then ran one of its own, and only one
        XCTAssertEqual(scans(wallet).count, 4)
        XCTAssertEqual(try record().scanned.sorted(), [nativeSegwit.floorKey, taproot.floorKey].sorted())
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 13)
    }

    func testACancelledSyncDoesNotWaitForTheServer() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        settings.ldkImportGrace = 20
        service = makeService()
        try await openUsedSeed()
        let service = try XCTUnwrap(service)
        let start = Date()
        let sync = Task { try? await service.sync() }
        await hold.waitUntilReached()

        sync.cancel()
        _ = await sync.value

        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        hold.release()
    }

    func testANewWalletsSyncDoesNotWaitBehindTheReadOfTheWalletBeforeIt() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        settings.ldkImportGrace = 20
        service = makeService()
        try await openUsedSeed()
        let service = try XCTUnwrap(service)
        let first = Task { try? await service.sync() }
        await hold.waitUntilReached()

        try await service.wipe(walletIndex: 0)
        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)
        XCTAssertFalse(result.importPending)
        let start = Date()
        try await service.sync()
        try await service.importLdkIndexes()
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)

        hold.release()
        _ = await first.value
    }

    func testTheDeadlineReturnsTheAnswerOrGivesUp() async throws {
        let value = try await OnchainLdkIndexImport.withDeadline(5) { 7 }
        XCTAssertEqual(value, 7)
        do {
            _ = try await OnchainLdkIndexImport.withDeadline(5) { throw URLError(.badServerResponse) } as Int
            XCTFail("no error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }
        let hold = Hold()
        do {
            _ = try await OnchainLdkIndexImport.withDeadline(0.02) {
                await hold.wait()
                return 1
            }
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? OnchainLdkImportError, .timedOut)
        }
        hold.release()
    }

    func testAFailureThatCanPassKeepsTheImportPending() async throws {
        struct ServerError: Error {}
        let wallet = try await openUsedSeed()
        for error in [ServerError() as Error, URLError(.userAuthenticationRequired), CancellationError(), OnchainLdkImportError.timedOut] {
            settings.ldkReadError = error
            let thrown = await importError()
            XCTAssertNotNil(thrown)
            await assertImportPending()
        }
        XCTAssertTrue(reveals(wallet).isEmpty)
        XCTAssertEqual(try record().floors, [:])
        XCTAssertEqual(try record().imported, [])
        XCTAssertEqual(try record().requiredGap, 20)
    }

    func testAStoreThatCannotBeReadIsLeftToTheRecoveryScan() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.addAccount(index: 2)
        settings.ldkIndexes = (mainSuffixes + ["native_segwit_2"]).map { unreadable($0) }
        // What the wallet handed out itself stays its floor
        try floorStore.seed(floors: [taproot: 7])
        core.storeExists = true
        let wallet = try await openUsedSeed()

        try await service.sync()

        let account2 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 2)
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        XCTAssertEqual(try record().floors, [taproot.floorKey: 7, account2.floorKey: 999])
        XCTAssertEqual(try record().imported, mainKeys.union(keys(account2)))
        let first = try await service.newAddress(account: nil)
        XCTAssertEqual(first.index, 0)
        let next = try await service.newAddress(account: taproot)
        XCTAssertEqual(next.index, 8)
        XCTAssertEqual(settings.ldkReads.count, 1)
    }

    func testAnAnswerWithAMissingOrAnExtraSuffixIsNotUsed() async throws {
        let absent = mainSuffixes.map { OnchainLdkRevealIndex(storageSuffix: $0, state: .absent) }
        XCTAssertEqual(try OnchainLdkIndexImport.bySuffix(absent, asked: mainSuffixes).count, 4)
        for answer in [
            // An extra one, one twice, one under another name, one missing, none at all
            absent + [index("taproot_9", 4)],
            absent + [index("native_segwit", 4)],
            Array(absent.dropFirst()) + [index("nativeSegwit", 3)],
            Array(absent.dropLast()),
            [],
        ] {
            XCTAssertThrowsError(try OnchainLdkIndexImport.bySuffix(answer, asked: mainSuffixes)) {
                XCTAssertEqual($0 as? OnchainLdkImportError, .unexpectedAnswer)
            }
        }
        // It is the same at every try, so the recovery scan stands in and nothing of the answer is used
        settings.ldkAnswerIsRaw = true
        settings.ldkIndexes = [index("native_segwit", 3), index("taproot", 4), index("legacy", 5)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        XCTAssertTrue(reveals(wallet).isEmpty)
        XCTAssertEqual(try record().floors, [:])
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        _ = try await service.newAddress(account: nil)
    }

    func testARevealByTheCallerIsRefusedWhileTheAccountOwesAScan() async throws {
        try floorStore.seed(floors: [nativeSegwit: 5], requiredGap: 50)
        core.storeExists = true
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        await assertScanOwed()

        // Above the floor it would hand addresses to payers, as `newAddress` does
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 6)
            XCTFail("revealed")
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)")
        }
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 5)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 5])
        XCTAssertFalse(wallet.calls.contains("reveal nativeSegwit/0 to 6"))

        try await service.sync()
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 6)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 6])
        // What it revealed may have been paid, so it owes a scan again and takes no further reveal until then
        await assertScanOwed()
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 7)
            XCTFail("revealed")
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)")
        }
    }

    func testAStoredSeedThatIsNotTheOpenWalletsIsNotReadFor() async throws {
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = try await openUsedSeed()
        // A restore replaced the stored seed while this wallet is still open
        settings.passphrase = "the seed that was restored"

        let error = await importError()

        XCTAssertEqual(error as? OnchainLdkImportError, .seedChanged)
        XCTAssertTrue(settings.ldkReads.isEmpty)
        try await service.sync()
        XCTAssertTrue(settings.ldkReads.isEmpty)
        XCTAssertTrue(reveals(wallet).isEmpty)
        XCTAssertEqual(try record().floors, [:])
        XCTAssertEqual(try record().requiredGap, 20, "it can pass, so no recovery scan stands in")
        await assertImportPending()

        // The same seed again: an empty passphrase is none
        settings.passphrase = ""
        try await service.importLdkIndexes()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30])
    }

    func testAnAccountThatCannotBeReadDoesNotCostTheOthersTheirFloors() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.addAccount(index: 1)
        settings.ldkIndexes = [index("native_segwit", 30), unreadable("taproot"), unreadable("native_segwit_1")]
        let wallet = try await openUsedSeed()

        try await service.sync()

        let account1 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30, account1.floorKey: 999])
        XCTAssertEqual(try record().imported, mainKeys.union(keys(account1)))
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
        let first = try await service.newAddress(account: taproot)
        XCTAssertEqual(first.index, 0)
        XCTAssertEqual(settings.ldkReads.count, 1)
    }

    func testAnAccountThatIsAbsentBesideOthersRevealedNothingAndOwesNoRecoveryScan() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        // Taproot, nested segwit and legacy are absent; ldk-node's store is there
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = try await openUsedSeed()

        try await service.sync()

        XCTAssertEqual(try record().requiredGap, 20)
        XCTAssertEqual(scans(wallet), ["fullScan(20)"])
        XCTAssertEqual(try record().imported, mainKeys)
        let first = try await service.newAddress(account: taproot)
        XCTAssertEqual(first.index, 0)
    }

    func testAStoreWithValuesAndNoIndexIsNotAnEmptyStore() async throws {
        // ldk-node wrote the account and revealed nothing: read, with no index
        settings.ldkIndexes = [index("native_segwit", nil)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        XCTAssertEqual(scans(wallet), ["fullScan(20)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    // MARK: - An index no wallet reaches

    func testAnIndexOutOfRangeBecomesNoFloorAndOwesTheWidestScan() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", OnchainWalletService.maxRevealIndex + 1), index("taproot", 8)]
        let wallet = try await openUsedSeed()

        try await service.importLdkIndexes()

        XCTAssertEqual(try record().floors, [taproot.floorKey: 8], "the index is not a floor")
        XCTAssertFalse(reveals(wallet).contains { $0.hasPrefix("reveal nativeSegwit") })
        XCTAssertEqual(try record().requiredGap, 1000)
        XCTAssertEqual(try record().imported, mainKeys)
        // The scan stands in for the import
        await assertScanOwed()
        try await service.sync()
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        XCTAssertEqual(settings.ldkReads.count, 1)
    }

    func testAnIndexOutOfRangeAfterTheRecoveryScanOwesNoSecondOne() async throws {
        try floorStore.update(walletIndex: 0) { _ in
            var floors = OnchainWalletFloors(requiredGap: 1000, walletTag: FakeOnchainWallet.tag, importOwed: true)
            floors.scanned = self.keys(self.nativeSegwit)
            return floors
        }
        core.storeExists = true
        settings.addAccount(index: 1)
        settings.ldkIndexes = [index("native_segwit", UInt32(Int32.max)), index("native_segwit_1", UInt32.max)]
        core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)

        try await service.importLdkIndexes()

        XCTAssertTrue(try record().scanned.contains(nativeSegwit.floorKey))
        let account1 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        XCTAssertEqual(try record().floors, [account1.floorKey: 999])
        _ = try await service.newAddress(account: nil)
        await assertScanOwed(account1)
    }

    func testAnIndexInRangeBesideOneOutOfRangeStillBecomesTheFloor() async throws {
        settings.ldkIndexes = [index("native_segwit", 30, unidentified: 150_000)]
        let wallet = try await openUsedSeed()

        try await service.importLdkIndexes()

        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30])
        XCTAssertEqual(try record().requiredGap, 1000)
        await assertScanOwed()
        try await service.sync()
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
    }

    func testTheHighestIndexThatIsTakenIsRevealedInSteps() async throws {
        settings.ldkIndexes = [index("native_segwit", OnchainWalletService.maxRevealIndex)]
        let wallet = try await openUsedSeed()

        try await service.importLdkIndexes()

        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)], 100_000)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 100_000])
        XCTAssertEqual(try record().requiredGap, 20)
    }

    // MARK: - Repeats

    func testARepeatedImportReadsAndChangesNothing() async throws {
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        let before = try record()
        let reveals = reveals(wallet)

        try await service.importLdkIndexes()
        try await service.sync()

        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(try record(), before)
        XCTAssertEqual(scans(wallet), ["fullScan(20)"])
        XCTAssertEqual(self.reveals(wallet), reveals)
    }

    func testAnIndexAtOrBelowTheFloorOwesNoScan() async throws {
        // The wallet handed out up to 40 itself and was scanned; then the record of the import was lost
        try floorStore.update(walletIndex: 0) { _ in
            var floors = OnchainWalletFloors(requiredGap: 20, walletTag: FakeOnchainWallet.tag, importOwed: true)
            floors.floors = [self.nativeSegwit.floorKey: 40]
            floors.scanned = self.keys(self.nativeSegwit)
            return floors
        }
        core.storeExists = true
        settings.ldkIndexes = [index("native_segwit", 40)]
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        await assertImportPending()
        let reveals = reveals(wallet)

        try await service.importLdkIndexes()

        XCTAssertEqual(self.reveals(wallet), reveals)
        XCTAssertEqual(try record().scanned, keys(nativeSegwit))
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 41)
    }

    func testTwoSyncsAtOnceReadOnce() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        settings.ldkIndexes = [index("native_segwit", 3)]
        try await openUsedSeed()
        let service = try XCTUnwrap(service)

        let first = Task { try await service.sync() }
        await hold.waitUntilReached()
        let second = Task { try await service.sync() }
        try await Task.sleep(nanoseconds: 20_000_000)
        hold.release()
        try await first.value
        try await second.value

        XCTAssertEqual(settings.ldkReads.count, 1)
        _ = try await service.newAddress(account: nil)
    }

    // MARK: - ldk-node still running

    func testARereadThatLearnsNothingChangesNothingOnAWalletThatOwesNoImport() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        _ = try await service.newAddress(account: nil)
        let before = try record()

        // An empty store, an account that cannot be read beside one that can, and all of them unreadable
        for answer in [[], [index("native_segwit", 0), unreadable("taproot")], mainSuffixes.map { unreadable($0) }] {
            settings.ldkIndexes = answer
            try await service.importLdkIndexes(reread: true)
            XCTAssertEqual(try record().floors, before.floors)
            XCTAssertNil(try record().requiredGap)
            XCTAssertFalse(try record().importOwed)
            XCTAssertEqual(try record().scanned, before.scanned)
        }

        XCTAssertEqual(settings.ldkReads.count, 3)
        XCTAssertTrue(scans(wallet).isEmpty)
        _ = try await service.newAddress(account: nil)
        _ = try await service.newAddress(account: taproot)
    }

    func testARereadWithAnUnreadableAccountChangesNothingForAnImportedOne() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", 30), index("taproot", 4)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        let before = try record()

        settings.ldkIndexes = [index("native_segwit", 30), unreadable("taproot")]
        try await service.importLdkIndexes(reread: true)

        XCTAssertEqual(try record(), before)
        XCTAssertEqual(try record().requiredGap, 20)
        XCTAssertEqual(scans(wallet), ["fullScan(20)"])
        let address = try await service.newAddress(account: taproot)
        XCTAssertEqual(address.index, 5)
    }

    func testARereadPicksUpWhatLdkNodeRevealedSince() async throws {
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = try await openUsedSeed()
        try await service.sync()
        let handedOut = try await service.newAddress(account: nil)
        XCTAssertEqual(handedOut.index, 31)

        // The node, still running beside the wallet, went on to 35
        settings.ldkIndexes = [index("native_segwit", 35), index("taproot", 2)]
        try await service.importLdkIndexes()
        XCTAssertEqual(settings.ldkReads.count, 1, "not without being asked to read again")

        try await service.importLdkIndexes(reread: true)

        XCTAssertEqual(settings.ldkReads.count, 2)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 35, taproot.floorKey: 2])
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)], 35)
        await assertScanOwed()
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 36)

        // Nothing new: nothing changes and no scan is owed
        let before = try record()
        try await service.importLdkIndexes(reread: true)
        XCTAssertEqual(try record(), before)
        _ = try await service.newAddress(account: nil)

        // A store that answers nothing at a reread says nothing new about accounts that were imported
        settings.ldkIndexes = []
        try await service.importLdkIndexes(reread: true)
        XCTAssertEqual(try record().requiredGap, 20)
        XCTAssertEqual(try record().scanned, before.scanned)
        _ = try await service.newAddress(account: nil)
    }

    func testAScanThatRanDuringTheImportDoesNotCountForWhatItRevealed() async throws {
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await openUsedSeed()
        try await service.sync()
        XCTAssertEqual(try record().scanned, keys(nativeSegwit))
        let service = try XCTUnwrap(service)

        // A scan is on the network when the import reveals more
        let scanHold = Hold()
        wallet.fullScanHold = scanHold
        let scan = Task { try await service.fullScan(stopGap: 20) }
        await scanHold.waitUntilReached()
        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 12)]
        try await service.importLdkIndexes()
        scanHold.release()
        try await scan.value

        XCTAssertEqual(try record().scanned, [])
        await assertScanOwed()
    }

    func testASyncThatImportsDoesNotSettleForAScanFromBeforeIt() async throws {
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await openUsedSeed()
        let service = try XCTUnwrap(service)
        let scanHold = Hold()
        wallet.fullScanHold = scanHold
        // The first sync fails to import and is in its scan
        let first = Task { try await service.sync() }
        await scanHold.waitUntilReached()

        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 12)]
        settings.now += OnchainWalletService.importRetryInterval
        let second = Task { try await service.sync() }
        for _ in 0 ..< 200 where try record().floors.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 12])
        try await Task.sleep(nanoseconds: 30_000_000)
        wallet.fullScanHold = nil
        scanHold.release()
        try await first.value
        try await second.value

        // The second sync returned with nothing owed
        XCTAssertEqual(scans(wallet).count, 2)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 13)
    }

    // MARK: - Interruptions

    func testAnImportThatFailsHalfWayGoesOnFromThere() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", 4), index("taproot", 9)]
        let wallet = try await openUsedSeed()
        wallet.revealErrors["taproot/0"] = OnchainWalletError.Persistence(reason: "disk full")

        let error = await importError()

        guard case OnchainWalletError.Persistence? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 4], "no floor for an index the wallet did not take")
        // The accounts after the one that failed are not held back with it
        XCTAssertEqual(try record().imported, keys(nativeSegwit, nestedSegwit, legacy))
        await assertImportPending(taproot)
        await assertScanOwed(nativeSegwit)

        wallet.revealErrors = [:]
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1, "the sync after a failure waits")
        try await service.importLdkIndexes()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 4, taproot.floorKey: 9])
        XCTAssertEqual(try record().imported, mainKeys)
        try await service.sync()
        let address = try await service.newAddress(account: taproot)
        XCTAssertEqual(address.index, 10)
    }

    func testAnAppThatDiedBeforeTheAnswerStillOwesTheImport() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        try await openUsedSeed()
        let dead = try XCTUnwrap(service)
        let read = Task { try await dead.importLdkIndexes() }
        await hold.waitUntilReached()

        // The next start, with no request from the caller
        settings.ldkReadHold = nil
        settings.ldkIndexes = [index("native_segwit", 6)]
        service = makeService()
        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertTrue(result.importPending)
        await assertImportPending()
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 7)
        hold.release()
        _ = try? await read.value
    }

    func testAnAppThatDiedWhileTheWalletRevealedStillOwesTheImport() async throws {
        settings.ldkIndexes = [index("native_segwit", 6)]
        let first = try await openUsedSeed()
        try await service.sync()
        // A scan covered the account before the import got its answer
        settings.ldkIndexes = [index("native_segwit", 9)]
        let hold = Hold()
        first.revealHold = hold
        let dead = try XCTUnwrap(service)
        let read = Task { try await dead.importLdkIndexes(reread: true) }
        await hold.waitUntilReached()

        // Died in the reveal: the account owes a scan already, and its floor is the old one
        XCTAssertEqual(try record().scanned, [])
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 6])

        service = makeService()
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        await assertScanOwed()
        try await service.importLdkIndexes(reread: true)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 9])
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .nativeSegwit, accountIndex: 0)], 9)
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 10)
        hold.release()
        _ = try? await read.value
    }

    func testAnAppThatDiedBetweenTheRevealAndTheFloorStillOwesTheImport() async throws {
        settings.ldkIndexes = [index("native_segwit", 6)]
        let first = try await openUsedSeed()
        let hold = Hold()
        first.revealHold = hold
        let dead = try XCTUnwrap(service)
        let read = Task { try await dead.importLdkIndexes() }
        await hold.waitUntilReached()

        XCTAssertEqual(try record().floors, [:])
        XCTAssertEqual(try record().imported, [])

        // The store has the addresses and the record does not: the import runs again and the store ignores it
        service = makeService()
        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)
        XCTAssertTrue(result.importPending)
        await assertImportPending()
        try await service.sync()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 6])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 7)
        hold.release()
        _ = try? await read.value
    }

    func testAWipeDuringTheReadLeavesNoRecordAndANewWalletOwesNothing() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        settings.ldkIndexes = [index("native_segwit", 6)]
        try await openUsedSeed()
        let service = try XCTUnwrap(service)
        let read = Task { try await service.importLdkIndexes() }
        await hold.waitUntilReached()

        try await service.wipe(walletIndex: 0)
        hold.release()
        do {
            try await read.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is OnchainWalletError || error is OnchainWalletNotOpen, "\(error)")
        }

        XCTAssertNil(try floorStore.load(walletIndex: 0), "the import did not bring the record back")

        // A wallet created after the wipe
        settings.ldkReadHold = nil
        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)
        XCTAssertFalse(result.importPending)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    func testAnAnswerForAWalletThatWasReplacedIsNotApplied() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        settings.ldkIndexes = [index("native_segwit", 6)]
        try await openUsedSeed()
        let service = try XCTUnwrap(service)
        let read = Task { try await service.importLdkIndexes() }
        await hold.waitUntilReached()

        // The wallet is stopped and opened again while the read is on the network
        settings.ldkReadHold = nil
        let second = core.willOpen()
        _ = try await service.open(walletIndex: 0, requiredGap: nil)
        hold.release()
        _ = try? await read.value

        XCTAssertTrue(reveals(second).isEmpty)
        XCTAssertEqual(try record().floors, [:])
        await assertImportPending()
        // Its own first sync is not put off by the failure of the other one
        try await self.service.sync()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 6])
    }

    func testAWalletOpenedDuringTheReadOfTheOneBeforeItReadsAtOnce() async throws {
        let hold = Hold()
        settings.ldkReadHold = hold
        try await openUsedSeed()
        let service = try XCTUnwrap(service)
        let first = Task { try? await service.importLdkIndexes() }
        await hold.waitUntilReached()

        // A restore at the same index while that read is still on the network
        try await service.wipe(walletIndex: 0)
        settings.ldkReadHold = nil
        settings.ldkIndexes = [index("native_segwit", 8)]
        try await openUsedSeed()
        let start = Date()
        try await service.importLdkIndexes()

        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertEqual(settings.ldkReads.count, 2)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 8])
        hold.release()
        _ = await first.value
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 8])
    }

    func testAWalletCreatedAfterAWipeOwesNothingOnceLdkNodesFilesAreGone() async throws {
        settings.ldkNodeRan = true
        settings.ldkIndexes = [index("native_segwit", 30)]
        try await openUsedSeed()
        try await service.sync()

        // The app's wipe removes ldk-node's directory with the rest of the wallet
        try await service.wipe(walletIndex: 0)
        settings.ldkNodeRan = false
        core.storeExists = false
        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertFalse(result.importPending)
        XCTAssertNil(result.owedScanStopGap)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        XCTAssertEqual(settings.ldkReads.count, 1)
    }

    func testAWalletCreatedBesideLeftoverFilesOfLdkNodeOwesTheImport() async throws {
        // A wipe that left ldk-node's directory behind: the new wallet cannot be told from one ldk-node ran
        settings.ldkNodeRan = true
        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)
        XCTAssertTrue(result.importPending)
        XCTAssertEqual(result.owedScanStopGap, 1000)
    }

    func testALostStoreKeepsWhatWasImported() async throws {
        settings.ldkIndexes = [index("native_segwit", 30), index("taproot", 4)]
        try await openUsedSeed()
        try await service.sync()
        try await service.stop()

        // The store is gone, the record is not
        core.storeExists = false
        let wallet = core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertFalse(result.importPending)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertEqual(reveals(wallet), ["reveal nativeSegwit/0 to 30"])
        await assertScanOwed()
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
    }

    func testALostRecordOwesTheImportAgain() async throws {
        settings.ldkIndexes = [index("native_segwit", 30)]
        try await openUsedSeed()
        try await service.sync()
        try await service.stop()

        try Data("not json".utf8).write(to: floorsUrl())
        let wallet = core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertTrue(result.importPending)
        await assertImportPending()
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 2)
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
    }

    func testARecordDeletedWhileTheWalletIsOpenOwesTheImportAgain() async throws {
        settings.ldkIndexes = [index("native_segwit", 30)]
        try await openUsedSeed()
        try await service.sync()
        _ = try await service.newAddress(account: nil)

        try FileManager.default.removeItem(at: floorsUrl())

        await assertImportPending()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 31], "the floors of the session are kept")
        try await service.sync()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 32)
    }

    func testFloorsDroppedFromARecordWithoutATagTakeTheImportWithThem() async throws {
        // A record this service did not write: imported, with floors, and no tag that says whose they are
        try floorStore.update(walletIndex: 0) { _ in
            var floors = OnchainWalletFloors(requiredGap: 20, importOwed: true)
            floors.floors = [self.nativeSegwit.floorKey: 40]
            floors.scanned = self.keys(self.nativeSegwit)
            floors.imported = self.mainKeys
            return floors
        }
        core.storeExists = true
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = core.willOpen()

        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertTrue(result.importPending)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertEqual(try record().floors, [:])
        XCTAssertEqual(try record().imported, [])
        await assertImportPending()
        // The import brings back what ldk-node handed out
        try await service.sync()
        XCTAssertEqual(settings.ldkReads.count, 1)
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30])
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
    }

    func testARecordWithoutATagOrFloorsKeepsItsImport() async throws {
        try floorStore.update(walletIndex: 0) { _ in
            var floors = OnchainWalletFloors(requiredGap: 20, importOwed: true)
            floors.scanned = self.keys(self.nativeSegwit)
            floors.imported = self.mainKeys
            return floors
        }
        core.storeExists = true
        core.willOpen()

        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertFalse(result.importPending)
        XCTAssertNil(result.owedScanStopGap)
        _ = try await service.newAddress(account: nil)
        XCTAssertTrue(settings.ldkReads.isEmpty)
    }

    func testTheRecordOfAnotherSeedGivesItsImportToNoOne() async throws {
        // A wipe removed the store of an imported wallet and died before it removed the record
        try floorStore.update(walletIndex: 0) { _ in
            var floors = OnchainWalletFloors(requiredGap: 20, walletTag: "the wallet that was wiped", importOwed: true)
            floors.floors = [self.nativeSegwit.floorKey: 300]
            floors.imported = self.mainKeys
            return floors
        }
        core.storeExists = false

        // A restored seed at that index owes its own import
        try await openUsedSeed()
        XCTAssertEqual(try record().imported, [])
        XCTAssertEqual(try record().floors, [:])
        await assertImportPending()
    }

    func testANewSeedAfterAWipeThatDiedHalfwayOwesNoImport() async throws {
        try floorStore.update(walletIndex: 0) { _ in
            OnchainWalletFloors(requiredGap: 20, walletTag: "the wallet that was wiped", importOwed: true)
        }
        core.storeExists = false
        core.willOpen()

        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertFalse(result.importPending)
        XCTAssertFalse(try record().importOwed)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
        XCTAssertTrue(settings.ldkReads.isEmpty)
    }

    func testARequestOfAnOpenThatDiedOwesTheImportToo() async throws {
        let hold = Hold()
        core.willOpen(hold: hold)
        let dead = makeService()
        let open = Task { try await dead.open(walletIndex: 0, requiredGap: 20) }
        await hold.waitUntilReached()

        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: nil)

        XCTAssertTrue(result.importPending)
        XCTAssertTrue(try record().importOwed)
        hold.release()
        _ = try? await open.value
    }

    func testTheImportStaysDoneWhenTheCallerAsksForAGapAgain() async throws {
        settings.ldkIndexes = [index("native_segwit", 30)]
        try await openUsedSeed()
        try await service.sync()
        try await service.stop()

        core.willOpen()
        let result = try await service.open(walletIndex: 0, requiredGap: 20)

        XCTAssertFalse(result.importPending)
        XCTAssertNil(result.owedScanStopGap)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 31)
        XCTAssertEqual(settings.ldkReads.count, 1)
    }

    // MARK: - The record

    func testOnlyALostRecordForgetsWhatWasImported() {
        let imported = OnchainWalletFloors().oweImport().imported(nativeSegwit)
        XCTAssertFalse(imported.isImportOwed(nativeSegwit))
        XCTAssertTrue(imported.isImportOwed(taproot))
        XCTAssertFalse(imported.withLostStore().isImportOwed(nativeSegwit), "the floors still hold what was imported")
        XCTAssertFalse(imported.requireGap(1000).isImportOwed(nativeSegwit))
        XCTAssertTrue(imported.withLostRecord().isImportOwed(nativeSegwit))
        XCTAssertTrue(imported.raise(taproot, to: UInt32.max).withoutFloorsAbove(100).isImportOwed(nativeSegwit), "floors were dropped")
        XCTAssertTrue(OnchainWalletFloors.lost.isImportOwed(nativeSegwit))
        // A wallet that is new owes none, whatever is in `imported`
        XCTAssertFalse(OnchainWalletFloors().isImportOwed(nativeSegwit))
        XCTAssertFalse(OnchainWalletFloors(requiredGap: 1000).isImportOwed(nativeSegwit))
    }

    func testTheImportStateIsStoredAndARecordFromBeforeItOwesItWithAGap() throws {
        let stored = OnchainWalletFloors(requiredGap: 20, walletTag: "tag").oweImport().imported(nativeSegwit)
        try floorStore.update(walletIndex: 0) { _ in stored }
        XCTAssertEqual(try record(), stored)

        try Data(#"{"floors":{"nativeSegwit:0":4},"requiredGap":20,"scanned":[],"walletTag":"tag"}"#.utf8).write(to: floorsUrl())
        XCTAssertTrue(try record().importOwed, "a seed that was used before")
        XCTAssertEqual(try record().imported, [])

        try Data(#"{"floors":{"nativeSegwit:0":4},"scanned":[],"walletTag":"tag"}"#.utf8).write(to: floorsUrl())
        XCTAssertFalse(try record().importOwed)
    }

    // MARK: - Logs

    func testNoIndexAndNoSecretReachesTheLog() async throws {
        let passphrase = "correct horse battery staple"
        settings.passphrase = passphrase
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [
            index("native_segwit", 31337), index("taproot", OnchainWalletService.maxRevealIndex + 4242),
            OnchainLdkRevealIndex(storageSuffix: "legacy", state: .unreadable(reason: "index 77123 is out of range")),
        ]
        let logFile = Bitkit.Logger.sessionLogFile
        let offset = (try? FileManager.default.attributesOfItem(atPath: logFile)[.size] as? UInt64) ?? 0

        settings.ldkReadError = OnchainWalletError.Internal(reason: "bad key \(FakeOnchainWallet.xpub)")
        try await openUsedSeed()
        try await service.sync()
        settings.ldkReadError = nil
        try await service.importLdkIndexes()
        try await service.sync()
        _ = try await service.newAddress(account: nil)

        Bitkit.Logger.queue.sync {}
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: logFile))
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let written = try String(decoding: XCTUnwrap(handle.readToEnd()), as: UTF8.self)

        XCTAssertTrue(written.contains("Import of ldk-node's address indexes is pending"))
        XCTAssertTrue(written.contains("Refused the index ldk-node stored for taproot:0"))
        XCTAssertTrue(written.contains("Could not read ldk-node's index of legacy:0: index ##### is out of range"))
        XCTAssertFalse(written.contains("77123"))
        XCTAssertFalse(written.contains("31337"))
        XCTAssertFalse(written.contains("104242"))
        XCTAssertFalse(written.contains("abandon"))
        XCTAssertFalse(written.contains(passphrase))
        XCTAssertFalse(written.contains(FakeOnchainWallet.xpub))
    }
}
