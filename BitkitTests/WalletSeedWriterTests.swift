@testable import Bitkit
import XCTest

private struct DiedHere: Error {}

/// A phone that keeps the order of what a flow does to it.
private final class RecordingPhone: @unchecked Sendable {
    private let lock = NSLock()
    private var _steps: [String] = []
    private var _seed: String?
    private var _passphrase: String?
    var allowsWork = true
    var seedIsUnreadable = false
    var marked: String?
    var owesRestore = false
    /// The step before which the app dies.
    var diesBefore: String?
    /// Runs in the middle of each flow, so that flows started together would overlap.
    var pause: @Sendable () async -> Void = {}

    init(seed: String? = nil, passphrase: String? = nil) {
        _seed = seed
        _passphrase = passphrase
    }

    var steps: [String] {
        lock.withLock { _steps }
    }

    var seed: String? {
        lock.withLock { _seed }
    }

    var passphrase: String? {
        lock.withLock { _passphrase }
    }

    func step(_ name: String, _ change: (RecordingPhone) -> Void = { _ in }) throws {
        try lock.withLock {
            if diesBefore == name {
                throw DiedHere()
            }
            _steps.append(name)
            change(self)
        }
    }

    func wipe() throws {
        try step("wipe") {
            $0._seed = nil
            $0._passphrase = nil
        }
    }

    func writer(turn: WalletIdentityTurn = WalletIdentityTurn()) -> WalletSeedWriter {
        WalletSeedWriter(
            turn: turn,
            allowsWork: { self.allowsWork },
            hasSeed: { _ in
                if self.seedIsUnreadable {
                    throw KeychainError.failedToLoad
                }
                return self.seed != nil
            },
            stopOnchainWallet: { _ in
                try self.step("stop")
                await self.pause()
            },
            replaceOnchainWallet: { _, _ in
                try self.step("replace")
                await self.pause()
            },
            markCreated: { _, mnemonic, passphrase in try self.step("mark") { $0.marked = "\(mnemonic) \(passphrase ?? "")" } },
            forgetRecord: { _, _ in try self.step("forget the record") },
            openOnchainWallet: { _ in try? self.step("open") },
            markRestore: { try self.step("mark restore") { $0.owesRestore = true } },
            forgetRestore: { try self.step("forget restore") { $0.owesRestore = false } },
            deletePassphrase: { _ in try self.step("delete passphrase") { $0._passphrase = nil } },
            savePassphrase: { _, passphrase in
                try self.step("save passphrase") {
                    // As the keychain: a value that is there is never written over
                    XCTAssertNil($0._passphrase)
                    $0._passphrase = passphrase
                }
            },
            saveSeed: { _, seed in try self.step("save seed") { $0._seed = seed } }
        )
    }
}

final class WalletSeedWriterTests: XCTestCase {
    func testCreateSavesTheSeedLast() async throws {
        let phone = RecordingPhone(passphrase: "left behind")
        try await phone.writer().create(walletIndex: 0, mnemonic: "words", passphrase: "mine", prepare: { try? phone.step("prepare") }) {
            try? phone.step("saved")
        }
        XCTAssertEqual(
            phone.steps,
            ["stop", "forget restore", "prepare", "mark", "delete passphrase", "save passphrase", "save seed", "saved", "open"]
        )
        XCTAssertEqual(phone.marked, "words mine")
        XCTAssertEqual(phone.seed, "words")
        XCTAssertEqual(phone.passphrase, "mine")
    }

    func testRestoreReplacesTheOnchainWalletBeforeItSavesAnything() async throws {
        let phone = RecordingPhone(passphrase: "left behind")
        try await phone.writer().restore(
            walletIndex: 0,
            mnemonic: "words",
            passphrase: "mine",
            isImport: false,
            prepare: { try? phone.step("prepare") }
        ) {
            try? phone.step("saved")
        }
        XCTAssertEqual(phone.steps, ["replace", "mark restore", "prepare", "delete passphrase", "save passphrase", "save seed", "saved"])
        XCTAssertEqual(phone.passphrase, "mine")
    }

    /// The next start would open the wallet without its backup, and its uploads would replace that.
    func testNoSeedIsRestoredWithoutTheMarkOfTheRestore() async {
        let phone = RecordingPhone()
        phone.diesBefore = "mark restore"
        try? await phone.writer().restore(walletIndex: 0, mnemonic: "words", passphrase: nil, isImport: false) { XCTFail("saved") }
        XCTAssertNil(phone.seed)
        XCTAssertEqual(phone.steps, ["replace"])
    }

    func testARestoreThatDiesOnceTheSeedIsSavedIsStillOwed() async throws {
        let phone = RecordingPhone()
        try await phone.writer().restore(walletIndex: 0, mnemonic: "words", passphrase: nil, isImport: false) {
            XCTAssertTrue(phone.owesRestore)
        }
        XCTAssertTrue(phone.owesRestore, "only the restore itself ends it")
    }

    func testAnImportLeavesTheMarkOfARestoreAsItIs() async throws {
        for owesRestore in [false, true] {
            let phone = RecordingPhone()
            phone.owesRestore = owesRestore
            try await phone.writer().restore(walletIndex: 0, mnemonic: "words", passphrase: nil, isImport: true) {}
            XCTAssertEqual(phone.seed, "words")
            XCTAssertEqual(phone.owesRestore, owesRestore)
        }
    }

    func testAWalletWhoseMarkCannotBeWrittenIsCreatedAnyway() async throws {
        let phone = RecordingPhone()
        phone.diesBefore = "mark"
        try await phone.writer().create(walletIndex: 0, mnemonic: "words", passphrase: nil) {}
        XCTAssertEqual(phone.seed, "words")
        XCTAssertEqual(phone.steps, ["stop", "forget restore", "forget the record", "delete passphrase", "save seed", "open"])
    }

    func testNoWordsAreSavedForANewWalletWhileTheMarkOfARestoreIsLeft() async {
        let phone = RecordingPhone()
        phone.owesRestore = true
        phone.diesBefore = "forget restore"
        do {
            try await phone.writer().create(walletIndex: 0, mnemonic: "words", passphrase: nil) {}
            XCTFail("Created a wallet that waits for a backup")
        } catch {}
        XCTAssertNil(phone.seed)
        XCTAssertEqual(phone.steps, ["stop"])
    }

    /// The first open can take long, and a wipe that is asked for meanwhile must not wait for it.
    func testTheWalletOpensAfterTheTurn() async throws {
        let phone = RecordingPhone()
        let turn = WalletIdentityTurn()
        let hold = Hold()
        var writer = phone.writer(turn: turn)
        writer.openOnchainWallet = { _ in await hold.wait() }
        let flow = Task { [writer] in try await writer.create(walletIndex: 0, mnemonic: "words", passphrase: nil) {} }
        await hold.waitUntilReached()
        var didWipe = false
        try await turn.withTurn(within: .seconds(5)) { didWipe = true }
        XCTAssertTrue(didWipe)
        hold.release()
        try await flow.value
    }

    func testAPassphraseLeftBehindNeverJoinsAWalletWithoutOne() async throws {
        for passphrase in [nil, ""] {
            let created = RecordingPhone(passphrase: "left behind")
            try await created.writer().create(walletIndex: 0, mnemonic: "words", passphrase: passphrase) {}
            XCTAssertNil(created.passphrase)
            let restored = RecordingPhone(passphrase: "left behind")
            try await restored.writer().restore(walletIndex: 0, mnemonic: "words", passphrase: passphrase, isImport: false) {}
            XCTAssertNil(restored.passphrase)
        }
    }

    func testAPhoneWithAWalletIsLeftAsItIs() async throws {
        let phone = RecordingPhone(seed: "first", passphrase: "mine")
        await expectError(.walletExists) { try await phone.writer().create(walletIndex: 0, mnemonic: "second", passphrase: nil) { XCTFail("saved") } }
        await expectError(.walletExists) {
            try await phone.writer().restore(walletIndex: 0, mnemonic: "second", passphrase: nil, isImport: false) { XCTFail("saved") }
        }

        phone.allowsWork = false
        await expectError(.refused) { try await phone.writer().create(walletIndex: 0, mnemonic: "second", passphrase: nil) { XCTFail("saved") } }
        await expectError(.refused) {
            try await phone.writer().restore(walletIndex: 0, mnemonic: "second", passphrase: nil, isImport: false) { XCTFail("saved") }
        }

        // A keychain that cannot be read may hold a wallet
        phone.allowsWork = true
        phone.seedIsUnreadable = true
        do {
            try await phone.writer().create(walletIndex: 0, mnemonic: "second", passphrase: nil) { XCTFail("saved") }
            XCTFail("Created over a seed that may be there")
        } catch {
            XCTAssertTrue(error is KeychainError)
        }

        XCTAssertEqual(phone.steps, [])
        XCTAssertEqual(phone.seed, "first")
        XCTAssertEqual(phone.passphrase, "mine")
    }

    func testAnAppThatDiesOnTheWayHasNoWalletAndCanStartAnyFlowAgain() async throws {
        for step in ["stop", "delete passphrase", "save passphrase", "save seed"] {
            let phone = RecordingPhone()
            phone.diesBefore = step
            try? await phone.writer().create(walletIndex: 0, mnemonic: "first", passphrase: "first") { XCTFail("saved") }
            XCTAssertNil(phone.seed, step)
            phone.diesBefore = nil
            try await phone.writer().restore(walletIndex: 0, mnemonic: "second", passphrase: nil, isImport: false) {}
            XCTAssertEqual(phone.seed, "second")
            XCTAssertNil(phone.passphrase, step)
        }
        for step in ["replace", "mark restore", "delete passphrase", "save passphrase", "save seed"] {
            let phone = RecordingPhone()
            phone.diesBefore = step
            try? await phone.writer().restore(walletIndex: 0, mnemonic: "first", passphrase: "first", isImport: false) { XCTFail("saved") }
            XCTAssertNil(phone.seed, step)
            phone.diesBefore = nil
            try await phone.writer().create(walletIndex: 0, mnemonic: "second", passphrase: nil) {}
            XCTAssertEqual(phone.seed, "second")
            XCTAssertFalse(phone.owesRestore, "a new wallet waits for the backup of another one")
            XCTAssertNil(phone.passphrase, step)
        }
    }

    /// The gate of the wipe goes up while a flow runs its slow step.
    func testAFlowEndsWithoutASeedWhenAWipeIsAskedForMeanwhile() async throws {
        for isRestore in [false, true] {
            let phone = RecordingPhone(passphrase: "left behind")
            phone.pause = { phone.allowsWork = false }
            let turn = WalletIdentityTurn()
            let writer = phone.writer(turn: turn)
            await expectError(.refused) {
                if isRestore {
                    try await writer
                        .restore(walletIndex: 0, mnemonic: "words", passphrase: nil, isImport: false, prepare: { XCTFail("prepared") }) {
                            XCTFail("saved")
                        }
                } else {
                    try await writer.create(walletIndex: 0, mnemonic: "words", passphrase: nil, prepare: { XCTFail("prepared") }) { XCTFail("saved") }
                }
            }
            XCTAssertEqual(phone.steps, [isRestore ? "replace" : "stop"])
            var didWipe = false
            try await turn.withTurn(within: .seconds(5)) { didWipe = true }
            XCTAssertTrue(didWipe)
        }
    }

    func testAWipeGivesUpOnAFlowThatHangsAndRunsNothingBesideIt() async throws {
        let phone = RecordingPhone()
        let turn = WalletIdentityTurn()
        let hold = Hold()
        phone.pause = { await hold.wait() }
        let writer = phone.writer(turn: turn)
        let flow = Task { try await writer.restore(walletIndex: 0, mnemonic: "words", passphrase: nil, isImport: false) {} }
        await hold.waitUntilReached()
        do {
            try await turn.withTurn(within: .milliseconds(20)) { XCTFail("wiped beside a restore") }
            XCTFail("No error")
        } catch {
            XCTAssertTrue(error is OnchainTurnGate.TimedOut)
        }
        hold.release()
        try await flow.value
        // The turn is free again, and the wait that ended took no place in it
        var didWipe = false
        try await turn.withTurn(within: .seconds(5)) { didWipe = true }
        XCTAssertTrue(didWipe)
    }

    // MARK: - Waits that end

    private func flows(_ writer: WalletSeedWriter, saved: @escaping () -> Void = {}) -> [(String, () async throws -> Void)] {
        [
            ("create", { try await writer.create(walletIndex: 0, mnemonic: "words", passphrase: nil) { saved() } }),
            ("restore", { try await writer.restore(walletIndex: 0, mnemonic: "words", passphrase: nil, isImport: false) { saved() } }),
        ]
    }

    func testAFlowGivesUpOnATurnThatNeverComesAndTheNextTryWorks() async throws {
        for index in 0 ..< 2 {
            let phone = RecordingPhone(passphrase: "left behind")
            let turn = WalletIdentityTurn()
            var writer = phone.writer(turn: turn)
            writer.waitLimit = .milliseconds(50)
            let (name, flow) = flows(writer)[index]
            let hold = Hold()
            let holder = Task { await turn.withTurn { await hold.wait() } }
            await hold.waitUntilReached()

            await expectError(.refused, flow)
            XCTAssertEqual(phone.steps, [], name)
            XCTAssertEqual(phone.passphrase, "left behind", name)

            hold.release()
            await holder.value
            try await flow()
            XCTAssertEqual(phone.seed, "words", name)
        }
    }

    func testATurnThatComesJustInTimeRunsTheFlowOnce() async throws {
        for index in 0 ..< 2 {
            let phone = RecordingPhone()
            let turn = WalletIdentityTurn()
            var writer = phone.writer(turn: turn)
            writer.waitLimit = .seconds(5)
            var saves = 0
            let (name, flow) = flows(writer) { saves += 1 }[index]
            let hold = Hold()
            let holder = Task { await turn.withTurn { await hold.wait() } }
            await hold.waitUntilReached()
            let running = Task { try await flow() }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(phone.steps, [], name)
            hold.release()
            await holder.value
            try await running.value
            XCTAssertEqual(saves, 1, name)
            XCTAssertEqual(phone.steps.filter { $0 == "save seed" }.count, 1, name)
        }
    }

    /// The store or the events are held, which the service says with this error before it deletes anything.
    func testAFlowSavesNothingWhenTheWalletIsNotLetGo() async throws {
        for index in 0 ..< 2 {
            let phone = RecordingPhone()
            var writer = phone.writer()
            writer.waitLimit = .seconds(7)
            writer.stopOnchainWallet = { limit in
                XCTAssertEqual(limit, .seconds(7))
                throw OnchainTurnGate.TimedOut()
            }
            writer.replaceOnchainWallet = { _, limit in
                XCTAssertEqual(limit, .seconds(7))
                throw OnchainTurnGate.TimedOut()
            }
            await expectError(.refused, flows(writer)[index].1)
            XCTAssertEqual(phone.steps, [])
            try await flows(phone.writer())[index].1()
            XCTAssertEqual(phone.seed, "words")
        }
    }

    func testTheImportFromReactNativeWaitsAsLongAsItTakes() async throws {
        let phone = RecordingPhone()
        let turn = WalletIdentityTurn()
        var writer = phone.writer(turn: turn)
        writer.waitLimit = .milliseconds(20)
        let replace = writer.replaceOnchainWallet
        writer.replaceOnchainWallet = {
            XCTAssertNil($1)
            try await replace($0, $1)
        }
        let hold = Hold()
        let holder = Task { await turn.withTurn { await hold.wait() } }
        await hold.waitUntilReached()
        let importing = Task { [writer] in
            try await writer.restore(walletIndex: 0, mnemonic: "words", passphrase: nil, isImport: true) {}
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(phone.steps, [])
        hold.release()
        await holder.value
        try await importing.value
        XCTAssertEqual(phone.seed, "words")
    }

    func testAFirstOpenThatHangsGoesOnWithoutTheFlow() async throws {
        let phone = RecordingPhone()
        let hold = Hold()
        let ended = expectation(description: "the open went on to its end")
        var writer = phone.writer()
        writer.waitLimit = .milliseconds(50)
        writer.openOnchainWallet = { _ in
            await hold.wait()
            XCTAssertFalse(Task.isCancelled)
            ended.fulfill()
        }
        try await writer.create(walletIndex: 0, mnemonic: "words", passphrase: nil) {}
        XCTAssertEqual(phone.seed, "words")
        hold.release()
        await fulfillment(of: [ended], timeout: 5)
    }

    func testTheRefusalsAreInTheStringFiles() {
        XCTAssertEqual(WalletSeedError.walletExists.localizedDescription, t("onboarding__error_wallet_exists"))
        XCTAssertEqual(WalletSeedError.refused.localizedDescription, t("onboarding__error_wallet_locked"))
    }

    /// Create, restore, import (which is a restore here) and a wipe that start together.
    func testFlowsStartedTogetherRunOneAfterTheOther() async {
        for _ in 0 ..< 20 {
            let phone = RecordingPhone()
            phone.pause = { for _ in 0 ..< 5 {
                await Task.yield()
            } }
            let turn = WalletIdentityTurn()
            let writer = phone.writer(turn: turn)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await writer.create(walletIndex: 0, mnemonic: "create", passphrase: "create") {} }
                group.addTask { try? await writer.restore(walletIndex: 0, mnemonic: "restore", passphrase: nil, isImport: false) {} }
                group.addTask { try? await writer.restore(walletIndex: 0, mnemonic: "import", passphrase: "import", isImport: true) {} }
                group.addTask { try? await turn.withTurn { try phone.wipe() } }
            }
            // Each seed has its own passphrase, and a flow that was refused left no step
            if let seed = phone.seed {
                XCTAssertEqual(phone.passphrase, seed == "restore" ? nil : seed)
            }
            // The open of a created wallet comes after its turn
            var rest = phone.steps.filter { $0 != "open" }[...]
            while let first = rest.first {
                // A restore has a mark and no passphrase here, and the import the other way round
                let run = switch first {
                case "wipe": 1
                case "stop": 6
                default: 4
                }
                XCTAssertEqual(run == 1 ? "save seed" : rest.prefix(run).last, "save seed", "\(phone.steps)")
                rest = rest.dropFirst(run)
            }
        }
    }

    func testTheSavedNumbersAndAddressesOfAnEarlierWalletAreForgotten() {
        let defaults = MemoryDefaults()
        let shown = OnchainShownAddresses(defaults: defaults)
        defaults.set(5000, forKey: "totalOnchainSats")
        defaults.set("bc1qold", forKey: "onchainAddress")
        defaults.set("bitcoin:bc1qold", forKey: "bip21")
        defaults.set(7, forKey: "totalLightningSats")
        defaults.set(5007, forKey: "totalBalanceSats")
        NodeRemovalRecorder(defaults: defaults).keepSavedTotal(7)
        defaults.set("bc1qold", forKey: "spentReceiveAddress")
        shown.setLastShown("bc1qold")
        XCTAssertEqual(shown.tell(address: "bc1qtold", sats: 5, listed: []), 5)
        XCTAssertFalse(shown.shown().addresses.isEmpty)
        let deposits = SparkSentDeposits(defaults: defaults)
        deposits.record(txid: String(repeating: "ab", count: 32), amountSats: 30000)
        XCTAssertEqual(deposits.load().count, 1)

        SavedOnchainDisplay.clear(defaults: defaults)

        XCTAssertTrue(deposits.load().isEmpty)

        XCTAssertEqual(shown.shown().addresses, [])
        XCTAssertEqual(defaults.object(forKey: "totalOnchainSats") as? Int, 0)
        XCTAssertEqual(defaults.string(forKey: "bip21"), "")
        XCTAssertEqual(defaults.object(forKey: "totalLightningSats") as? Int, 0)
        XCTAssertEqual(defaults.object(forKey: "totalBalanceSats") as? Int, 0)
        XCTAssertNil(NodeRemovalRecorder(defaults: defaults).record)
        XCTAssertEqual(defaults.string(forKey: "spentReceiveAddress"), "")
    }

    private func expectError(_ expected: WalletSeedError, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("No error")
        } catch {
            XCTAssertEqual(error as? WalletSeedError, expected)
        }
    }
}
