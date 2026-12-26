@testable import Bitkit
import BitkitCore
import XCTest

/// Ports bitkit-android's `JadeRepoTest` to `JadeManager` (cases 1-8, 11-19 and 22-27; the USB-only
/// cases 9, 10 and 20 have no iOS counterpart, and case 21 becomes the background expiration case),
/// then covers what iOS adds: teardown ordering against core, the connect epoch, the in-progress
/// flags and the background budget. Core and the transport are fakes writing to one ordered log.
@MainActor
final class JadeManagerTests: XCTestCase {
    private nonisolated static let fastTiming = JadeManager.Timing(
        backgroundRelease: 0.05,
        expirationMargin: 0.01,
        reconnectBackoff: 0.02,
        reconnectAttempts: 4,
        connectPollInterval: 0.01,
        connectMaxWait: 2,
        dropRetryDelay: 0.01
    )

    private var log: JadeCallLog!
    private var service: FakeJadeService!
    private var transport: FakeJadeTransportControl!
    private var store: InMemoryJadeKnownDeviceStore!
    private var backgroundTasks: FakeBackgroundTasks!

    override func setUp() {
        super.setUp()
        log = JadeCallLog()
        service = FakeJadeService(log: log)
        transport = FakeJadeTransportControl(log: log)
        store = InMemoryJadeKnownDeviceStore()
        backgroundTasks = FakeBackgroundTasks()
    }

    override func tearDown() {
        backgroundTasks = nil
        store = nil
        transport = nil
        service = nil
        log = nil
        super.tearDown()
    }

    // MARK: - Scan and pair (Android cases 1-6)

    func testScanListsTheLastDevicesWhileASessionIsOpen() async throws {
        service.stubs.isConnected = true
        service.stubs.listed = [JadeFixtures.device()]
        let sut = makeManager()

        let devices = try await sut.scan()

        XCTAssertEqual(devices, [JadeFixtures.device()])
        XCTAssertFalse(log.contains("service.scan"))
        XCTAssertEqual(sut.nearbyDevices, [JadeFixtures.device()])
    }

    func testPairingUnlocksALockedJadeReadsItsAccountsAndStoresTheEntry() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        let sut = makeManager()
        _ = try await sut.scan()

        let connected = try await sut.connect(path: JadeFixtures.blePath)

        XCTAssertEqual(service.calls.unlockNetworks, [.regtest])
        XCTAssertEqual(service.calls.exportTypes, [JadeManager.allAccountTypes])
        XCTAssertEqual(store.saves.count, 1)
        let stored = try XCTUnwrap(store.saves.last?.first)
        XCTAssertEqual(store.saves.last?.count, 1)
        XCTAssertEqual(stored.id, JadeFixtures.deviceId)
        XCTAssertEqual(stored.vendor, .blockstream)
        XCTAssertEqual(stored.jadeDeviceId, JadeFixtures.efuseMac)
        XCTAssertEqual(stored.path, JadeFixtures.blePath)
        XCTAssertEqual(stored.name, JadeFixtures.advertisedName)
        XCTAssertEqual(stored.transportType, "bluetooth")
        XCTAssertEqual(stored.xpubs["nativeSegwit"], JadeFixtures.xpub)
        XCTAssertEqual(stored.model, "Jade")
        XCTAssertTrue(stored.walletId?.hasPrefix("jade:") == true, "walletId=\(stored.walletId ?? "nil")")
        XCTAssertEqual(connected.id, stored.id)
        XCTAssertEqual(connected.walletId, stored.walletId)
        XCTAssertFalse(connected.isLocked)
        XCTAssertEqual(sut.connected, connected)
        XCTAssertEqual(sut.knownDevices, [stored])
        XCTAssertTrue(sut.nearbyDevices.isEmpty)
        XCTAssertFalse(sut.isConnecting)
        XCTAssertFalse(sut.isUnlocking)
    }

    func testPairingRefusesAJadeThatHasNoWalletYet() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.uninit))
        let sut = makeManager()
        _ = try await sut.scan()

        do {
            try await sut.connect(path: JadeFixtures.blePath)
            XCTFail("an uninitialised Jade must be refused")
        } catch {
            XCTAssertEqual(error.underlyingJadeError, .DeviceUninitialized)
        }

        XCTAssertTrue(log.contains("transport.disconnect:\(JadeFixtures.blePath)"))
        XCTAssertTrue(log.contains("service.disconnect"))
        XCTAssertTrue(service.calls.unlockNetworks.isEmpty)
        XCTAssertNil(sut.connected)
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testAFailedAccountExportClosesTheLinkAndTheCoreSession() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in throw JadeError.IoError(errorDetails: "export failed") }
        let sut = makeManager()
        _ = try await sut.scan()

        do {
            try await sut.connect(path: JadeFixtures.blePath)
            XCTFail("the connect must fail with the export")
        } catch {}

        XCTAssertTrue(log.contains("transport.disconnect:\(JadeFixtures.blePath)"))
        XCTAssertTrue(log.contains("service.disconnect"))
        XCTAssertNil(sut.connected)
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testTheAccountsAreReadAgainWithoutTaprootOnOldFirmware() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { types in
            if types.contains(.taproot) {
                throw Bitkit.AppError(error: JadeError.UnsupportedFirmware(installed: "1.0.30", required: "1.0.34"))
            }
            return JadeFixtures.accountExport()
        }
        let sut = makeManager()
        _ = try await sut.scan()

        try await sut.connect(path: JadeFixtures.blePath)

        XCTAssertEqual(service.calls.exportTypes, [JadeManager.allAccountTypes, [.legacy, .wrappedSegwit, .nativeSegwit]])
        XCTAssertNotNil(sut.connected)
    }

    func testAJadeReachedUnderANewPathRefreshesItsStoredEntry() async throws {
        store.devices = [JadeFixtures.knownEntry(path: JadeFixtures.stalePath)]
        service.stubs.scanned = [JadeFixtures.device(path: JadeFixtures.readvertisedPath)]
        let sut = makeManager()
        _ = try await sut.scan()

        try await sut.connect(path: JadeFixtures.readvertisedPath)

        let saved = try XCTUnwrap(store.saves.last)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.id, JadeFixtures.deviceId)
        XCTAssertEqual(saved.first?.path, JadeFixtures.readvertisedPath)
        XCTAssertEqual(saved.first?.walletId, JadeFixtures.walletId)
    }

    /// The move of tags kept under the older all-accounts id runs on its wallet's queue, which a removal of
    /// that wallet waits on, never as a task of its own.
    func testAWiredConnectQueuesTheKeptTagMoveOnItsWallet() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let moves = SnapshotPersistQueue()
        var release: CheckedContinuation<Void, Never>?
        moves.enqueue(walletId: JadeFixtures.walletId) {
            await withCheckedContinuation { release = $0 }
        }
        let sut = makeManager(keptTagMoves: moves)

        try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
        let xpubs = try XCTUnwrap(store.saves.last?.first?.xpubs)
        let legacyWalletId = try HwWalletId.derive(xpubs: xpubs, vendor: .blockstream)
        store.taggedIds = [legacyWalletId]
        let gateStarted = await waitUntil { release != nil }
        XCTAssertTrue(gateStarted)
        XCTAssertTrue(store.tagMoves.isEmpty, "the move waits behind the wallet's earlier queued work")
        release?.resume()
        await moves.drain(walletId: JadeFixtures.walletId)

        XCTAssertEqual(store.tagMoves, ["\(legacyWalletId)->\(JadeFixtures.walletId)"])
    }

    /// A Jade an older version paired under its all-accounts id gets its native segwit id when re-paired; a
    /// payment it sent under the older id moves along, or it would never be reconciled.
    func testAWiredConnectMovesAPendingPaymentOffTheOlderId() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let moves = SnapshotPersistQueue()
        var release: CheckedContinuation<Void, Never>?
        moves.enqueue(walletId: JadeFixtures.walletId) {
            await withCheckedContinuation { release = $0 }
        }
        let sut = makeManager(keptTagMoves: moves)

        try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
        let xpubs = try XCTUnwrap(store.saves.last?.first?.xpubs)
        let legacyWalletId = try HwWalletId.derive(xpubs: xpubs, vendor: .blockstream)
        store.paymentIds = [legacyWalletId, "trezor:other"]
        let gateStarted = await waitUntil { release != nil }
        XCTAssertTrue(gateStarted)
        release?.resume()
        await moves.drain(walletId: JadeFixtures.walletId)

        XCTAssertEqual(store.paymentMoves, ["\(legacyWalletId)->\(JadeFixtures.walletId)"])
    }

    func testAWiredConnectLeavesThePaymentsOfAnOlderIdAnotherPairingStillHolds() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let moves = SnapshotPersistQueue()
        let sut = makeManager(keptTagMoves: moves)
        try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
        await moves.drain(walletId: JadeFixtures.walletId)
        let saved = try XCTUnwrap(store.saves.last)
        let savedXpubs = try XCTUnwrap(saved.first?.xpubs)
        let legacyWalletId = try HwWalletId.derive(xpubs: savedXpubs, vendor: .blockstream)
        // Another Jade whose stored id is this one's older id.
        let holder = HwKnownDevice(
            id: "jade:other",
            name: "Jade OTHER",
            path: "ble:other",
            transportType: "bluetooth",
            model: "Jade",
            lastConnectedAt: Date(timeIntervalSince1970: 0),
            xpubs: ["nativeSegwit": "zOther"],
            walletId: legacyWalletId,
            vendor: .blockstream,
            jadeDeviceId: "other"
        )
        store.devices = saved + [holder]
        store.paymentIds = [legacyWalletId]
        store.taggedIds = [legacyWalletId]
        store.pendingNames = [legacyWalletId: "Other Jade"]

        try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
        await moves.drain(walletId: JadeFixtures.walletId)

        XCTAssertEqual(store.paymentMoves, [])
        XCTAssertEqual(store.tagMoves, [])
        XCTAssertNil(store.saves.last?.first { $0.id == JadeFixtures.deviceId }?.customLabel, "the other pairing keeps its name")
    }

    /// A Jade added by QR code and removed without its data could not name the older all-accounts id; the next
    /// wired connect drops what was kept there instead of bringing it back.
    func testAWiredConnectOfAWalletRemovedWithoutItsDataDropsWhatWasKeptUnderTheOlderId() async throws {
        // Nothing stored any more: the removal forgot every entry of this wallet.
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in
            JadeAccountExport(masterFingerprint: "deadbeef", accountIndex: 0, accounts: [
                JadeAccount(variant: .wpkh, xpub: JadeFixtures.xpub, derivationPath: "m/84'/1'/0'"),
                JadeAccount(variant: .tr, xpub: "tpubTr", derivationPath: "m/86'/1'/0'"),
            ])
        }
        let fundingWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub], vendor: .blockstream)
        let legacyWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub, "taproot": "tpubTr"], vendor: .blockstream)
        // The older id still has a name kept under it, so on its own pairing would pick that id and adopt it.
        store.pendingNames = [legacyWalletId: "Old Jade"]
        store.taggedIds = [legacyWalletId]
        store.droppedIds = [fundingWalletId]
        let moves = SnapshotPersistQueue()
        let sut = makeManager(keptTagMoves: moves)

        try await sut.connect(path: JadeFixtures.blePath)
        await moves.drain(walletId: fundingWalletId)

        let saved = try XCTUnwrap(store.saves.last?.first)
        XCTAssertEqual(saved.walletId, fundingWalletId)
        XCTAssertNil(saved.customLabel)
        XCTAssertNil(store.pendingNames[legacyWalletId])
        XCTAssertTrue(store.tagMoves.isEmpty)
        XCTAssertEqual(store.deletedTagIds, [legacyWalletId])
        XCTAssertTrue(store.droppedIds.isEmpty, "done, so a later choice to keep the tags is honoured")
    }

    func testAWiredConnectKeepsTheDroppedMarkWhileTheOlderTagsCannotBeDeleted() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in
            JadeAccountExport(masterFingerprint: "deadbeef", accountIndex: 0, accounts: [
                JadeAccount(variant: .wpkh, xpub: JadeFixtures.xpub, derivationPath: "m/84'/1'/0'"),
                JadeAccount(variant: .tr, xpub: "tpubTr", derivationPath: "m/86'/1'/0'"),
            ])
        }
        let fundingWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub], vendor: .blockstream)
        let legacyWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub, "taproot": "tpubTr"], vendor: .blockstream)
        store.taggedIds = [legacyWalletId]
        store.droppedIds = [fundingWalletId]
        store.failingTagDeletes = 3
        let moves = SnapshotPersistQueue()
        let sut = makeManager(timing: Self.fastTiming, keptTagMoves: moves)

        try await sut.connect(path: JadeFixtures.blePath)
        await moves.drain(walletId: fundingWalletId)

        XCTAssertEqual(store.deletedTagIds, [legacyWalletId, legacyWalletId, legacyWalletId])
        XCTAssertEqual(store.droppedIds, [fundingWalletId], "kept, so the next wired connect tries again")
    }

    func testAWiredConnectWithoutTaprootKeepsTheDroppedMarkAfterDroppingWhatItReaches() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in
            JadeAccountExport(masterFingerprint: "deadbeef", accountIndex: 0, accounts: [
                JadeAccount(variant: .wpkh, xpub: JadeFixtures.xpub, derivationPath: "m/84'/1'/0'"),
                JadeAccount(variant: .shWpkh, xpub: "upubSh", derivationPath: "m/49'/1'/0'"),
            ])
        }
        let fundingWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub], vendor: .blockstream)
        let legacyWalletId = try HwWalletId.derive(
            xpubs: ["nativeSegwit": JadeFixtures.xpub, AddressScriptType.nestedSegwit.stringValue: "upubSh"],
            vendor: .blockstream
        )
        store.taggedIds = [legacyWalletId]
        store.droppedIds = [fundingWalletId]
        let moves = SnapshotPersistQueue()
        let sut = makeManager(keptTagMoves: moves)

        try await sut.connect(path: JadeFixtures.blePath)
        await moves.drain(walletId: fundingWalletId)

        XCTAssertEqual(store.deletedTagIds, [legacyWalletId])
        XCTAssertEqual(store.droppedIds, [fundingWalletId], "kept until a connect can rebuild the taproot id")
    }

    func testAWiredConnectKeepsTheDroppedMarkWhenTheTagsCannotBeRead() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in
            JadeAccountExport(masterFingerprint: "deadbeef", accountIndex: 0, accounts: [
                JadeAccount(variant: .wpkh, xpub: JadeFixtures.xpub, derivationPath: "m/84'/1'/0'"),
                JadeAccount(variant: .tr, xpub: "tpubTr", derivationPath: "m/86'/1'/0'"),
            ])
        }
        let fundingWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub], vendor: .blockstream)
        store.droppedIds = [fundingWalletId]
        store.failsTagReads = true
        let moves = SnapshotPersistQueue()
        let sut = makeManager(keptTagMoves: moves)

        try await sut.connect(path: JadeFixtures.blePath)
        await moves.drain(walletId: fundingWalletId)

        XCTAssertTrue(store.deletedTagIds.isEmpty)
        XCTAssertEqual(store.droppedIds, [fundingWalletId])
    }

    func testAWiredConnectClearsTheDroppedMarkOnceARetriedDeleteSucceeds() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in
            JadeAccountExport(masterFingerprint: "deadbeef", accountIndex: 0, accounts: [
                JadeAccount(variant: .wpkh, xpub: JadeFixtures.xpub, derivationPath: "m/84'/1'/0'"),
                JadeAccount(variant: .tr, xpub: "tpubTr", derivationPath: "m/86'/1'/0'"),
            ])
        }
        let fundingWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub], vendor: .blockstream)
        let legacyWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub, "taproot": "tpubTr"], vendor: .blockstream)
        store.taggedIds = [legacyWalletId]
        store.droppedIds = [fundingWalletId]
        store.failingTagDeletes = 1
        let moves = SnapshotPersistQueue()
        let sut = makeManager(timing: Self.fastTiming, keptTagMoves: moves)

        try await sut.connect(path: JadeFixtures.blePath)
        await moves.drain(walletId: fundingWalletId)

        XCTAssertEqual(store.deletedTagIds, [legacyWalletId, legacyWalletId])
        XCTAssertTrue(store.droppedIds.isEmpty)
    }

    // MARK: - QR mode

    func testQrExportSharingAKeyWithAPairedJadeJoinsItsWallet() throws {
        // A Bluetooth connect reads every account; the QR export carries one of them.
        var paired = JadeFixtures.knownEntry()
        paired.xpubs["taproot"] = "tpubTr"
        store.devices = [paired]
        let sut = makeManager()

        let added = try sut.addQrDevice(export: JadeFixtures.accountExport())

        XCTAssertEqual(added.id, "jade:qr:deadbeef")
        XCTAssertTrue(added.isQr)
        XCTAssertEqual(added.masterFingerprint, "deadbeef")
        XCTAssertEqual(added.walletId, JadeFixtures.walletId)
        XCTAssertEqual(store.devices.count, 2)
    }

    func testQrExportMovingAPairedJadesKeysToOtherAddressTypesIsRefused() {
        var paired = JadeFixtures.knownEntry()
        paired.xpubs["taproot"] = "tpubTr"
        store.devices = [paired]
        let export = JadeAccountExport(
            masterFingerprint: "deadbeef",
            accountIndex: 0,
            accounts: [
                JadeAccount(variant: .wpkh, xpub: "tpubTr", derivationPath: "m/84'/1'/0'"),
                JadeAccount(variant: .tr, xpub: JadeFixtures.xpub, derivationPath: "m/86'/1'/0'"),
            ]
        )
        let sut = makeManager()

        XCTAssertThrowsError(try sut.addQrDevice(export: export))
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testQrExportPairingAJadesAccountWithAnotherKeyIsRefused() {
        var paired = JadeFixtures.knownEntry()
        paired.xpubs["taproot"] = "tpubTr"
        store.devices = [paired]
        let export = JadeAccountExport(
            masterFingerprint: "deadbeef",
            accountIndex: 0,
            accounts: [
                JadeAccount(variant: .wpkh, xpub: JadeFixtures.xpub, derivationPath: "m/84'/1'/0'"),
                JadeAccount(variant: .tr, xpub: "tpubOther", derivationPath: "m/86'/1'/0'"),
            ]
        )
        let sut = makeManager()

        XCTAssertThrowsError(try sut.addQrDevice(export: export))
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testASecondQrExportOfTheSameKeyFromAnotherSeedIsRefused() throws {
        let sut = makeManager()
        try sut.addQrDevice(export: JadeFixtures.accountExport())
        let base = JadeFixtures.accountExport()
        let other = JadeAccountExport(masterFingerprint: "0badf00d", accountIndex: 0, accounts: base.accounts)

        XCTAssertThrowsError(try sut.addQrDevice(export: other))
        XCTAssertEqual(store.devices.map(\.masterFingerprint), ["deadbeef"])
    }

    func testAQrExportOfAWalletRemovedWithoutItsDataKeepsItsNativeSegwitId() throws {
        let accounts = [
            JadeAccount(variant: .wpkh, xpub: JadeFixtures.xpub, derivationPath: "m/84'/1'/0'"),
            JadeAccount(variant: .tr, xpub: "tpubTr", derivationPath: "m/86'/1'/0'"),
        ]
        let fundingWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub], vendor: .blockstream)
        let legacyWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": JadeFixtures.xpub, "taproot": "tpubTr"], vendor: .blockstream)
        store.pendingNames = [legacyWalletId: "Old Jade"]
        store.droppedIds = [fundingWalletId]
        let sut = makeManager()

        let added = try sut.addQrDevice(export: JadeAccountExport(masterFingerprint: "deadbeef", accountIndex: 0, accounts: accounts))

        XCTAssertEqual(added.walletId, fundingWalletId)
        XCTAssertNil(added.customLabel)
    }

    func testQrExportWithoutANativeSegwitAccountIsRefused() {
        let export = JadeAccountExport(
            masterFingerprint: "deadbeef",
            accountIndex: 0,
            accounts: [JadeAccount(variant: .tr, xpub: "tpubTr", derivationPath: "m/86'/1'/0'")]
        )
        let sut = makeManager()

        XCTAssertThrowsError(try sut.addQrDevice(export: export))
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testQrExportOfAnotherNetworkIsRefused() {
        let sut = makeManager()

        XCTAssertThrowsError(try sut.addQrDevice(export: JadeFixtures.accountExport(xpub: "xpubNS")))
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testQrExportOfAnAccountOtherThanTheFirstIsRefused() {
        let base = JadeFixtures.accountExport()
        let export = JadeAccountExport(masterFingerprint: base.masterFingerprint, accountIndex: 1, accounts: base.accounts)
        let sut = makeManager()

        XCTAssertThrowsError(try sut.addQrDevice(export: export))
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testAQrWalletIsNeverDialled() async throws {
        try makeManager().addQrDevice(export: JadeFixtures.accountExport())
        let sut = makeManager()

        do {
            try await sut.connectKnownDevice(deviceId: "jade:qr:deadbeef")
            XCTFail("A QR wallet has no link to connect over")
        } catch {}

        XCTAssertFalse(log.entries.contains { $0.hasPrefix("service.connect") })
    }

    // MARK: - Known device reconnects (Android cases 7, 8 and 11-18)

    func testReconnectingAKnownJadeRejectsADifferentDevice() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.ready, efuseMac: "other"))
        let sut = makeManager()

        do {
            try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
            XCTFail("a different Jade must be rejected")
        } catch {}

        XCTAssertGreaterThanOrEqual(log.count("service.disconnect"), 1)
        XCTAssertTrue(service.calls.exportTypes.isEmpty)
        XCTAssertNil(sut.connected)
    }

    func testReconnectingAKnownJadeRejectsADeviceReportingNoEfuseMac() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.ready, efuseMac: nil))
        let sut = makeManager()

        do {
            try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
            XCTFail("a Jade that cannot prove its identity must be rejected")
        } catch {}

        XCTAssertGreaterThanOrEqual(log.count("service.disconnect"), 1)
        XCTAssertTrue(service.calls.exportTypes.isEmpty)
        XCTAssertNil(sut.connected)
    }

    func testAWrongJadeIsRejectedBeforeThePinPrompt() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked, efuseMac: "other"))
        let sut = makeManager()

        do {
            try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
            XCTFail("a different Jade must be rejected")
        } catch {}

        XCTAssertTrue(service.calls.unlockNetworks.isEmpty)
        XCTAssertFalse(sut.isUnlocking)
    }

    func testReconnectingAJadeRestoredWithAnotherSeedAddsNoWallet() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in JadeFixtures.accountExport(xpub: "zpubOtherSeed") }
        let sut = makeManager()

        do {
            try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
            XCTFail("a wallet the Jade was never paired with must be rejected")
        } catch {
            XCTAssertTrue(error is HwWalletMismatchError, "error=\(error)")
        }

        XCTAssertTrue(store.saves.isEmpty)
        XCTAssertEqual(store.devices.map(\.walletId), [JadeFixtures.walletId])
        XCTAssertGreaterThanOrEqual(log.count("service.disconnect"), 1)
        XCTAssertNil(sut.connected)
    }

    func testReconnectingAJadeHoldingAnotherPairedWalletLandsOnThatWallet() async throws {
        var otherWallet = JadeFixtures.knownEntry()
        otherWallet.xpubs = ["nativeSegwit": "zpubOtherSeed"]
        otherWallet.walletId = "jade:other-wallet"
        store.devices = [JadeFixtures.knownEntry(), otherWallet]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in JadeFixtures.accountExport(xpub: "zpubOtherSeed") }
        let sut = makeManager()

        let connected = try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)

        XCTAssertEqual(connected.walletId, "jade:other-wallet")
        XCTAssertEqual(Set(store.devices.map(\.walletId)), [JadeFixtures.walletId, "jade:other-wallet"])
    }

    func testPairingAJadeRestoredWithAnotherSeedAddsItsWallet() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.exportHandler = { _ in JadeFixtures.accountExport(xpub: "zpubOtherSeed") }
        let sut = makeManager()
        _ = try await sut.scan()

        let connected = try await sut.connect(path: JadeFixtures.blePath)

        XCTAssertNotEqual(connected.walletId, JadeFixtures.walletId)
        XCTAssertEqual(store.devices.count, 2)
    }

    func testCancellingAPendingConnectionClosesTheLinkThenCancelsThenDisconnects() async {
        store.devices = [JadeFixtures.knownEntry()]
        let sut = makeManager()

        await sut.cancelPendingConnection(deviceId: JadeFixtures.deviceId)

        XCTAssertTrue(log.contains("transport.disconnect:\(JadeFixtures.blePath)"))
        XCTAssertEqual(log.entries.filter { $0 == "service.cancel" || $0 == "service.disconnect" }, ["service.cancel", "service.disconnect"])
        XCTAssertNil(sut.connected)
    }

    /// Android closes the link before core. Here both start together, which keeps that guarantee: the
    /// link is released without waiting for core, so a request stuck on the link lets go of core.
    func testClosingAStaleSessionReleasesTheLinkWithoutWaitingForCore() async throws {
        let sut = try await connectedManager()
        let coreGate = service.gate(.disconnect)

        let teardown = Task { _ = await sut.disconnectStaleSession(deviceId: JadeFixtures.deviceId) }
        let linkReleased = await waitUntil { self.log.contains("transport.disconnect.done:\(JadeFixtures.blePath)") }

        XCTAssertTrue(linkReleased, "the link closes while core is still busy")
        XCTAssertFalse(log.contains("service.disconnect.done"))
        XCTAssertNil(sut.connected)
        coreGate.open()
        await teardown.value
        XCTAssertTrue(log.contains("service.disconnect.done"))
    }

    func testATeardownEndsWhenCoreDoesNotReturn() async throws {
        let sut = try await connectedManager()
        sut.coreDisconnectLimit = .milliseconds(100)
        let coreGate = service.gate(.disconnect)
        var ended = false

        Task {
            await sut.disconnectStaleSession(deviceId: JadeFixtures.deviceId)
            ended = true
        }
        let finished = await waitUntil(timeout: 5) { ended }

        XCTAssertTrue(finished, "the teardown waits for bitkit-core without a limit")
        XCTAssertFalse(log.contains("service.disconnect.done"))
        XCTAssertTrue(log.contains("transport.disconnect.done:\(JadeFixtures.blePath)"))
        XCTAssertNil(sut.connected)
        coreGate.open()
    }

    func testAConnectWhoseOwnTeardownHangsInCoreFailsWithTheReconnectError() async throws {
        let sut = try await connectedManager()
        sut.coreDisconnectLimit = .milliseconds(100)
        let coreGate = service.gate(.disconnect)
        var failure: Error?
        var ended = false

        Task {
            do {
                try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId, forceSession: true)
            } catch {
                failure = error
            }
            ended = true
        }
        let finished = await waitUntil(timeout: 5) { ended }

        XCTAssertTrue(finished, "the connect waits for bitkit-core without a limit")
        XCTAssertEqual((failure as? Bitkit.AppError)?.message, "Reconnect Hardware Device", "\(String(describing: failure))")
        XCTAssertEqual(log.entries.filter { $0.hasPrefix("service.connect:") }.count, 1, "no connect began beside the disconnect")
        XCTAssertEqual(log.entries.filter { $0 == "service.disconnect" }.count, 1, "the failed attempt asks for no second disconnect")
        coreGate.open()
    }

    func testWhatIsQueuedBehindADisconnectNoticeGoesOnWhenCoreDoesNotTakeIt() async throws {
        let sut = try await connectedManager()
        sut.coreDisconnectLimit = .milliseconds(100)
        let noticeGate = service.gate(.notifyDisconnected)
        var ended = false

        sut.handleExternalDisconnect(path: JadeFixtures.blePath)
        Task {
            await sut.disconnect()
            ended = true
        }
        let finished = await waitUntil(timeout: 5) { ended }

        XCTAssertTrue(finished, "the teardown chain waits for bitkit-core without a limit")
        XCTAssertFalse(log.contains("service.notifyDisconnected.done"))
        noticeGate.open()
    }

    func testATeardownReachesCoreWithoutWaitingForTheLinkToClose() async throws {
        let sut = try await connectedManager()
        let linkGate = transport.gateDisconnects()

        let teardown = Task { _ = await sut.disconnectStaleSession(deviceId: JadeFixtures.deviceId) }
        let coreReached = await waitUntil { self.log.contains("service.disconnect.done") }

        XCTAssertTrue(coreReached, "core hears of the teardown while the link is still closing")
        XCTAssertFalse(log.contains("transport.disconnect.done:\(JadeFixtures.blePath)"))
        linkGate.open()
        await teardown.value
    }

    func testAKnownJadeIsRecognisedByNameAfterItsPathChanged() async throws {
        let readvertised = JadeFixtures.device(path: JadeFixtures.readvertisedPath)
        store.devices = [JadeFixtures.knownEntry(path: JadeFixtures.stalePath)]
        service.stubs.scanned = [readvertised]
        let sut = makeManager()

        let connected = try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)

        XCTAssertEqual(connected.path, JadeFixtures.readvertisedPath)
        XCTAssertEqual(service.calls.connectPaths, [JadeFixtures.readvertisedPath])
        let found = try await sut.scan()
        XCTAssertEqual(found, [readvertised])
        XCTAssertTrue(sut.nearbyDevices.isEmpty, "a paired Jade is not offered as new")
    }

    func testPairingDialsThePathAReadvertisedJadeIsScannedUnder() async throws {
        store.devices = [JadeFixtures.knownEntry(path: JadeFixtures.stalePath)]
        service.stubs.scanned = [JadeFixtures.device(path: JadeFixtures.readvertisedPath)]
        let sut = makeManager()

        let connected = try await sut.connect(path: JadeFixtures.stalePath)

        XCTAssertEqual(connected.path, JadeFixtures.readvertisedPath)
        XCTAssertEqual(service.calls.connectPaths, [JadeFixtures.readvertisedPath])
    }

    func testPairingKeepsTheRequestedPathWhenNoScannedJadeAdvertisesAsIt() async throws {
        store.devices = [JadeFixtures.knownEntry(path: JadeFixtures.stalePath)]
        service.stubs.scanned = [JadeFixtures.device(path: JadeFixtures.readvertisedPath, name: "Jade AAAAAA")]
        let sut = makeManager()

        try await sut.connect(path: JadeFixtures.stalePath)

        XCTAssertEqual(service.calls.connectPaths, [JadeFixtures.stalePath])
    }

    func testARebootedJadeIsStillKnownUnderItsNewPath() {
        store.devices = [JadeFixtures.knownEntry(path: JadeFixtures.stalePath)]
        let sut = makeManager()

        XCTAssertTrue(sut.hasKnownDevice(deviceId: JadeFixtures.readvertisedPath, advertisedName: JadeFixtures.advertisedName))
        XCTAssertFalse(sut.hasKnownDevice(deviceId: JadeFixtures.readvertisedPath))
        XCTAssertFalse(sut.hasKnownDevice(deviceId: JadeFixtures.readvertisedPath, advertisedName: "Jade AAAAAA"))
    }

    func testSilentAutoReconnectNeverAsksForThePin() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        let sut = makeManager()

        let connected = try await sut.autoReconnect()

        XCTAssertTrue(connected.isLocked)
        XCTAssertEqual(connected.walletId, JadeFixtures.walletId)
        XCTAssertTrue(service.calls.unlockNetworks.isEmpty)
        XCTAssertTrue(service.calls.exportTypes.isEmpty)
        XCTAssertFalse(sut.isAutoReconnecting)
        XCTAssertFalse(sut.isConnecting)
    }

    func testEnsureConnectedUnlocksALockedSessionWithoutReconnecting() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        let sut = makeManager()
        try await sut.autoReconnect()
        service.stubs.isConnected = true

        try await sut.ensureConnected(deviceId: JadeFixtures.deviceId)

        XCTAssertEqual(sut.connected?.isLocked, false)
        XCTAssertEqual(service.calls.unlockNetworks, [.regtest])
        XCTAssertEqual(service.calls.exportTypes, [JadeManager.allAccountTypes], "the unlocked wallet is checked")
        XCTAssertEqual(service.calls.connectPaths.count, 1, "the live session is reused")
    }

    func testUnlockingASessionThatReconnectedLockedRefusesAJadeRestoredWithAnotherSeed() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        service.stubs.exportHandler = { _ in JadeFixtures.accountExport(xpub: "zpubOtherSeed") }
        let sut = makeManager()
        try await sut.autoReconnect()
        service.stubs.isConnected = true

        do {
            try await sut.ensureConnected(deviceId: JadeFixtures.deviceId)
            XCTFail("an unlocked Jade no longer holding the session's wallet must be refused")
        } catch {
            XCTAssertTrue(error is HwWalletMismatchError, "error=\(error)")
        }

        XCTAssertNil(sut.connected)
        XCTAssertGreaterThanOrEqual(log.count("service.disconnect"), 1)
        XCTAssertEqual(store.devices.map(\.walletId), [JadeFixtures.walletId])
    }

    func testUnlockingASessionThatReconnectedLockedLandsOnAnotherPairedWallet() async throws {
        var otherWallet = JadeFixtures.knownEntry(lastConnectedAt: Date(timeIntervalSince1970: -1))
        otherWallet.xpubs = ["nativeSegwit": "zpubOtherSeed"]
        otherWallet.walletId = "jade:other-wallet"
        store.devices = [JadeFixtures.knownEntry(), otherWallet]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        service.stubs.exportHandler = { _ in JadeFixtures.accountExport(xpub: "zpubOtherSeed") }
        let sut = makeManager()
        try await sut.autoReconnect()
        XCTAssertEqual(sut.connected?.walletId, JadeFixtures.walletId)
        service.stubs.isConnected = true

        try await sut.ensureConnected(deviceId: JadeFixtures.deviceId)

        XCTAssertEqual(sut.connected?.walletId, "jade:other-wallet", "the session holds the paired wallet the Jade opened")
        XCTAssertEqual(sut.connected?.isLocked, false)
        XCTAssertEqual(log.count("service.disconnect"), 0)
        XCTAssertEqual(Set(store.devices.map(\.walletId)), [JadeFixtures.walletId, "jade:other-wallet"])
    }

    func testAJadeThatLockedAndReopenedAnotherPairedWalletIsNotAskedToVerify() async throws {
        let sut = try await connectedManager()
        var otherWallet = JadeFixtures.knownEntry()
        otherWallet.xpubs = ["nativeSegwit": "zpubOtherSeed"]
        otherWallet.walletId = "jade:other-wallet"
        store.devices.append(otherWallet)
        service.stubs.isConnected = true
        service.stubs.verifyErrors = [JadeError.DeviceLocked]
        service.stubs.exportHandler = { _ in JadeFixtures.accountExport(xpub: "zpubOtherSeed") }

        do {
            try await sut.verifyAddress(addressType: .nativeSegwit, derivationPath: "m/84'/1'/0'/0/0", expectedAddress: "bcrt1q")
            XCTFail("a Jade reopened on another paired wallet must not verify the address of the one it left")
        } catch {
            XCTAssertTrue(error is HwWalletMismatchError, "error=\(error)")
        }

        XCTAssertEqual(service.calls.verifications.count, 1)
        XCTAssertEqual(sut.connected?.walletId, "jade:other-wallet")
    }

    func testAJadeThatLockedAndReopenedAnotherSeedIsNotAskedToVerify() async throws {
        let sut = try await connectedManager()
        service.stubs.isConnected = true
        service.stubs.verifyErrors = [JadeError.DeviceLocked]
        service.stubs.exportHandler = { _ in JadeFixtures.accountExport(xpub: "zpubOtherSeed") }

        do {
            try await sut.verifyAddress(addressType: .nativeSegwit, derivationPath: "m/84'/1'/0'/0/0", expectedAddress: "bcrt1q")
            XCTFail("a Jade reopened on another seed must not be asked to verify")
        } catch {
            XCTAssertTrue(error is HwWalletMismatchError, "error=\(error)")
        }

        XCTAssertEqual(service.calls.verifications.count, 1)
        XCTAssertNil(sut.connected)
    }

    // MARK: - Background (Android cases 19 and 22, case 21 replaced)

    func testABluetoothLinkIsReleasedAfterTheAppStaysInTheBackground() async throws {
        let sut = try await connectedManager(timing: JadeManager.Timing(backgroundRelease: 0.1, expirationMargin: 0.01))

        sut.onAppBackgrounded()
        XCTAssertEqual(backgroundTasks.begun.count, 1)
        sut.onAppBecameActive()
        XCTAssertEqual(backgroundTasks.ended, backgroundTasks.begun)
        try await Task.sleep(for: .seconds(0.3))
        XCTAssertEqual(log.count("service.disconnect"), 0)
        XCTAssertNotNil(sut.connected)

        sut.onAppBackgrounded()
        let released = await waitUntil { self.backgroundTasks.ended.count == 2 }

        XCTAssertTrue(released)
        XCTAssertEqual(backgroundTasks.ended, backgroundTasks.begun)
        XCTAssertEqual(log.count("service.disconnect"), 1)
        XCTAssertTrue(log.contains("transport.disconnect:\(JadeFixtures.blePath)"))
        XCTAssertNil(sut.connected)
    }

    func testRunningOutOfBackgroundTimeReleasesTheLinkImmediately() async throws {
        let sut = try await connectedManager(timing: JadeManager.Timing(backgroundRelease: 60))
        sut.onAppBackgrounded()

        backgroundTasks.expire()

        XCTAssertEqual(log.count("transport.releaseAll"), 1)
        XCTAssertNil(sut.connected)
        XCTAssertFalse(sut.isSessionActive)
        XCTAssertEqual(backgroundTasks.ended, backgroundTasks.begun)
        let coreClosed = await waitUntil { self.log.contains("service.disconnect.done") }
        XCTAssertTrue(coreClosed)
    }

    func testWithoutBackgroundTimeTheLinkIsReleasedAtOnce() async throws {
        let sut = try await connectedManager(timing: JadeManager.Timing(backgroundRelease: 60))
        backgroundTasks.grantsTasks = false

        sut.onAppBackgrounded()
        let released = await waitUntil { self.log.contains("service.disconnect.done") }

        XCTAssertTrue(released)
        XCTAssertNil(sut.connected)
        XCTAssertTrue(backgroundTasks.ended.isEmpty, "an invalid task is never ended")
    }

    func testAutoReconnectRunsAgainAfterABackgroundRelease() async throws {
        let sut = try await connectedManager(timing: Self.fastTiming)
        sut.onAppBackgrounded()
        let released = await waitUntil { self.backgroundTasks.ended.count == 1 }
        XCTAssertTrue(released)
        XCTAssertNil(sut.connected)

        sut.onAppBecameActive()
        sut.startAutoReconnect()
        let reconnected = await waitUntil { sut.connected != nil }

        XCTAssertTrue(reconnected)
        XCTAssertEqual(service.calls.connectPaths.count, 2)
        XCTAssertEqual(sut.connected?.id, JadeFixtures.deviceId)
    }

    func testAPendingReconnectIsCancelledOnBackground() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let sut = makeManager(timing: JadeManager.Timing(backgroundRelease: 0.05, expirationMargin: 0, reconnectBackoff: 0.1))
        sut.startAutoReconnect()
        XCTAssertTrue(sut.isSessionActive)

        sut.onAppBackgrounded()

        XCTAssertFalse(sut.isSessionActive)
        XCTAssertEqual(backgroundTasks.begun.count, 1, "a pending reconnect may already have dialled, so a release is still scheduled")
        let released = await waitUntil { self.backgroundTasks.ended.count == 1 }
        XCTAssertTrue(released)
        try await Task.sleep(for: .seconds(0.3))
        XCTAssertTrue(service.calls.connectPaths.isEmpty)
        XCTAssertFalse(log.contains("service.scan"))
    }

    func testForegroundReconnectReadsTheSavedJadeBeforeTheEntriesAreLoaded() async {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        let sut = makeManager(timing: Self.fastTiming)
        XCTAssertTrue(sut.knownDevices.isEmpty)

        sut.startAutoReconnect()
        XCTAssertTrue(sut.isSessionActive)
        let reconnected = await waitUntil { sut.connected != nil }

        XCTAssertTrue(reconnected)
        XCTAssertEqual(sut.connected?.id, JadeFixtures.deviceId)
        XCTAssertTrue(service.calls.unlockNetworks.isEmpty)
    }

    // MARK: - External disconnects (Android cases 23 and 24)

    func testAnExternalDisconnectClearsTheSessionAndTellsCore() async throws {
        let sut = try await connectedManager()

        transport.externalDisconnectSubject.send(JadeFixtures.blePath)
        let notified = await waitUntil { self.service.calls.notifiedPaths == [JadeFixtures.blePath] }

        XCTAssertTrue(notified)
        XCTAssertNil(sut.connected)
    }

    /// Core matches a pending disconnect notice against the connected path, so a notice still in
    /// flight when a reconnect completes would tear the new session down instead of the old one.
    func testAReconnectWaitsForTheDisconnectNoticeToReachCore() async throws {
        let sut = try await connectedManager()
        let notice = service.gate(.notifyDisconnected)
        transport.externalDisconnectSubject.send(JadeFixtures.blePath)
        let notifying = await waitUntil { self.log.contains("service.notifyDisconnected:\(JadeFixtures.blePath)") }
        XCTAssertTrue(notifying)

        let reconnect = Task { try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId) }
        let scanned = await waitUntil { self.log.count("service.scan") == 2 }
        XCTAssertTrue(scanned)
        try await Task.sleep(for: .seconds(0.1))
        XCTAssertEqual(service.calls.connectPaths.count, 1)

        notice.open()
        _ = try await reconnect.value

        XCTAssertEqual(service.calls.connectPaths.count, 2)
        let noticeDone = try XCTUnwrap(log.entries.firstIndex(of: "service.notifyDisconnected.done"))
        let reconnectStart = try XCTUnwrap(log.entries.lastIndex(of: "service.connect:\(JadeFixtures.blePath)"))
        XCTAssertLessThan(noticeDone, reconnectStart)
    }

    func testAnExternalDisconnectOfAnotherPathIsIgnored() async throws {
        let sut = try await connectedManager()

        sut.handleExternalDisconnect(path: JadeFixtures.stalePath)

        XCTAssertNotNil(sut.connected)
        try await Task.sleep(for: .seconds(0.05))
        XCTAssertTrue(service.calls.notifiedPaths.isEmpty)
    }

    func testAnExternalDisconnectWhileConnectingTellsCore() async {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResults = [.failure(JadeError.DeviceDisconnected)]
        let connectGate = service.gate(.connect)
        let sut = makeManager()
        let attempt = Task { try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId) }
        let dialling = await waitUntil { self.service.calls.connectPaths.count == 1 }
        XCTAssertTrue(dialling)

        sut.handleExternalDisconnect(path: JadeFixtures.blePath)
        let notified = await waitUntil { self.service.calls.notifiedPaths == [JadeFixtures.blePath] }

        XCTAssertTrue(notified)
        connectGate.open()
        _ = try? await attempt.value
        XCTAssertNil(sut.connected)
    }

    // MARK: - Maintenance and device operations (Android cases 25-27)

    func testForgettingTheConnectedJadeClosesItsSessionAndDropsTheEntry() async throws {
        let sut = try await connectedManager()

        await sut.forgetWallet(walletId: JadeFixtures.walletId, pendingName: nil)

        XCTAssertEqual(log.count("service.disconnect"), 1)
        XCTAssertEqual(store.saves.last, [])
        XCTAssertNil(sut.connected)
        XCTAssertTrue(sut.knownDevices.isEmpty)
    }

    func testForgettingAJadeKeptUnderItsNativeSegwitIdDropsTheNameUnderTheOlderId() async throws {
        let sut = try await connectedManager()
        store.pendingNames[JadeFixtures.walletId] = "Old name"

        await sut.forgetWallet(
            walletId: JadeFixtures.walletId,
            pendingName: PendingHwWalletName(walletId: "jade:native-segwit", name: "Kept")
        )

        XCTAssertNil(store.pendingNames[JadeFixtures.walletId])
        XCTAssertEqual(store.pendingNames["jade:native-segwit"], "Kept")
    }

    func testSignPsbtCompletesTheSignedPsbtIntoATransaction() async throws {
        let sut = makeManager()

        let completed = try await sut.signPsbt("psbt")

        XCTAssertEqual(completed, CompletedTransaction(serializedTx: "rawtx", txid: "txid"))
        XCTAssertEqual(service.calls.signings, ["psbt"])
        XCTAssertEqual(service.calls.finalizations.map(\.original), ["psbt"])
        XCTAssertEqual(service.calls.finalizations.map(\.signed), ["signed"])
    }

    func testVerifyAddressAsksTheDeviceForTheNativeSegwitVariant() async throws {
        let sut = makeManager()

        try await sut.verifyAddress(addressType: .nativeSegwit, derivationPath: "m/84'/1'/0'/0/0", expectedAddress: "bcrt1q")

        XCTAssertEqual(
            service.calls.verifications,
            [.init(network: .regtest, variant: .wpkh, derivationPath: "m/84'/1'/0'/0/0", expectedAddress: "bcrt1q")]
        )
    }

    func testAJadeThatLockedSinceConnectingIsUnlockedAndVerifiesAgain() async throws {
        let sut = try await connectedManager()
        service.stubs.isConnected = true
        service.stubs.verifyErrors = [JadeError.DeviceLocked]

        try await sut.verifyAddress(addressType: .nativeSegwit, derivationPath: "m/84'/1'/0'/0/0", expectedAddress: "bcrt1q")

        XCTAssertEqual(service.calls.verifications.count, 2)
        XCTAssertEqual(service.calls.unlockNetworks, [.regtest])
        XCTAssertEqual(service.calls.connectPaths.count, 1)
        XCTAssertEqual(sut.connected?.isLocked, false)
    }

    func testAJadeThatLockedSinceConnectingIsUnlockedAndSignsAgain() async throws {
        let sut = try await connectedManager()
        service.stubs.isConnected = true
        service.stubs.signErrors = [Bitkit.AppError(error: JadeError.DeviceLocked)]

        let completed = try await sut.signPsbt("psbt")

        XCTAssertEqual(completed.serializedTx, "rawtx")
        XCTAssertEqual(service.calls.signings, ["psbt", "psbt"])
        XCTAssertEqual(service.calls.finalizations.count, 1)
        XCTAssertEqual(service.calls.unlockNetworks, [.regtest])
    }

    func testRenamingAJadeWalletLabelsItsEntries() async throws {
        let sut = try await connectedManager()

        sut.renameWallet(walletId: JadeFixtures.walletId, newName: "  Cold storage  ")

        XCTAssertEqual(store.devices.first?.customLabel, "Cold storage")
        XCTAssertEqual(sut.knownDevices.first?.customLabel, "Cold storage")
    }

    func testPairedPathsArePushedToTheTransport() {
        store.devices = [JadeFixtures.knownEntry()]
        let sut = makeManager()

        sut.loadKnownDevices()

        XCTAssertEqual(transport.pairedPathUpdates.last, [JadeFixtures.blePath])
    }

    // MARK: - Teardown ordering and the connect epoch

    /// Core's disconnect cancels any connect that started before it arrives, so a release still on
    /// its way must be waited out before the next connect dials.
    func testALateReleaseDoesNotCancelTheNextConnect() async throws {
        let sut = try await connectedManager()
        let coreGate = service.gate(.disconnect)
        let release = Task { await sut.releaseSession() }
        let releasing = await waitUntil { self.log.contains("service.disconnect") }
        XCTAssertTrue(releasing)
        XCTAssertNil(sut.connected)
        XCTAssertFalse(sut.isSessionActive)

        let reconnect = Task { try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId) }
        let scanned = await waitUntil { self.log.count("service.scan") == 2 }
        XCTAssertTrue(scanned)
        try await Task.sleep(for: .seconds(0.1))
        XCTAssertEqual(service.calls.connectPaths.count, 1, "the connect waits for the release to reach core")

        coreGate.open()
        await release.value
        let session = try await reconnect.value

        XCTAssertEqual(sut.connected, session)
        let releaseDone = try XCTUnwrap(log.entries.firstIndex(of: "service.disconnect.done"))
        let reconnectStart = try XCTUnwrap(log.entries.lastIndex(of: "service.connect:\(JadeFixtures.blePath)"))
        XCTAssertLessThan(releaseDone, reconnectStart)
    }

    func testEveryTeardownClearsTheSessionBeforeReachingTheDevice() async throws {
        let teardowns: [(name: String, run: (JadeManager) async -> Void)] = [
            ("disconnect", { await $0.disconnect() }),
            ("disconnectStaleSession", { _ = await $0.disconnectStaleSession(deviceId: JadeFixtures.deviceId) }),
            ("cancelPendingConnection", { await $0.cancelPendingConnection(deviceId: JadeFixtures.deviceId) }),
            ("releaseSession", { await $0.releaseSession() }),
            ("resetForWipe", { await $0.resetForWipe() }),
        ]
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let sut = makeManager()

        for teardown in teardowns {
            try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
            XCTAssertNotNil(sut.connected, teardown.name)
            let disconnectsBefore = log.count("service.disconnect")
            let coreGate = service.gate(.disconnect)
            let linkGate = transport.gateDisconnects()

            let running = Task { await teardown.run(sut) }
            let reachedCore = await waitUntil { self.log.count("service.disconnect") > disconnectsBefore }

            XCTAssertTrue(reachedCore, teardown.name)
            XCTAssertNil(sut.connected, teardown.name)
            XCTAssertFalse(sut.isSessionActive, teardown.name)
            coreGate.open()
            linkGate.open()
            await running.value
        }
    }

    func testACancelledAttemptUnwindingLateLeavesTheNewerAttemptAlone() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResults = [
            .failure(JadeError.UserCancelled),
            .success(JadeFixtures.version(.locked)),
        ]
        let connectGate = service.gate(.connect)
        let unlockGate = service.gate(.unlock)
        let sut = makeManager()

        let cancelled = Task { try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId) }
        let firstDialled = await waitUntil { self.service.calls.connectPaths.count == 1 }
        XCTAssertTrue(firstDialled)
        await sut.cancelPendingConnection(deviceId: JadeFixtures.deviceId)
        let newer = Task { try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId) }
        let secondDialled = await waitUntil { self.service.calls.connectPaths.count == 2 }
        XCTAssertTrue(secondDialled)
        let teardownsBefore = (log.count("service.disconnect"), log.count("transport.disconnect:\(JadeFixtures.blePath)"))

        connectGate.open()
        do {
            _ = try await cancelled.value
            XCTFail("the cancelled attempt must fail")
        } catch {}

        XCTAssertEqual(log.count("service.disconnect"), teardownsBefore.0, "the cancelled attempt closed nothing")
        XCTAssertEqual(log.count("transport.disconnect:\(JadeFixtures.blePath)"), teardownsBefore.1)
        XCTAssertTrue(sut.isConnecting, "the newer attempt keeps its flag")
        let unlocking = await waitUntil { sut.isUnlocking }
        XCTAssertTrue(unlocking)

        unlockGate.open()
        let session = try await newer.value
        XCTAssertEqual(sut.connected, session)
        XCTAssertFalse(sut.isConnecting)
        XCTAssertFalse(sut.isUnlocking)
    }

    func testNoFlagSticksAfterCancellingAConnect() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResults = [.failure(JadeError.UserCancelled)]
        let connectGate = service.gate(.connect)
        let sut = makeManager()
        let attempt = Task { try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId) }
        let dialling = await waitUntil { self.service.calls.connectPaths.count == 1 }
        XCTAssertTrue(dialling)
        XCTAssertTrue(sut.isConnecting)

        await sut.cancelPendingConnection(deviceId: JadeFixtures.deviceId)

        XCTAssertFalse(sut.isConnecting)
        XCTAssertFalse(sut.isSessionActive)
        connectGate.open()
        _ = try? await attempt.value
        XCTAssertFalse(sut.isConnecting)
        try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
        XCTAssertNotNil(sut.connected, "a new connect is not refused as already running")
    }

    func testNoFlagSticksAfterReleasingDuringThePinPrompt() async {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        let unlockGate = service.gate(.unlock)
        let sut = makeManager()
        let ensure = Task { try await sut.ensureConnected(deviceId: JadeFixtures.deviceId) }
        let unlocking = await waitUntil { sut.isUnlocking }
        XCTAssertTrue(unlocking)

        await sut.releaseSession()

        XCTAssertFalse(sut.isUnlocking)
        XCTAssertFalse(sut.isConnecting)
        XCTAssertFalse(sut.isSessionActive)
        service.stubs.unlockError = JadeError.UserCancelled
        unlockGate.open()
        _ = try? await ensure.value
        XCTAssertFalse(sut.isUnlocking)
        XCTAssertFalse(sut.isConnecting)
        XCTAssertNil(sut.connected)
    }

    func testNoFlagSticksAfterABackgroundRelease() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let connectGate = service.gate(.connect)
        let sut = makeManager(timing: JadeManager.Timing(backgroundRelease: 0.01, expirationMargin: 0, reconnectBackoff: 0.01))
        sut.startAutoReconnect()
        let dialling = await waitUntil { self.service.calls.connectPaths.count == 1 }
        XCTAssertTrue(dialling)
        XCTAssertTrue(sut.isAutoReconnecting)
        XCTAssertTrue(sut.isConnecting)

        sut.onAppBackgrounded()
        let released = await waitUntil { self.backgroundTasks.ended.count == 1 }

        XCTAssertTrue(released)
        XCTAssertTrue(log.contains("service.cancel"))
        XCTAssertFalse(sut.isAutoReconnecting)
        XCTAssertFalse(sut.isConnecting)
        XCTAssertFalse(sut.isSessionActive)
        connectGate.open()
        try await Task.sleep(for: .seconds(0.2))
        XCTAssertNil(sut.connected, "the released attempt does not revive the session")
        XCTAssertFalse(sut.isAutoReconnecting)
        XCTAssertFalse(sut.isConnecting)
        XCTAssertEqual(service.calls.connectPaths.count, 1, "the released reconnect does not retry")
    }

    // MARK: - Reconnect loop and session upkeep

    func testAConnectKnownDeviceIsRefusedWhileAnotherConnectIsRunning() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let connectGate = service.gate(.connect)
        let sut = makeManager()
        let first = Task { try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId) }
        let dialling = await waitUntil { self.service.calls.connectPaths.count == 1 }
        XCTAssertTrue(dialling)

        do {
            try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
            XCTFail("a second connect must be refused")
        } catch {
            XCTAssertEqual((error as? Bitkit.AppError)?.message, "Connection already in progress")
        }

        connectGate.open()
        _ = try await first.value
        XCTAssertEqual(service.calls.connectPaths.count, 1)
    }

    func testIsUnlockingOnlyWhileTheJadeWaitsForItsPin() async throws {
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        let unlockGate = service.gate(.unlock)
        let sut = makeManager()
        _ = try await sut.scan()
        XCTAssertFalse(sut.isUnlocking)

        let pairing = Task { try await sut.connect(path: JadeFixtures.blePath) }
        let unlocking = await waitUntil { sut.isUnlocking }
        XCTAssertTrue(unlocking)
        XCTAssertTrue(sut.isConnecting)

        unlockGate.open()
        _ = try await pairing.value
        XCTAssertFalse(sut.isUnlocking)
        XCTAssertFalse(sut.isConnecting)
    }

    func testReleasingTheSessionCancelsAPendingReconnect() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let sut = makeManager(timing: JadeManager.Timing(reconnectBackoff: 0.1))
        sut.startAutoReconnect()
        XCTAssertTrue(sut.isSessionActive)

        await sut.releaseSession()

        XCTAssertFalse(sut.isSessionActive)
        try await Task.sleep(for: .seconds(0.3))
        XCTAssertTrue(service.calls.connectPaths.isEmpty)
    }

    func testEnsureConnectedDropsAPendingReconnectInsteadOfWaitingItOut() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let sut = makeManager(timing: JadeManager.Timing(reconnectBackoff: 60))
        sut.startAutoReconnect()
        let started = Date()

        try await sut.ensureConnected(deviceId: JadeFixtures.deviceId)

        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertNotNil(sut.connected)
        XCTAssertEqual(service.calls.connectPaths.count, 1)
    }

    func testPairingCancelsABackgroundReconnectThatIsDialling() async throws {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResults = [.failure(JadeError.UserCancelled)]
        let connectGate = service.gate(.connect)
        let sut = makeManager(timing: JadeManager.Timing(reconnectBackoff: 0.01))
        sut.startAutoReconnect()
        let dialling = await waitUntil { self.service.calls.connectPaths.count == 1 }
        XCTAssertTrue(dialling)

        let pairing = Task { try await sut.connect(path: JadeFixtures.blePath) }
        let cancelled = await waitUntil { self.log.contains("service.cancel") }
        XCTAssertTrue(cancelled)
        connectGate.open()
        let session = try await pairing.value

        XCTAssertEqual(sut.connected, session)
        XCTAssertEqual(service.calls.connectPaths.count, 2)
        let cancelIndex = try XCTUnwrap(log.entries.firstIndex(of: "service.cancel"))
        let pairingStart = try XCTUnwrap(log.entries.lastIndex(of: "service.connect:\(JadeFixtures.blePath)"))
        XCTAssertLessThan(cancelIndex, pairingStart)
    }

    func testACancelledPairingNeverDials() async {
        service.stubs.scanned = [JadeFixtures.device()]
        let sut = makeManager()

        let pairing = Task { try await sut.connect(path: JadeFixtures.blePath) }
        pairing.cancel()

        do {
            _ = try await pairing.value
            XCTFail("a cancelled pairing must not connect")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(service.calls.connectPaths.isEmpty)
        XCTAssertFalse(sut.isConnecting)
    }

    /// Stopping the reconnect in flight can take seconds, and leaving the pairing screen meanwhile
    /// must not dial once it is stopped.
    func testAPairingCancelledWhileStoppingAReconnectNeverDials() async {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResults = [.failure(JadeError.UserCancelled)]
        let connectGate = service.gate(.connect)
        let cancelGate = service.gate(.cancel)
        let sut = makeManager(timing: JadeManager.Timing(reconnectBackoff: 0.01))
        sut.startAutoReconnect()
        let dialling = await waitUntil { self.service.calls.connectPaths.count == 1 }
        XCTAssertTrue(dialling)

        let pairing = Task { try await sut.connect(path: JadeFixtures.blePath) }
        let stopping = await waitUntil { self.log.contains("service.cancel") }
        XCTAssertTrue(stopping)
        pairing.cancel()
        cancelGate.open()
        connectGate.open()

        do {
            _ = try await pairing.value
            XCTFail("a cancelled pairing must not connect")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(service.calls.connectPaths.count, 1, "only the stopped reconnect dialled")
        XCTAssertFalse(sut.isConnecting)
    }

    func testAFailedReconnectAttemptIsRetried() async {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResults = [.failure(JadeError.Timeout), .success(JadeFixtures.version(.locked))]
        let sut = makeManager(timing: Self.fastTiming)

        sut.startAutoReconnect()
        let reconnected = await waitUntil { sut.connected != nil }

        XCTAssertTrue(reconnected)
        XCTAssertEqual(service.calls.connectPaths.count, 2)
        XCTAssertEqual(sut.connected?.id, JadeFixtures.deviceId)
        XCTAssertTrue(service.calls.unlockNetworks.isEmpty)
    }

    /// A busy Jade is waiting on the user, so dialling it again would only interrupt them.
    func testTheReconnectLoopStopsWhenTheJadeIsBusy() async {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .failure(JadeError.DeviceBusy)
        let sut = makeManager(timing: Self.fastTiming)

        sut.startAutoReconnect()
        let stopped = await waitUntil { !sut.isSessionActive }

        XCTAssertTrue(stopped)
        XCTAssertEqual(service.calls.connectPaths.count, 1)
        XCTAssertNil(sut.connected)
    }

    /// A loop cancelled by a release unwinds after the next loop has started, and must not clear it.
    func testACancelledReconnectLoopLeavesTheNewerLoopRunning() async {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        service.stubs.connectResult = .success(JadeFixtures.version(.locked))
        let sut = makeManager(timing: JadeManager.Timing(reconnectBackoff: 0.2))

        sut.startAutoReconnect()
        await sut.releaseSession()
        sut.startAutoReconnect()
        var stayedActive = true
        let dialled = await waitUntil {
            stayedActive = stayedActive && sut.isSessionActive
            return !self.service.calls.connectPaths.isEmpty
        }

        XCTAssertTrue(dialled)
        XCTAssertTrue(stayedActive, "the session stays active until the newer loop dials")
        let reconnected = await waitUntil { sut.connected != nil }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(service.calls.connectPaths.count, 1)
    }

    func testResetForWipeDropsTheSessionAndItsBackgroundWork() async throws {
        let sut = try await connectedManager(timing: JadeManager.Timing(backgroundRelease: 60))
        sut.onAppBackgrounded()
        XCTAssertEqual(backgroundTasks.begun.count, 1)

        await sut.resetForWipe()

        XCTAssertNil(sut.connected)
        XCTAssertTrue(sut.knownDevices.isEmpty)
        XCTAssertFalse(sut.isSessionActive)
        XCTAssertTrue(log.contains("transport.closeAll"))
        XCTAssertEqual(log.count("service.disconnect"), 1)
        XCTAssertEqual(backgroundTasks.ended, backgroundTasks.begun)
        _ = try await sut.scan()
        XCTAssertEqual(log.count("service.initialize"), 2, "a wiped manager sets itself up again")
    }

    // MARK: - App lifecycle without a paired Jade

    /// Starting the Jade Bluetooth central is what shows the iOS Bluetooth prompt, so the calls the app
    /// makes at launch, on scene changes and on a wipe must leave it alone until a Jade is paired.
    func testAppLifecycleWithoutAPairedJadeNeverStartsBluetooth() async {
        let bluetooth = JadeBLEManager()
        let sut = JadeManager(
            service: service,
            transport: JadeTransport(driver: bluetooth, isTrezorBridgeEnabled: { false }),
            store: store,
            backgroundTasks: backgroundTasks,
            timing: JadeManagerTests.fastTiming,
            network: { .regtest }
        )

        sut.loadKnownDevices()
        sut.onAppBecameActive()
        sut.startAutoReconnect()
        sut.onAppBackgrounded()
        sut.onAppBecameActive()
        await sut.resetForWipe()

        XCTAssertFalse(bluetooth.hasCentral)
        XCTAssertFalse(sut.isConnectInProgress)
        XCTAssertTrue(backgroundTasks.begun.isEmpty)
    }

    // MARK: - Helpers

    private func makeManager(
        timing: JadeManager.Timing = JadeManagerTests.fastTiming,
        keptTagMoves: SnapshotPersistQueue? = nil
    ) -> JadeManager {
        JadeManager(
            service: service,
            transport: transport,
            store: store,
            backgroundTasks: backgroundTasks,
            timing: timing,
            now: { Date(timeIntervalSince1970: 1000) },
            network: { .regtest },
            keptTagMoves: keptTagMoves ?? SnapshotPersistQueue()
        )
    }

    /// A manager holding an unlocked session of the paired Jade.
    private func connectedManager(timing: JadeManager.Timing = JadeManagerTests.fastTiming) async throws -> JadeManager {
        store.devices = [JadeFixtures.knownEntry()]
        service.stubs.scanned = [JadeFixtures.device()]
        let sut = makeManager(timing: timing)
        try await sut.connectKnownDevice(deviceId: JadeFixtures.deviceId)
        return sut
    }

    private func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                return false
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }
}
