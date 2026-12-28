@testable import Bitkit
import BitkitCore
import XCTest

/// What a wallet owes at its first open: the created mark, and every way a create, an open, a loss or a wipe can be
/// cut short and opened again. On the real mark and record files, with a stand-in for bitkit-core.
final class OnchainGapRuleTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var mark: OnchainCreatedMark!
    private var service: OnchainWalletService!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-gap-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        mark = settings.createdMark
        restartApp()
    }

    override func tearDownWithError() throws {
        setWritable(floorsUrl.deletingLastPathComponent(), true)
        setWritable(markUrl.deletingLastPathComponent(), true)
        try? FileManager.default.removeItem(at: directory)
    }

    private var floorsUrl: URL {
        directory.appendingPathComponent("wallet0/floors/floors.json")
    }

    private var markUrl: URL {
        FakeSettings.markUrl(directory)
    }

    private var markExists: Bool {
        FileManager.default.fileExists(atPath: markUrl.path)
    }

    /// The service of the run before is gone with everything it held in memory.
    private func restartApp() {
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: mark)
    }

    private func setWritable(_ url: URL, _ isWritable: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: isWritable ? 0o700 : 0o500], ofItemAtPath: url.path)
    }

    private func record() throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: 0))
    }

    @discardableResult
    private func open() async throws -> OnchainWalletOpenResult {
        core.willOpen()
        return try await service.open(walletIndex: 0)
    }

    private func assertOpensAsNew(file: StaticString = #filePath, line: UInt = #line) async throws {
        let result = try await open()
        XCTAssertNil(result.owedScanStopGap, file: file, line: line)
        XCTAssertFalse(result.importPending, file: file, line: line)
        XCTAssertFalse(markExists, "the mark goes before an address can leave", file: file, line: line)
        _ = try await service.newAddress(account: nil)
    }

    private func assertOpensAsUsed(file: StaticString = #filePath, line: UInt = #line) async throws {
        let result = try await open()
        XCTAssertEqual(result.owedScanStopGap, 1000, file: file, line: line)
        XCTAssertTrue(result.importPending, file: file, line: line)
        XCTAssertFalse(markExists, file: file, line: line)
        // For good: also at the open after that
        restartApp()
        let again = try await open()
        XCTAssertEqual(again.owedScanStopGap, 1000, file: file, line: line)
        XCTAssertTrue(again.importPending, file: file, line: line)
    }

    // MARK: - The created mark

    func testAMarkMatchesOnlyItsOwnSeed() throws {
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: "two")
        XCTAssertTrue(mark.matches(walletIndex: 0, mnemonic: "one", passphrase: "two"))
        XCTAssertFalse(mark.matches(walletIndex: 0, mnemonic: "one", passphrase: nil))
        XCTAssertFalse(mark.matches(walletIndex: 0, mnemonic: "onet", passphrase: "wo"))
        XCTAssertFalse(mark.matches(walletIndex: 0, mnemonic: "three", passphrase: "two"))
        XCTAssertFalse(mark.matches(walletIndex: 1, mnemonic: "one", passphrase: "two"))
    }

    func testAnEmptyPassphraseCountsAsNoneInTheMark() throws {
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: "")
        XCTAssertTrue(mark.matches(walletIndex: 0, mnemonic: "one", passphrase: nil))
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: nil)
        XCTAssertTrue(mark.matches(walletIndex: 0, mnemonic: "one", passphrase: ""))
    }

    func testAMarkThatIsMissingCutShortTooLongOrUnreadableDoesNotMatch() throws {
        XCTAssertFalse(mark.matches(walletIndex: 0, mnemonic: "one", passphrase: nil))
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: nil)
        let whole = try Data(contentsOf: markUrl)
        XCTAssertEqual(whole.count, 64)
        for changed in [Data(), whole.dropLast(), whole + [0], whole.prefix(32) + [0] + whole.suffix(32)] {
            try Data(changed).write(to: markUrl)
            XCTAssertFalse(mark.matches(walletIndex: 0, mnemonic: "one", passphrase: nil), "\(changed.count)")
        }
        try FileManager.default.removeItem(at: markUrl)
        try FileManager.default.createDirectory(at: markUrl, withIntermediateDirectories: true)
        XCTAssertFalse(mark.matches(walletIndex: 0, mnemonic: "one", passphrase: nil))
    }

    func testTwoMarksOfOneSeedDifferAndHoldNothingOfIt() throws {
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: nil)
        let first = try Data(contentsOf: markUrl)
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: nil)
        let second = try Data(contentsOf: markUrl)
        XCTAssertNotEqual(first.prefix(32), second.prefix(32))
        XCTAssertNotEqual(first.suffix(32), second.suffix(32))
        XCTAssertNil(first.range(of: Data("one".utf8)))
    }

    func testTheMarkIsKeptOutOfBackups() throws {
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: nil)
        let values = try markUrl.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testDeletingAMarkRemovesTheCopyOfAWriteThatDiedAndNeedsNoMark() throws {
        try mark.delete(walletIndex: 0)
        try mark.write(walletIndex: 0, mnemonic: "one", passphrase: nil)
        let copy = markUrl.appendingPathExtension("tmp")
        try Data([1]).write(to: copy)
        try mark.delete(walletIndex: 0)
        XCTAssertFalse(markExists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        try mark.delete(walletIndex: 0)
    }

    // MARK: - Create, then the first open

    func testAWalletThatWasCreatedOpensAsNew() async throws {
        try settings.markCreated()
        try await assertOpensAsNew()
        XCTAssertNil(try record().requiredGap)
        XCTAssertNil(try record().requestedGap)
        XCTAssertFalse(try record().importOwed)
    }

    func testAWalletWhosePassphraseIsEmptyInTheKeychainOpensAsNew() async throws {
        try settings.markCreated()
        settings.passphrase = ""
        try await assertOpensAsNew()
    }

    func testAMarkOfAnotherSeedMakesNoWalletNew() async throws {
        try settings.markCreated()
        settings.passphrase = "of a seed that was restored"
        try await assertOpensAsUsed()
    }

    func testADeathAfterTheRecordOpensAsNew() async throws {
        try settings.markCreated()
        let hold = Hold()
        core.willOpen(hold: hold)
        let dead = try XCTUnwrap(service)
        let dying = Task { try await dead.open(walletIndex: 0) }
        await hold.waitUntilReached()
        XCTAssertEqual(try record(), OnchainWalletFloors())
        XCTAssertTrue(markExists)

        restartApp()
        try await assertOpensAsNew()
        hold.release()
        _ = try? await dying.value
    }

    func testADeathAfterTheStoreOpensAsNew() async throws {
        try settings.markCreated()
        try floorStore.update(walletIndex: 0) { _ in OnchainWalletFloors() }
        core.storeExists = true
        try await assertOpensAsNew()
    }

    func testADeathAfterTheMarkWentOwesOneScanTooMany() async throws {
        try settings.markCreated()
        let hold = Hold()
        core.willOpen().xpubHold = hold
        let dead = try XCTUnwrap(service)
        let dying = Task { try await dead.open(walletIndex: 0) }
        await hold.waitUntilReached()
        XCTAssertFalse(markExists)
        XCTAssertNil(try record().walletTag)

        restartApp()
        try await assertOpensAsUsed()
        hold.release()
        _ = try? await dying.value
    }

    func testAnAdoptionThatCannotBeWrittenOwesOneScanTooMany() async throws {
        try settings.markCreated()
        let floors = floorsUrl.deletingLastPathComponent()
        core.onOpen = { self.setWritable(floors, false) }
        let wallet = core.willOpen()
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("opened")
        } catch {}
        XCTAssertTrue(wallet.isStopped)

        core.onOpen = nil
        setWritable(floors, true)
        restartApp()
        try await assertOpensAsUsed()
    }

    func testAMarkThatCannotBeDeletedFailsTheOpenAndTheNextOneIsNew() async throws {
        try settings.markCreated()
        setWritable(markUrl.deletingLastPathComponent(), false)
        let wallet = core.willOpen()
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("opened")
        } catch {}
        XCTAssertTrue(wallet.isStopped)
        XCTAssertNil(try record().walletTag, "nothing was adopted")
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("handed out")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen, "\(error)")
        }

        setWritable(markUrl.deletingLastPathComponent(), true)
        restartApp()
        try await assertOpensAsNew()
    }

    func testAnOpenThatFailedInTheStoreKeepsTheMark() async throws {
        try settings.markCreated()
        for error in [OnchainWalletError.Persistence(reason: "disk full"), .SeedMismatch, .Internal(reason: "bug")] {
            core.willFail(error)
            _ = try? await service.open(walletIndex: 0)
            XCTAssertTrue(markExists, "\(error)")
        }
        try await assertOpensAsNew()
    }

    func testACancelledFirstOpenNeverOpensAsNewAfterItsMarkWent() async throws {
        try settings.markCreated()
        let hold = Hold()
        core.willOpen().xpubHold = hold
        let service = try XCTUnwrap(service)
        let opening = Task { try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        opening.cancel()
        hold.release()
        _ = try? await opening.value

        // The open got as far as adopting the record, which says that nothing is owed, and no address had left
        let result = try await open()
        XCTAssertNil(result.owedScanStopGap)
        XCTAssertEqual(try record().walletTag, FakeOnchainWallet.tag)
    }

    // MARK: - A created wallet in use, later loss

    func testAnOwnRecordThatOwesNothingStillOwesNothingWithoutAMark() async throws {
        try settings.markCreated()
        try await open()
        for _ in 0 ..< 2 {
            restartApp()
            let result = try await open()
            XCTAssertNil(result.owedScanStopGap)
            XCTAssertFalse(result.importPending)
            XCTAssertNil(try record().requestedGap, "discarded")
        }
    }

    func testAnOwnRecordBesideALeftoverMarkKeepsItsDebtAndTheMarkGoes() async throws {
        try await open()
        restartApp()
        try settings.markCreated()
        let result = try await open()
        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertTrue(result.importPending)
        XCTAssertFalse(markExists)
    }

    func testEveryLossOfACreatedWalletOwesTheWidestScan() async throws {
        let losses: [(String, () throws -> Void)] = [
            ("store", { self.core.storeExists = false }),
            ("record", { try FileManager.default.removeItem(at: self.floorsUrl) }),
            ("record cut short", { try Data("{".utf8).write(to: self.floorsUrl) }),
            ("both", { self.core.storeExists = false; try FileManager.default.removeItem(at: self.floorsUrl) }),
            ("store and a record cut short", { self.core.storeExists = false; try Data("{".utf8).write(to: self.floorsUrl) }),
        ]
        for (name, lose) in losses {
            try settings.markCreated()
            let created = try await open()
            XCTAssertNil(created.owedScanStopGap, name)
            try await service.stop()
            try lose()
            restartApp()
            let result = try await open()
            XCTAssertEqual(result.owedScanStopGap, 1000, name)
            // A lost store leaves the record, which knows that ldk-node never ran the seed
            XCTAssertEqual(result.importPending, name != "store", name)
            try await service.wipe(walletIndex: 0)
        }
    }

    /// An open that found the store corrupt, and died before the next one ended, leaves such a record.
    func testAnUntaggedRecordOfALossWithoutAStoreIsNoneWhileTheMarkMatches() async throws {
        try settings.markCreated()
        try floorStore.update(walletIndex: 0) { _ in OnchainWalletFloors.lost }
        core.storeExists = false
        core.willOpen()
        let result = try await service.open(walletIndex: 0)
        XCTAssertNil(result.owedScanStopGap)
        XCTAssertFalse(result.importPending)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    func testAStoreWithoutARecordIsALossAlsoWhileTheMarkMatches() async throws {
        try settings.markCreated()
        core.storeExists = true
        try await assertOpensAsUsed()
    }

    func testACorruptStoreOfANewWalletOwesTheScan() async throws {
        try settings.markCreated()
        core.storeExists = true
        core.willFail(.StoreCorrupt(reason: "bad"))
        let result = try await open()
        XCTAssertTrue(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000)
    }

    // MARK: - Used seeds

    func testASeedWithoutAMarkOwesTheScanAtEveryTry() async throws {
        core.willFail(.Persistence(reason: "disk full"))
        _ = try? await service.open(walletIndex: 0)
        XCTAssertEqual(try record().requestedGap, 1000)
        restartApp()
        core.willOpen().xpubError = OnchainWalletError.Internal(reason: "died before the adoption")
        _ = try? await service.open(walletIndex: 0)
        XCTAssertNil(try record().walletTag)
        restartApp()
        try await assertOpensAsUsed()
    }

    func testARecordOfAnotherSeedIsDroppedWithEverythingInIt() async throws {
        for isCreated in [true, false] {
            try floorStore.update(walletIndex: 0) { _ in
                var floors = OnchainWalletFloors(
                    floors: [self.nativeSegwit.floorKey: 40],
                    requiredGap: 1000,
                    walletTag: "another seed",
                    importOwed: true
                )
                floors.scanned = [self.nativeSegwit.floorKey]
                floors.imported = [self.nativeSegwit.floorKey]
                floors.nodeIndexCurrent = true
                // Left by an open of that seed that failed
                floors.requestedGap = 1000
                return floors
            }
            core.storeExists = false
            if isCreated {
                try settings.markCreated()
                try await assertOpensAsNew()
            } else {
                try await assertOpensAsUsed()
            }
            XCTAssertNotEqual(try record().floors[nativeSegwit.floorKey], 40)
            XCTAssertFalse(try record().nodeIndexCurrent)
            try await service.wipe(walletIndex: 0)
        }
    }

    func testAnEmptyRecordWithoutAMarkOwesTheScanAndIsNoUpdate() async throws {
        // What a restore leaves before it saves the seed. ldk-node's files say nothing about a restored seed.
        try settings.markCreated()
        core.storeExists = true
        try await service.wipeForUsedSeed(walletIndex: 0, isRestore: true)
        XCTAssertFalse(core.storeExists)
        XCTAssertFalse(markExists)
        XCTAssertTrue(FileManager.default.fileExists(atPath: floorsUrl.path))
        settings.ldkNodeRan = true
        try await assertOpensAsUsed()
        XCTAssertFalse(try record().nodeIndexCurrent)
    }

    func testOnlyAnUpdateInPlaceTrustsLdkNodesIndex() async throws {
        settings.ldkNodeRan = true
        try await open()
        XCTAssertTrue(try record().nodeIndexCurrent)
        // Kept by later opens, gone with the store
        restartApp()
        try await open()
        XCTAssertTrue(try record().nodeIndexCurrent)
        core.storeExists = false
        restartApp()
        try await open()
        XCTAssertFalse(try record().nodeIndexCurrent)
        try await service.wipe(walletIndex: 0)

        // A record that cannot be read is not one that is not there
        try FileManager.default.createDirectory(at: floorsUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: floorsUrl)
        restartApp()
        try await open()
        XCTAssertFalse(try record().nodeIndexCurrent)
        try await service.wipe(walletIndex: 0)

        // A store without its record
        core.storeExists = true
        restartApp()
        try await open()
        XCTAssertFalse(try record().nodeIndexCurrent)
        try await service.wipe(walletIndex: 0)

        // A wallet ldk-node left nothing of
        settings.ldkNodeRan = false
        restartApp()
        try await open()
        XCTAssertFalse(try record().nodeIndexCurrent)
    }

    // MARK: - Wipe

    func testAWipeDeletesTheMarkBeforeTheStore() async throws {
        try settings.markCreated()
        core.storeExists = true
        var markAtDelete: Bool?
        core.onDelete = { markAtDelete = self.markExists }
        core.deleteError = OnchainWalletError.StoreInUse
        do {
            try await service.wipe(walletIndex: 0)
            XCTFail("no error")
        } catch {}
        XCTAssertEqual(markAtDelete, false)

        // Cut short there: the seed is still on the phone and owes the scan
        core.deleteError = nil
        restartApp()
        try await assertOpensAsUsed()
    }

    func testAWipeThatCannotDeleteTheMarkFailsAndDeletesNothingElse() async throws {
        try settings.markCreated()
        try floorStore.update(walletIndex: 0) { _ in OnchainWalletFloors() }
        setWritable(markUrl.deletingLastPathComponent(), false)
        do {
            try await service.wipe(walletIndex: 0)
            XCTFail("no error")
        } catch {}
        XCTAssertTrue(core.deletes.isEmpty)
        XCTAssertNotNil(try floorStore.load(walletIndex: 0))
    }

    // MARK: - Property

    /// A seed that ever had an open succeed here, or that was not created here, never opens as new. The files are the
    /// real ones; a death is a new service that finds what the last one wrote.
    func testNoSequenceOpensAUsedSeedAsNew() async throws {
        for seed in 1 ... 60 {
            var random = SplitMix(state: UInt64(seed))
            var history: [String] = []
            var seedNumber = 0
            var hasSeed = false
            var isUsed = false
            var storeSeed: Int?
            var backup: (seed: Int, record: Data?)?

            func openOnce(_ outcome: Int) async throws {
                if core.storeExists, storeSeed != seedNumber {
                    core.willFail(.SeedMismatch)
                    _ = try? await service.open(walletIndex: 0)
                    return
                }
                let before = try? floorStore.load(walletIndex: 0)
                let tag = FakeOnchainWallet.tag(of: "xpub-\(seedNumber)")
                let hadOwnRecordAndStore = before?.walletTag == tag && core.storeExists
                let hadOwnRecord = before?.walletTag == tag
                if outcome == 0 {
                    core.willFail(.Persistence(reason: "died"))
                    _ = try? await service.open(walletIndex: 0)
                    return
                }
                let wallet = core.willOpen()
                wallet.accountXpub = "xpub-\(seedNumber)"
                if outcome == 1 {
                    // Died between the store and the mark's deletion
                    let markBefore = try? Data(contentsOf: markUrl)
                    wallet.xpubError = OnchainWalletError.Internal(reason: "died")
                    _ = try? await service.open(walletIndex: 0)
                    try markBefore?.write(to: markUrl)
                    storeSeed = seedNumber
                    return
                }
                if outcome == 2 {
                    wallet.xpubError = OnchainWalletError.Internal(reason: "died")
                    _ = try? await service.open(walletIndex: 0)
                    storeSeed = seedNumber
                    return
                }
                let result = try await service.open(walletIndex: 0)
                storeSeed = seedNumber
                if isUsed, !hadOwnRecordAndStore {
                    XCTAssertEqual(result.owedScanStopGap, 1000, "\(seed): \(history)")
                    XCTAssertTrue(result.importPending || hadOwnRecord, "\(seed): \(history)")
                }
                XCTAssertFalse(markExists, "\(seed): \(history)")
                isUsed = true
            }

            for _ in 0 ..< 25 {
                let step = random.next(12)
                history.append("\(step)")
                switch step {
                case 0 where !hasSeed, 1 where !hasSeed:
                    // Create, or restore after its wipe. A create may meet the files of a seed that is gone.
                    seedNumber += 1
                    settings.mnemonic = "seed \(seedNumber)"
                    hasSeed = true
                    isUsed = step == 1
                    if step == 0 {
                        try settings.markCreated()
                    } else {
                        try await service.wipe(walletIndex: 0)
                        storeSeed = nil
                        try floorStore.update(walletIndex: 0) { _ in OnchainWalletFloors() }
                    }
                case 2, 3, 4, 5:
                    guard hasSeed else { continue }
                    try await openOnce(Int(random.next(6)))
                    restartApp()
                case 6:
                    try? FileManager.default.removeItem(at: floorsUrl)
                case 7:
                    core.storeExists = false
                    storeSeed = nil
                case 8 where hasSeed:
                    backup = (seedNumber, try? Data(contentsOf: floorsUrl))
                case 9:
                    // An older backup put back on the phone: the seed and the record return, mark and store do not
                    guard let backup else { continue }
                    seedNumber = backup.seed
                    settings.mnemonic = "seed \(seedNumber)"
                    hasSeed = true
                    isUsed = true
                    core.storeExists = false
                    storeSeed = nil
                    try mark.delete(walletIndex: 0)
                    try? FileManager.default.removeItem(at: floorsUrl)
                    if let record = backup.record {
                        try FileManager.default.createDirectory(at: floorsUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try record.write(to: floorsUrl)
                    }
                    restartApp()
                case 10:
                    // A wipe, cut short at the store or not. A seed that stays was used or lost its mark.
                    core.deleteError = random.next(2) == 0 ? OnchainWalletError.StoreInUse : nil
                    let isWhole = await (try? service.wipe(walletIndex: 0)) != nil
                    core.deleteError = nil
                    if isWhole {
                        storeSeed = nil
                        hasSeed = false
                    } else {
                        isUsed = true
                    }
                    restartApp()
                case 11 where hasSeed:
                    // Reinstalled, with the seed still in the keychain
                    core.storeExists = false
                    storeSeed = nil
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent("wallet0"))
                    isUsed = true
                    restartApp()
                default:
                    continue
                }
            }
            try? await service.wipe(walletIndex: 0)
        }
    }
}

/// The same sequence at every run for one start value.
struct SplitMix {
    var state: UInt64

    mutating func next(_ bound: UInt64) -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return (z ^ (z >> 31)) % bound
    }
}
