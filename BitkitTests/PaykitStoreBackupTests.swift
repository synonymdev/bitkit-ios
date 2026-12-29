@testable import Bitkit
import Combine
import CryptoKit
import Paykit
import VssRustClientFfi
import XCTest

/// `Fixtures/paykit-store-backup.json` is the same file in bitkit-android: a stored copy, and the bytes each of its stores has to give.
private enum SharedSample {
    static func stored() throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/paykit-store-backup.json")
        return try Data(contentsOf: url)
    }

    static func bytes() throws -> [String: Data] {
        struct Expected: Decodable { let expectedDataBase64: [String: Data] }
        return try JSONDecoder().decode(Expected.self, from: stored()).expectedDataBase64
    }
}

final class PaykitStoreBackupTests: XCTestCase {
    private let identity = Data(repeating: 0xAB, count: 32)
    private let app = Data(repeating: 0xC1, count: 16)

    private func store(app: Data? = nil, _ generation: UInt64, _ sequence: UInt64, data: Data = Data([1])) -> PaykitStoreBackup.Store {
        PaykitStoreBackup.Store(appId: app ?? self.app, cursor: .init(generation: generation, sequence: sequence), data: data)
    }

    func testTheStoredCopyHasTheFormatBothAppsShare() throws {
        var backup = PaykitStoreBackup()
        try backup.set(store(2, 57, data: Data(#"{"a/b":"ü"}"#.utf8)), of: identity, at: Date(timeIntervalSince1970: 1_798_000_000))

        let encoded = try backup.encoded()

        try XCTAssertEqual(XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? NSDictionary), [
            "version": 2,
            "createdAt": 1_798_000_000_000,
            "stores": [
                String(repeating: "ab", count: 32): [
                    "appId": String(repeating: "c1", count: 16), "generation": 2, "sequence": 57, "data": #"{"a/b":"ü"}"#,
                ],
            ],
        ] as NSDictionary)
        XCTAssertNotNil(encoded.range(of: Data(#""data":"{\"a/b\":\"ü\"}""#.utf8)), "Nothing is escaped that needn't be")
        XCTAssertEqual(try PaykitStoreBackup(stored: encoded), backup)
    }

    func testEachAppGetsTheBytesTheOtherOneStored() throws {
        let backup = try PaykitStoreBackup(stored: SharedSample.stored())
        let written = try PaykitStoreBackup(stored: backup.encoded())
        let expected = try SharedSample.bytes()

        XCTAssertEqual(expected.count, 2)
        for (identity, bytes) in expected {
            XCTAssertEqual(backup.store(of: identity.hexaData)?.data, bytes, identity)
            XCTAssertEqual(written.store(of: identity.hexaData)?.data, bytes, "Written here: \(identity)")
        }
        XCTAssertEqual(written, backup)
    }

    func testAStoredTextThatIsBrokenIsNotRead() throws {
        var stored = try SharedSample.stored()
        let broken = try XCTUnwrap(stored.range(of: Data("ü".utf8)))
        stored.replaceSubrange(broken, with: [0xFF, 0x20])

        XCTAssertNil(try PaykitStoreBackup(stored: stored).store(of: Data(repeating: 0xAB, count: 32)))
    }

    func testACopyThatCannotBeReadCountsAsEmptyAndANewerOneIsRefused() throws {
        let stores = #""createdAt":1,"stores":{"\#(identity.hex)":{"appId":"c1","generation":1,"sequence":1,"data":"a"}}"#
        XCTAssertNotNil(try PaykitStoreBackup(stored: Data("{\"version\":2,\(stores)}".utf8)).store(of: identity))
        for unreadable in [
            "", "no json", "{}", #"{"version":2}"#, #"{"version":2,"createdAt":1,"stores":{"\#(identity.hex)":{"appId":"c1"}}}"#,
            "{\(stores)}", "{\"version\":0,\(stores)}", "{\"version\":\"2\",\(stores)}",
        ] {
            let backup = try PaykitStoreBackup(stored: Data(unreadable.utf8))
            XCTAssertNil(backup.store(of: identity), unreadable)
            XCTAssertEqual(backup.version, 2, unreadable)
        }
        for newer in [#"{"version":3,"apps":[]}"#, "{\"version\":3,\(stores)}"] {
            XCTAssertThrowsError(try PaykitStoreBackup(stored: Data(newer.utf8))) {
                guard case PaykitStoreBackup.Refusal.newerVersion = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testBytesThatAreNoTextAreRefused() throws {
        for bytes in [[0xFF, 0xFE], [0x61, 0xC3], [0xED, 0xA0, 0x80], [0xC0, 0x80]] as [[UInt8]] {
            var backup = PaykitStoreBackup()
            try backup.set(store(1, 1, data: Data(bytes)), of: identity)

            XCTAssertThrowsError(try backup.encoded(), "\(bytes)") {
                guard case PaykitStoreBackup.Refusal.notText = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testAStoreThatCannotBeReadLeavesThoseOfTheOtherIdentities() throws {
        let other = Data(repeating: 0xCD, count: 32)
        var backup = PaykitStoreBackup()
        try backup.set(store(2, 57), of: identity)
        try backup.set(store(1, 3), of: other)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: backup.encoded()) as? [String: Any])
        var stores = try XCTUnwrap(json["stores"] as? [String: Any])
        stores[identity.hex] = ["appId": "c1"]
        json["stores"] = stores

        let read = try PaykitStoreBackup(stored: JSONSerialization.data(withJSONObject: json))

        XCTAssertNil(read.store(of: identity))
        XCTAssertEqual(read.store(of: other), store(1, 3))
        XCTAssertEqual(read.createdAt, backup.createdAt)
    }

    func testACopyThatDoesntSayWhenItWasMadeKeepsItsStores() throws {
        let other = Data(repeating: 0xCD, count: 32)
        var backup = PaykitStoreBackup()
        try backup.set(store(2, 57), of: identity)
        try backup.set(store(1, 3), of: other)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: backup.encoded()) as? [String: Any])
        json["createdAt"] = nil

        var read = try PaykitStoreBackup(stored: JSONSerialization.data(withJSONObject: json))

        XCTAssertEqual(read.store(of: identity), store(2, 57))
        XCTAssertEqual(read.store(of: other), store(1, 3))
        XCTAssertEqual(read.createdAt, 0)
        try read.set(store(2, 58), of: identity)
        XCTAssertEqual(try PaykitStoreBackup(stored: read.encoded()).store(of: other), store(1, 3), "The next backup of one keeps the other's")
    }

    func testAnOlderStateOfTheSameAppNeverReplacesANewerOne() throws {
        var backup = PaykitStoreBackup()
        try backup.set(store(2, 5, data: Data([1])), of: identity)

        for older in [store(2, 4, data: Data([2])), store(1, 900, data: Data([2]))] {
            XCTAssertThrowsError(try backup.set(older, of: identity)) {
                guard case PaykitStoreBackup.Refusal.olderStore = $0 else { return XCTFail("\($0)") }
            }
        }
        XCTAssertEqual(backup.store(of: identity)?.data, Data([1]))
        for next in [store(2, 5, data: Data([3])), store(3, 1, data: Data([4]))] {
            try backup.set(next, of: identity)
            XCTAssertEqual(backup.store(of: identity), next)
        }
    }

    func testTheAppInUseReplacesAnotherOneAndLeavesOtherIdentities() throws {
        let other = Data(repeating: 0xCD, count: 32)
        var backup = PaykitStoreBackup()
        try backup.set(store(1, 1), of: other)
        try backup.set(store(9, 900), of: identity)

        let new = store(app: Data(repeating: 0xC2, count: 16), 1, 0)
        try backup.set(new, of: identity)

        XCTAssertEqual(backup.store(of: identity), new)
        XCTAssertEqual(backup.store(of: other), store(1, 1))
    }

    /// A copy further on is of another phone that took over.
    func testOnlyACopyThisPhoneGotAsFarAsIsRemoved() throws {
        for (stored, isRemoved) in [(store(2, 5), true), (store(1, 900), true), (store(2, 6), false), (store(3, 0), false)] {
            var backup = PaykitStoreBackup()
            try backup.set(stored, of: identity)

            XCTAssertEqual(backup.remove(appId: app, of: identity, readTo: .init(generation: 2, sequence: 5)), isRemoved, "\(stored.cursor)")
            XCTAssertEqual(backup.store(of: identity), isRemoved ? nil : stored)
        }
    }

    func testACopyTheServerWouldRefuseIsNotEncoded() throws {
        var backup = PaykitStoreBackup()
        try backup.set(store(1, 1, data: Data(repeating: 0x61, count: PaykitStoreBackup.maxSize)), of: identity)

        XCTAssertThrowsError(try backup.encoded()) {
            guard case PaykitStoreBackup.Refusal.tooLarge = $0 else { return XCTFail("\($0)") }
        }
    }
}

private actor FakeBackupWallet: PaykitBackupWallet {
    let app: Data
    let owner: Data
    private(set) var backups = 0
    private(set) var acknowledged: [Data] = []
    private var failures: [Error]
    private var events: [WalletEvent]
    private let data: Data?
    private var duringBackup: (@Sendable () -> Void)?

    /// - Parameter data: What its backup is, else how many it gave.
    init(
        app: Data = Data([0xC1]), owner: Data = Data([0xAB]), failures: [Error] = [], events: [WalletEvent] = [], data: Data? = nil
    ) {
        self.app = app
        self.owner = owner
        self.failures = failures
        self.events = events
        self.data = data
    }

    func set(duringBackup: @escaping @Sendable () -> Void) {
        self.duringBackup = duringBackup
    }

    func appId() async throws -> Data {
        app
    }

    func identity() async throws -> Data {
        owner
    }

    func backup() async throws -> Data {
        backups += 1
        duringBackup?()
        if !failures.isEmpty {
            throw failures.removeFirst()
        }
        return data ?? Data([UInt8(backups)])
    }

    func unacknowledgedEvents() async throws -> [WalletEvent] {
        events
    }

    func acknowledgeEvents(through: Data) async throws {
        acknowledged.append(through)
    }
}

/// A folder like the one of Paykit's store.
private func storeDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

final class PaykitStoreBackupsTests: XCTestCase {
    private var directory = FileManager.default.temporaryDirectory
    private var asked = 0
    private var listener: AnyCancellable?

    override func setUp() async throws {
        directory = try storeDirectory()
        asked = 0
    }

    override func tearDown() async throws {
        listener = nil
        try FileManager.default.removeItem(at: directory)
    }

    /// As one launch of the app sees it.
    private func launch() -> PaykitStoreBackups {
        let backups = PaykitStoreBackups(directory: directory)
        listener = backups.changedPublisher.sink { [unowned self] in asked += 1 }
        return backups
    }

    private func cursor(_ sequence: UInt64) -> PaykitStoreBackup.Cursor {
        .init(generation: 1, sequence: sequence)
    }

    private func report(_ events: WalletEventData...) -> WalletReceiveReport {
        WalletReceiveReport(
            generation: 1, sequence: 1, stopped: false, more: false, heldCursor: nil, sendersAwaited: 0,
            events: events.map { WalletEvent(id: nil, owners: [], data: $0) }, applied: [],
            heldMessages: WalletHeldMessages(released: 0, withdrawn: 0, stillHeld: nil), resends: 0, resendRefused: nil,
            recordsUnlisted: nil, scopeKeysAwaited: false, keyEpochsAwaited: [], accountGone: false,
            divergent: [], appRecordOwed: nil
        )
    }

    private func upload(_ backups: PaykitStoreBackups) async throws {
        let taken = try await backups.take()
        try backups.settled(XCTUnwrap(taken))
    }

    func testAsksForABackupWhenTheFeedMovedOnAndNotAgainForTheSameState() async throws {
        let backups = launch()
        let wallet = FakeBackupWallet()
        XCTAssertFalse(backups.isReady)

        try await backups.received(wallet, cursor: cursor(1))
        XCTAssertTrue(backups.isReady)
        XCTAssertEqual(asked, 1)
        try await backups.received(wallet, cursor: cursor(1))
        XCTAssertEqual(asked, 1, "Still waiting for the backup it asked for")

        try await upload(backups)
        XCTAssertFalse(backups.needsBackup)
        try await backups.received(wallet, cursor: cursor(1))
        XCTAssertEqual(asked, 1)
        try await backups.received(wallet, cursor: cursor(2))
        XCTAssertEqual(asked, 2)
    }

    func testAsksForABackupAfterANewReceiveKeyAndAfterAnOwnChange() async throws {
        let backups = launch()
        let wallet = FakeBackupWallet()
        try await backups.received(wallet, cursor: cursor(1))
        try await upload(backups)

        backups.read(report(.account(event: .identityUpdated(version: 2))))
        XCTAssertEqual(asked, 1)
        backups.read(report(.key(event: .rotated(n: 2))))
        try await backups.received(wallet, cursor: cursor(1))
        XCTAssertEqual(asked, 2, "The key changes without moving the cursor")
        XCTAssertTrue(backups.needsBackup)
        try await upload(backups)

        backups.changed()
        XCTAssertEqual(asked, 3)
        XCTAssertTrue(backups.needsBackup)
    }

    func testANewNoticeOfAPaymentPaykitCreditsNothingForIsBackedUpOnce() {
        let backups = launch()
        let other = WalletNotice.fake("other", .possiblyDelivered)
        let elsewhere = WalletNotice.fake("elsewhere", .settlementCreditedElsewhere)
        let duplicate = WalletNotice.fake("duplicate", .duplicatePaymentProof)

        backups.noticesStand([])
        backups.noticesStand([other])
        XCTAssertEqual(asked, 0, "No news of a credit")
        backups.noticesStand([other, elsewhere])
        XCTAssertEqual(asked, 1)
        backups.noticesStand([other, elsewhere])
        XCTAssertEqual(asked, 1, "It still stands")
        backups.noticesStand([elsewhere, duplicate])
        XCTAssertEqual(asked, 2)

        backups.closed()
        backups.noticesStand([elsewhere])
        XCTAssertEqual(asked, 3, "Of a wallet opened since")
    }

    func testAChangeWhoseBackupNeverWentOutIsBackedUpAfterTheNextLaunch() async throws {
        let first = launch()
        try await first.received(FakeBackupWallet(), cursor: cursor(1))
        try await upload(first)

        let second = launch()
        try await second.received(FakeBackupWallet(), cursor: cursor(1))
        XCTAssertEqual(asked, 1, "The backup already holds this state")
        second.changed()

        let third = launch()
        try await third.received(FakeBackupWallet(), cursor: cursor(1))
        XCTAssertEqual(asked, 3)
        XCTAssertTrue(third.needsBackup)
    }

    func testKnowsHowFarItGotFromTheOpenWalletAndElseFromTheLastBackup() async throws {
        let first = launch()
        let wallet = FakeBackupWallet()
        XCTAssertNil(first.position(of: wallet.app))
        try await first.received(wallet, cursor: cursor(1))
        try await upload(first)
        try await first.received(wallet, cursor: cursor(2))
        XCTAssertEqual(first.position(of: wallet.app), cursor(2))
        XCTAssertNil(first.position(of: Data([0xC2])), "Another app's")
        try await upload(first)
        first.closed()
        XCTAssertEqual(first.position(of: wallet.app), cursor(2))

        let second = launch()
        XCTAssertEqual(second.position(of: wallet.app), cursor(2))
        XCTAssertNil(second.position(of: Data([0xC2])))
        try await second.received(wallet, cursor: cursor(3))
        second.closed()
        XCTAssertNil(second.position(of: wallet.app), "No backup has what it read since")
    }

    func testANewReceiveKeyFromBeforeTheWalletWasOpenIsBackedUp() async throws {
        let first = launch()
        try await first.received(FakeBackupWallet(), cursor: cursor(1))
        try await upload(first)

        // As the first read of an opening does.
        let second = launch()
        second.read(report(.key(event: .rotated(n: 2))))
        try await second.received(FakeBackupWallet(), cursor: cursor(1))
        XCTAssertTrue(second.needsBackup)
        try await upload(second)
        XCTAssertFalse(second.needsBackup)

        // As a push wake does, which may run in the notification extension.
        try FileManager.default.removeItem(at: PaykitWalletStore.backedUpUrl(in: directory))
        let third = launch()
        try await third.received(FakeBackupWallet(), cursor: cursor(1))
        XCTAssertTrue(third.needsBackup)
    }

    @MainActor
    func testThePayScreenIsOpenOnlyWhileItsSheetIs() {
        let backups = launch()
        let sheets = SheetViewModel(allowsWalletWork: { true }, paykitStores: backups)
        for id in [SheetID.send, .quickpay] {
            sheets.showSheet(id)
            XCTAssertTrue(backups.isPayScreenOpen)
            sheets.hideSheet()
            XCTAssertFalse(backups.isPayScreenOpen, "No view is needed to tell, as none is there while the app is locked")
        }
        sheets.showSheet(.receive)
        XCTAssertFalse(backups.isPayScreenOpen)
    }

    @MainActor
    func testThePayScreenEndsWhenItShowsHowThePaymentEnded() throws {
        let backups = launch()
        let sheets = SheetViewModel(allowsWalletWork: { true }, paykitStores: backups)
        let sign = SendRoute.hardwareSign(.init(address: "bcrt1q", sats: 1, satsPerVbyte: nil, contact: nil, destination: nil, tags: []))
        let sent = SendRoute.success(paymentId: "id")
        let pending = SendRoute.pending(paymentHash: nil, retryRoute: .confirm, paymentRequest: nil)
        let failed = SendRoute.failure(SendFailureContext(error: CancellationError(), retryRoute: .confirm))
        for result in [sent, pending, .unclearPending, failed] {
            sheets.showSheet(.send, data: SendConfig(view: .confirm))
            let send = try XCTUnwrap(sheets.activeSheetConfiguration?.sendState)
            send.navigationPath = [sign]
            XCTAssertTrue(backups.isPayScreenOpen)
            send.navigationPath.append(result)
            XCTAssertFalse(backups.isPayScreenOpen, "\(result)")
            send.navigationPath = []
            XCTAssertTrue(backups.isPayScreenOpen, "The user tries again")
            sheets.hideSheet()
        }

        sheets.showSheet(.send, data: SendConfig(view: .quickpay))
        let quickPay = try XCTUnwrap(sheets.activeSheetConfiguration?.sendState)
        XCTAssertTrue(backups.isPayScreenOpen)
        quickPay.rootOverride = sent
        XCTAssertFalse(backups.isPayScreenOpen)
        sheets.hideSheet()

        sheets.showSheet(.send, data: SendConfig(view: .usdt(recipient: "0x", amount: "1")))
        quickPay.navigationPath = [failed]
        XCTAssertTrue(backups.isPayScreenOpen, "An earlier send says nothing about this one")
        sheets.activeSheetConfiguration?.sendState?.isUsdtSubmitted = true
        XCTAssertFalse(backups.isPayScreenOpen)
    }

    func testAChangeDuringTheUploadStillNeedsABackup() async throws {
        let backups = launch()
        try await backups.received(FakeBackupWallet(), cursor: cursor(1))
        let taken = try await backups.take()
        backups.changed()

        try backups.settled(XCTUnwrap(taken))

        XCTAssertTrue(backups.needsBackup)
    }

    func testTheBackupIsOfTheOpenWalletAtItsLastRead() async throws {
        let backups = launch()
        try await backups.received(FakeBackupWallet(app: Data([0xC1]), owner: Data([0xA1])), cursor: cursor(8))
        backups.closed()
        XCTAssertFalse(backups.isReady)
        XCTAssertFalse(backups.needsBackup)
        do {
            _ = try await backups.take()
            XCTFail("expected no backup of a closed wallet")
        } catch is CancellationError {}

        try await backups.received(FakeBackupWallet(app: Data([0xC2]), owner: Data([0xA2])), cursor: cursor(3))
        let taken = try await backups.take()

        XCTAssertEqual(taken?.identity, Data([0xA2]))
        XCTAssertEqual(taken?.store, .init(appId: Data([0xC2]), cursor: cursor(3), data: Data([1])))
    }

    func testAnOpenPayScreenIsNeverHeldUp() async throws {
        let backups = launch()
        let wallet = FakeBackupWallet()
        try await backups.received(wallet, cursor: cursor(1))
        backups.isPayScreenOpen = true

        do {
            _ = try await backups.take()
            XCTFail("expected the backup to wait")
        } catch PaykitStoreBackups.Unavailable.payScreenOpen {}
        let started = await wallet.backups
        XCTAssertEqual(started, 0)

        backups.isPayScreenOpen = false
        let taken = try await backups.take()
        XCTAssertNotNil(taken)
    }

    func testAFailedBackupIsTriedAgainAndAStoppedAppHasNone() async throws {
        let backups = launch()
        let wallet = FakeBackupWallet(failures: [
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "client_not_now")),
            // As the first one after a load does without a connection.
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_unavailable")),
            WalletError.Recovery(failure: PaykitFakeFailure(code: "left")),
        ])
        try await backups.received(wallet, cursor: cursor(1))

        for _ in 0 ..< 2 {
            do {
                _ = try await backups.take()
                XCTFail("expected the failure")
            } catch PaykitStoreBackups.Unavailable.notTaken {}
            XCTAssertTrue(backups.needsBackup)
        }
        let stopped = try await backups.take()
        XCTAssertNil(stopped)
    }

    func testABackupThatFindsThatAnotherPhoneTookOverIsNone() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let backups = launch()
        try await backups.received(
            FakeBackupWallet(failures: [WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))]), cursor: cursor(1)
        )

        let taken = try await backups.take()

        XCTAssertNil(taken)
        XCTAssertTrue(PaykitWalletPause.shared.stands)
    }

    func testABackupOfAWalletThatWasReplacedMeanwhilePausesNothing() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let backups = launch()
        let wallet = FakeBackupWallet(failures: [WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))])
        // Another wallet opens.
        await wallet.set(duringBackup: { PaykitWalletPause.shared.set(false) })
        try await backups.received(wallet, cursor: cursor(1))

        _ = try await backups.take()

        XCTAssertFalse(PaykitWalletPause.shared.stands)
    }

    func testEventsTooLargeForABackupAreAcknowledgedOnce() async throws {
        let tooLarge = WalletError.NotSent(failure: PaykitFakeFailure(code: "duties_too_large"))
        let handled = WalletEvent(id: Data([7]), owners: [], data: .other)
        let backups = launch()

        let wallet = FakeBackupWallet(failures: [tooLarge], events: [handled])
        try await backups.received(wallet, cursor: cursor(1))
        let taken = try await backups.take()
        XCTAssertEqual(taken?.store.data, Data([2]))
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [Data([7])])

        let unhandled = WalletEvent(id: Data([8]), owners: [], data: .account(event: .removed))
        for failing in [
            FakeBackupWallet(failures: [tooLarge, tooLarge], events: [handled]),
            FakeBackupWallet(failures: [tooLarge], events: [unhandled]),
        ] {
            try await backups.received(failing, cursor: cursor(1))
            do {
                _ = try await backups.take()
                XCTFail("expected the failure")
            } catch PaykitStoreBackups.Unavailable.notTaken {}
        }
    }
}

/// The wallet backup's part: one entry on the server, read before it is written.
@MainActor
final class PaykitStoreUploadTests: XCTestCase {
    private final class Server: @unchecked Sendable {
        var stored: Data?
        var error: Error?
        var readError: Error?
        var writeError: Error?
        var beforeBuild: () async -> Void = {}
        var beforeWrite: () async -> Void = {}
        var afterRead: () -> Void = {}
        private(set) var writes = 0
        /// As the server's client does: it hands a copy over once, also when the write after it failed.
        private var seen: Set<Data> = []

        func putMerged(merge: (Data) async throws -> Void, build: () async throws -> Data) async throws -> Bitkit.MergedCopy {
            if let error {
                throw error
            }
            if let stored, readError == nil, !seen.contains(stored) {
                try await merge(stored)
                seen.insert(stored)
            }
            await beforeBuild()
            let next = try await build()
            seen.insert(next)
            await beforeWrite()
            if let writeError {
                throw writeError
            }
            stored = next
            writes += 1
            return Bitkit.MergedCopy(version: Int64(writes), digest: nil)
        }
    }

    private let identity = Data([0xAB])
    private let other = Data([0xCD])
    private var suite = ""
    private var defaults = UserDefaults.standard
    private var directory = FileManager.default.temporaryDirectory
    private var server = Server()

    override func setUp() async throws {
        suite = "PaykitStoreUploadTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        directory = try storeDirectory()
        server = Server()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    private func service(_ stores: PaykitStoreBackups) -> BackupService {
        BackupService(defaults: defaults, paykitStores: stores, putMerged: { [server] key, _, merge, build in
            XCTAssertEqual(key, "paykit_store")
            return try await server.putMerged(merge: merge, build: build)
        }, fetchBackup: { [server] key in
            XCTAssertEqual(key, "paykit_store")
            if let error = server.error ?? server.readError {
                throw error
            }
            defer { server.afterRead() }
            return server.stored
        })
    }

    private func open(app: Data = Data([0xC1]), sequence: UInt64 = 5) async throws -> PaykitStoreBackups {
        let stores = PaykitStoreBackups(directory: directory)
        try await stores.received(FakeBackupWallet(app: app, owner: identity), cursor: .init(generation: 1, sequence: sequence))
        return stores
    }

    private func entry(app: Data = Data([0xC1]), sequence: UInt64, of owner: Data, data: Data = Data([9])) throws -> Data {
        var backup = PaykitStoreBackup()
        try backup.set(.init(appId: app, cursor: .init(generation: 1, sequence: sequence), data: data), of: owner)
        return try backup.encoded()
    }

    /// `copy` as version 1 had it, with Base64 for each text.
    private func firstVersion(of copy: Data) throws -> Data {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: copy) as? [String: Any])
        json["version"] = 1
        json["stores"] = try XCTUnwrap(json["stores"] as? [String: [String: Any]]).mapValues { store in
            let text = try XCTUnwrap(store["data"] as? String)
            return store.merging(["data": Data(text.utf8).base64EncodedString()]) { $1 }
        }
        return try JSONSerialization.data(withJSONObject: json)
    }

    func testTheUploadReplacesThisIdentitysStoreAndKeepsTheOthers() async throws {
        server.stored = try entry(sequence: 900, of: other)
        let stores = try await open()
        let service = service(stores)

        let first = await service.triggerBackup(category: .paykitStore)
        XCTAssertEqual(first, .completed)
        XCTAssertFalse(stores.needsBackup)
        // The client knows the stored copy now, and hands nothing over any more.
        stores.changed()
        let second = await service.triggerBackup(category: .paykitStore)
        XCTAssertEqual(second, .completed)

        let stored = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
        XCTAssertEqual(stored.store(of: identity)?.data, Data([2]))
        XCTAssertEqual(stored.store(of: identity)?.appId, "c1")
        XCTAssertEqual(stored.store(of: other)?.data, Data([9]))
        XCTAssertEqual(server.writes, 2)
    }

    func testTheOtherIdentitiesStoresKeepEveryByte() async throws {
        server.stored = try SharedSample.stored()
        let expected = try SharedSample.bytes()
        let service = try await service(open())

        _ = await service.triggerBackup(category: .paykitStore)
        let withOwn = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
        await service.removePaykitStore(appId: Data([0xC1]), of: identity, readTo: .init(generation: 1, sequence: 5))
        let without = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))

        XCTAssertEqual(server.writes, 2)
        XCTAssertNotNil(withOwn.store(of: identity))
        XCTAssertNil(without.store(of: identity))
        for (identity, bytes) in expected {
            XCTAssertEqual(withOwn.store(of: identity.hexaData)?.data, bytes, identity)
            XCTAssertEqual(without.store(of: identity.hexaData)?.data, bytes, identity)
        }
    }

    func testAFailedWriteLosesNoOtherIdentitysStoreAtTheNextUpload() async throws {
        server.stored = try entry(sequence: 900, of: other)
        server.writeError = VssMergeError.OutcomeUnknown
        let stores = try await open()
        let service = service(stores)
        let failed = await service.triggerBackup(category: .paykitStore)
        XCTAssertEqual(failed, .temporarilyUnavailable)
        XCTAssertTrue(stores.needsBackup)

        server.writeError = nil
        let second = await service.triggerBackup(category: .paykitStore)

        XCTAssertEqual(second, .completed)
        let stored = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
        XCTAssertNotNil(stored.store(of: identity))
        XCTAssertEqual(stored.store(of: other)?.data, Data([9]))
    }

    func testAnOlderStateIsRefusedAtEveryUpload() async throws {
        let newer = try entry(sequence: 6, of: identity)
        server.stored = newer
        let stores = try await open(sequence: 5)
        let service = service(stores)
        for _ in 0 ..< 2 {
            stores.changed()
            let outcome = await service.triggerBackup(category: .paykitStore)
            XCTAssertEqual(outcome, .completed)
            XCTAssertEqual(server.stored, newer)
        }
        XCTAssertEqual(server.writes, 0)
    }

    func testAnUnreadableStoredCopyIsReplaced() async throws {
        for broken in ["no json", #"{"createdAt":1,"stores":{}}"#, #"{"version":0,"createdAt":1,"stores":{}}"#, #"{"version":2}"#] {
            server = Server()
            server.stored = Data(broken.utf8)
            let stores = PaykitStoreBackups(directory: directory)
            try await stores.received(FakeBackupWallet(owner: identity), cursor: .init(generation: 1, sequence: 5))
            stores.changed()

            let outcome = await service(stores).triggerBackup(category: .paykitStore)

            XCTAssertEqual(outcome, .completed, broken)
            XCTAssertEqual(try PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity)?.sequence, 5, broken)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    func testAStoredCopyOfTheFirstVersionIsReplacedAsAWhole() async throws {
        for owner in [identity, other] {
            server = Server()
            server.stored = try firstVersion(of: entry(sequence: 900, of: owner))

            let outcome = try await service(open()).triggerBackup(category: .paykitStore)

            XCTAssertEqual(outcome, .completed)
            let stored = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
            XCTAssertEqual(stored.version, 2)
            XCTAssertEqual(stored.store(of: identity)?.sequence, 5)
            XCTAssertNil(stored.store(of: other))
            defaults.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
            directory = try storeDirectory()
        }
    }

    /// As from the store of an older Paykit: there is a backup, which this phone knows for its own, and Paykit refuses it.
    func testARestoreFindsACopyOfTheFirstVersionThatPaykitRefuses() async throws {
        let stores = try await open()
        let service = service(stores)
        _ = await service.triggerBackup(category: .paykitStore)
        server.stored = try firstVersion(of: XCTUnwrap(server.stored))

        let stored = try await service.storedPaykitStore(of: identity)

        let backup = try XCTUnwrap(stored)
        XCTAssertTrue(stores.isLast(backup))
        let host = try PaykitWalletService.walletHost(
            store: PaykitWalletStore(directory: directory), homeserver: PaykitHomeserver(sessionSecret: { _ in nil }),
            method: PaykitWalletService.paymentMethod(isWalletOpen: { false })
        )
        do {
            _ = try await host.restore(appId: Data(repeating: 0xC1, count: 16), bytes: backup.data)
            XCTFail("expected the refusal")
        } catch WalletError.InvalidInput(field: "backup") {}
    }

    func testAStoredCopyThatDoesNotDecryptIsReplaced() async throws {
        server.stored = Data([1])
        server.readError = VssError.GetError(errorDetails: "decrypt")
        let outcome = try await service(open()).triggerBackup(category: .paykitStore)

        XCTAssertEqual(outcome, .completed)
        XCTAssertNotNil(try PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
    }

    func testAStoredCopyThatIsNewerStays() async throws {
        for newer in try [entry(sequence: 6, of: identity), Data(#"{"version":3,"stores":{}}"#.utf8)] {
            server = Server()
            server.stored = newer
            let stores = try await open(sequence: 5)
            let service = service(stores)

            let outcome = await service.triggerBackup(category: .paykitStore)

            XCTAssertEqual(outcome, .completed, "Nothing to try again before the next change")
            XCTAssertEqual(server.stored, newer)
            XCTAssertEqual(server.writes, 0)
            XCTAssertFalse(service.getBackupStatus(category: .paykitStore).isRequired)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    func testACopyThatIsTooLargeCountsAsFailed() async throws {
        // The other identity's store just fits.
        let room = try PaykitStoreBackup.maxSize - entry(sequence: 5, of: other, data: Data()).count
        server.stored = try entry(sequence: 5, of: other, data: Data(repeating: 0x61, count: room))
        let service = try await service(open())

        let outcome = await service.triggerBackup(category: .paykitStore)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(server.writes, 0)
        XCTAssertTrue(service.getBackupStatus(category: .paykitStore).isRequired)
    }

    func testAStoreThatIsNoTextLeavesTheStoredCopyAndCountsAsFailed() async throws {
        let stored = try entry(sequence: 900, of: other)
        server.stored = stored
        let stores = PaykitStoreBackups(directory: directory)
        let wallet = FakeBackupWallet(owner: identity, data: Data([0xFF]))
        try await stores.received(wallet, cursor: .init(generation: 1, sequence: 5))
        let service = service(stores)

        let outcome = await service.triggerBackup(category: .paykitStore)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(server.stored, stored)
        XCTAssertTrue(service.getBackupStatus(category: .paykitStore).isRequired)
    }

    func testAnUnreachableServerKeepsTheBackupPending() async throws {
        server.error = VssMergeError.Unavailable(errorDetails: "offline")
        let stores = try await open()
        let service = service(stores)

        let outcome = await service.triggerBackup(category: .paykitStore)

        XCTAssertEqual(outcome, .temporarilyUnavailable)
        XCTAssertTrue(stores.needsBackup)
        XCTAssertTrue(service.getBackupStatus(category: .paykitStore).isRequired)
    }

    func testTheWalletBackupsRowShowsAFailedStoreBackupWhileItsWalletIsOpen() async throws {
        let stores = try await open()
        let model = BackupViewModel(paykitStores: stores)
        let synced = BackupItemStatus(synced: 10, required: 10, running: false)
        model.backupStatuses = [.wallet: synced, .paykitStore: BackupItemStatus(synced: 10, required: 20, running: false)]

        XCTAssertTrue(model.getStatus(for: .wallet).isRequired)
        XCTAssertFalse(model.getStatus(for: .metadata).isRequired)
        model.backupStatuses[.paykitStore]?.running = true
        XCTAssertEqual(model.getStatus(for: .wallet), synced)
        model.backupStatuses[.paykitStore]?.running = false
        stores.closed()
        XCTAssertEqual(model.getStatus(for: .wallet), synced)
    }

    func testTheRestoreTellsNoBackupFromOneItCannotReach() async throws {
        let service = service(PaykitStoreBackups(directory: directory))
        let none = try await service.storedPaykitStore(of: identity)
        XCTAssertNil(none)
        for unusable in try [Data("no json".utf8), Data(#"{"version":3}"#.utf8), entry(sequence: 1, of: other)] {
            server.stored = unusable
            let store = try await service.storedPaykitStore(of: identity)
            XCTAssertNil(store)
        }
        server.stored = try entry(sequence: 4, of: identity)
        let store = try await service.storedPaykitStore(of: identity)
        XCTAssertEqual(store?.data, Data([9]))

        server.error = VssError.NetworkError(errorDetails: "offline")
        do {
            _ = try await service.storedPaykitStore(of: identity)
            XCTFail("expected the failure")
        } catch is VssError {}
    }

    func testTheStoreOfADeletedProfileGoesAndThoseOfOthersStay() async throws {
        let stores = try await open()
        let service = service(stores)
        _ = await service.triggerBackup(category: .paykitStore)
        var stored = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
        let left = try XCTUnwrap(stored.store(of: identity))
        try stored.set(left, of: other)
        server.stored = try stored.encoded()
        stores.closed()

        await service.removePaykitStore(appId: Data([0xFF]), of: identity, readTo: left.cursor)
        let kept = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
        XCTAssertEqual(kept.store(of: identity), left, "Another app of the pubky has its own")

        await service.removePaykitStore(appId: left.appId.hexaData, of: identity, readTo: left.cursor)
        let remaining = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
        XCTAssertNil(remaining.store(of: identity))
        XCTAssertEqual(remaining.store(of: other), left)
        let writes = server.writes

        server.error = VssMergeError.Unavailable(errorDetails: "offline")
        await service.removePaykitStore(appId: left.appId.hexaData, of: other, readTo: left.cursor)
        XCTAssertEqual(server.writes, writes)
    }

    func testTheCopyOfAPhoneThatTookOverOutlivesAProfileDeletedHere() async throws {
        let service = service(PaykitStoreBackups(directory: directory))
        let (own, others) = try (entry(sequence: 5, of: identity), entry(sequence: 6, of: identity))
        for isStoredMeanwhile in [false, true] {
            server.stored = isStoredMeanwhile ? own : others
            server.afterRead = { [server] in server.stored = others }

            await service.removePaykitStore(appId: Data([0xC1]), of: identity, readTo: .init(generation: 1, sequence: 5))

            let stored = try PaykitStoreBackup(stored: XCTUnwrap(server.stored))
            XCTAssertEqual(stored.store(of: identity)?.sequence, 6, "Stored meanwhile: \(isStoredMeanwhile)")
        }
    }

    func testAnUploadUnderWayPutsNoDeletedProfilesStoreBack() async throws {
        let stores = try await open()
        let service = service(stores)
        let (writing, isWriting) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        server.beforeWrite = {
            isWriting.yield()
            for await _ in held {}
        }
        let running = Task { await service.triggerBackup(category: .paykitStore) }
        for await _ in writing {
            break
        }
        stores.closed()

        let removal = Task { [identity] in
            await service.removePaykitStore(appId: Data([0xC1]), of: identity, readTo: .init(generation: 1, sequence: 5))
        }
        try await Task.sleep(for: .milliseconds(100))
        release.finish()
        _ = await running.value
        await removal.value

        XCTAssertNil(try PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
    }

    /// No later start could read it either, so the identity enrolls and its next backup replaces the copy.
    func testARestoreTakesACopyThatDoesNotDecryptForNone() async throws {
        server.stored = Data([1])
        server.readError = VssError.GetError(errorDetails: "decrypt")

        let store = try await service(PaykitStoreBackups(directory: directory)).storedPaykitStore(of: identity)

        XCTAssertNil(store)
    }

    func testAnUploadAWipeOvertookWritesNothingAfterIt() async throws {
        let stores = try await open()
        let service = service(stores)
        let (building, isBuilding) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        server.beforeBuild = {
            isBuilding.yield()
            for await _ in held {}
        }
        let running = Task { await service.triggerBackup(category: .paykitStore) }
        for await _ in building {
            break
        }

        service.setWiping(true)
        service.setWiping(false)
        release.finish()
        _ = await running.value

        XCTAssertNil(server.stored)
        XCTAssertTrue(stores.needsBackup)
    }

    func testBeforeAResetOnlyAChangedStoreIsBackedUp() async throws {
        let stores = try await open()
        let service = service(stores)
        await service.backUpChangedPaykitStore()
        XCTAssertEqual(server.writes, 1)
        await service.backUpChangedPaykitStore()
        XCTAssertEqual(server.writes, 1)
        stores.changed()
        stores.closed()
        await service.backUpChangedPaykitStore()
        XCTAssertEqual(server.writes, 1)
    }

    /// Which copy this phone stored last, as a store that can't be read any more no longer tells whether another phone took over.
    func testThisPhoneKnowsTheCopyItStoredLast() async throws {
        func stored() throws -> PaykitStoreBackup.Store {
            try XCTUnwrap(PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
        }
        let stores = try await open()
        let service = service(stores)
        _ = await service.triggerBackup(category: .paykitStore)
        let first = try stored()
        XCTAssertTrue(stores.isLast(first))
        XCTAssertTrue(PaykitStoreBackups(directory: directory).isLast(first), "Also in the next start")

        // The other phone went on with the same app, whose feed brought nothing yet.
        let others = PaykitStoreBackup.Store(appId: Data([0xC1]), cursor: first.cursor, data: Data([8]))
        XCTAssertFalse(stores.isLast(others))

        // A copy that made way for a further one says nothing.
        server.stored = try entry(sequence: 900, of: identity)
        stores.changed()
        _ = await service.triggerBackup(category: .paykitStore)
        try XCTAssertFalse(stores.isLast(stored()))

        stores.forgetLast()
        XCTAssertFalse(stores.isLast(first), "Another phone goes on with the wallet")
    }

    func testACopyWhoseAnswerWasLostIsThisPhonesToo() async throws {
        let stores = try await open()
        let service = service(stores)
        _ = await service.triggerBackup(category: .paykitStore)
        let first = try XCTUnwrap(PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
        stores.changed()
        server.writeError = URLError(.networkConnectionLost)

        _ = await service.triggerBackup(category: .paykitStore)

        // Whichever of the two the server has.
        XCTAssertTrue(stores.isLast(first))
        XCTAssertTrue(stores.isLast(.init(appId: Data([0xC1]), cursor: first.cursor, data: Data([2]))))
    }

    private func copy(_ byte: UInt8, of app: Data = Data([0xC1])) -> PaykitStoreBackup.Store {
        .init(appId: app, cursor: .init(generation: 1, sequence: 5), data: Data([byte]))
    }

    func testWhatADeletedProfileStoredHereIsToldApartFromAnotherPhonesCopyUntilAWipe() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let stores = try await open()
        let service = service(stores)
        _ = await service.triggerBackup(category: .paykitStore)
        XCTAssertFalse(try stores.isOfDeletedProfile(copy(1)))

        stores.closed()
        stores.profileDeleted(appId: Data([0xC1]))
        // Its store goes with it.
        try FileManager.default.removeItem(at: PaykitWalletStore.lastBackupUrl(in: directory))
        let nextWallet = FakeBackupWallet(app: Data([0xC2]), owner: identity, data: Data([7]))
        try await stores.received(nextWallet, cursor: .init(generation: 1, sequence: 1))
        let next = await service.triggerBackup(category: .paykitStore)
        XCTAssertEqual(next, .completed)

        for stores in [stores, PaykitStoreBackups(directory: directory)] {
            XCTAssertTrue(try stores.isOfDeletedProfile(copy(1)))
            let text = Data(copy(1).data.base64EncodedString().utf8)
            XCTAssertTrue(try stores.isOfDeletedProfile(.init(appId: Data([0xC1]), cursor: copy(1).cursor, data: text)), "Of version 1")
            XCTAssertFalse(try stores.isOfDeletedProfile(copy(8)), "Another phone's")
            XCTAssertFalse(try stores.isOfDeletedProfile(copy(7)), "The next profile's")
        }

        stores.profileDeleted(appId: Data([0xC2]))
        XCTAssertTrue(try stores.isOfDeletedProfile(copy(1)))
        XCTAssertTrue(try stores.isOfDeletedProfile(copy(7)))

        // As a wipe, a reset or a reinstall leaves it.
        try Keychain.delete(key: .paykitDeletedProfileBackups)
        XCTAssertFalse(try stores.isOfDeletedProfile(copy(1)))
    }

    func testAnUploadUnderWayOrWithoutAnAnswerCountsAsStoredOnceTheProfileIsDeleted() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let stores = try await open()
        let service = service(stores)
        _ = await service.triggerBackup(category: .paykitStore)
        stores.changed()
        server.writeError = URLError(.networkConnectionLost)
        _ = await service.triggerBackup(category: .paykitStore)
        server.writeError = nil
        stores.changed()
        let (writing, isWriting) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        server.beforeWrite = {
            isWriting.yield()
            for await _ in held {}
        }
        let underWay = Task { await service.triggerBackup(category: .paykitStore) }
        for await _ in writing {
            break
        }

        stores.closed()
        stores.profileDeleted(appId: Data([0xC1]))
        release.finish()
        _ = await underWay.value

        let stored = try XCTUnwrap(PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
        XCTAssertEqual(stored, copy(3))
        for byte in UInt8(1) ... 3 {
            XCTAssertTrue(try stores.isOfDeletedProfile(copy(byte)), "\(byte)")
        }
    }

    func testACopyTakenBeforeTheProfileWasDeletedIsNotUploadedAfterIt() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let stores = try await open()
        let service = service(stores)
        let (building, isBuilding) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        server.beforeBuild = {
            isBuilding.yield()
            for await _ in held {}
        }
        let underWay = Task { await service.triggerBackup(category: .paykitStore) }
        for await _ in building {
            break
        }

        stores.closed()
        stores.profileDeleted(appId: Data([0xC1]))
        release.finish()
        _ = await underWay.value
        XCTAssertNil(server.stored)

        // A wallet restored after a wipe can have the same app again.
        server.beforeBuild = {}
        try await stores.received(FakeBackupWallet(owner: identity), cursor: .init(generation: 1, sequence: 5))
        let next = await service.triggerBackup(category: .paykitStore)
        XCTAssertEqual(next, .completed)
        XCTAssertNotNil(server.stored)
    }

    func testACopyRestoredHereIsThisPhonesOwnUntilAnotherPhoneGoesOnWithTheApp() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let stores = try await open()
        _ = await service(stores).triggerBackup(category: .paykitStore)

        stores.restored(copy(8))
        XCTAssertTrue(PaykitStoreBackups(directory: directory).isLast(copy(8)))
        XCTAssertFalse(stores.isLast(copy(1)), "Not the stored one any more")

        stores.forgetLast()
        stores.profileDeleted(appId: Data([0xC1]))
        XCTAssertFalse(try stores.isOfDeletedProfile(copy(8)))

        stores.restored(copy(8))
        stores.profileDeleted(appId: Data([0xC1]))
        XCTAssertTrue(try stores.isOfDeletedProfile(copy(8)))
    }

    /// The app before signed out while its last upload was still under way.
    func testTheDeletionOfAProfileLeavesTheCopyOfTheAppBeforeIt() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let stores = try await open()
        let service = service(stores)
        let (building, isBuilding) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        server.beforeBuild = {
            isBuilding.yield()
            for await _ in held {}
        }
        let underWay = Task { await service.triggerBackup(category: .paykitStore) }
        for await _ in building {
            break
        }
        // The next app has a new store by the time that upload ends, and is read then.
        stores.closed()
        release.finish()
        let outcome = await underWay.value
        XCTAssertEqual(outcome, .completed)
        let stored = try XCTUnwrap(PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
        XCTAssertEqual(stored, copy(1))
        try await stores.received(FakeBackupWallet(app: Data([0xC2]), owner: other), cursor: .init(generation: 1, sequence: 1))

        stores.closed()
        stores.profileDeleted(appId: Data([0xC2]))

        XCTAssertFalse(try stores.isOfDeletedProfile(copy(1)))
        XCTAssertTrue(stores.isLast(copy(1)), "Its own once its identity signs in again")
    }

    func testADeletionCountsOnlyTheCopiesOfItsAppAlsoWithAnotherOnesInTheNote() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        for isAnswered in [true, false] {
            try Keychain.delete(key: .paykitDeletedProfileBackups)
            server = Server()
            let stores = try await open()
            let service = service(stores)
            _ = await service.triggerBackup(category: .paykitStore)
            stores.closed()

            stores.profileDeleted(appId: Data([0xC2]))
            XCTAssertFalse(try stores.isOfDeletedProfile(copy(1)), "Nothing of its own app was stored")

            let next = FakeBackupWallet(app: Data([0xC2]), owner: other, data: Data([7]))
            try await stores.received(next, cursor: .init(generation: 1, sequence: 1))
            server.writeError = isAnswered ? nil : URLError(.networkConnectionLost)
            _ = await service.triggerBackup(category: .paykitStore)
            stores.closed()
            stores.profileDeleted(appId: Data([0xC2]))

            XCTAssertTrue(try stores.isOfDeletedProfile(copy(7, of: Data([0xC2]))), "answered: \(isAnswered)")
            XCTAssertFalse(try stores.isOfDeletedProfile(copy(1)), "answered: \(isAnswered)")
            defaults.removePersistentDomain(forName: suite)
        }
    }

    func testANoteThatNamesNoAppTellsThisPhonesOwnCopyAndCountsForADeletionOnceItNamesOne() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let digest = Data(SHA256.hash(data: copy(8).data)).hex
        try Data("[\"\(digest)\"]".utf8).write(to: PaykitWalletStore.lastBackupUrl(in: directory))
        let stores = PaykitStoreBackups(directory: directory)
        XCTAssertTrue(stores.isLast(copy(8)))
        stores.profileDeleted(appId: Data([0xC1]))
        XCTAssertFalse(try stores.isOfDeletedProfile(copy(8)))

        let service = service(stores)
        try await stores.received(FakeBackupWallet(owner: identity), cursor: .init(generation: 1, sequence: 5))
        server.writeError = URLError(.networkConnectionLost)
        _ = await service.triggerBackup(category: .paykitStore)
        XCTAssertTrue(stores.isLast(copy(8)) && stores.isLast(copy(1)), "Either may be stored")
        stores.profileDeleted(appId: Data([0xC1]))
        XCTAssertFalse(try stores.isOfDeletedProfile(copy(8)))

        server.writeError = nil
        stores.changed()
        _ = await service.triggerBackup(category: .paykitStore)
        stores.profileDeleted(appId: Data([0xC1]))
        XCTAssertTrue(try stores.isOfDeletedProfile(copy(2)))
        XCTAssertFalse(try stores.isOfDeletedProfile(copy(8)))
    }

    /// As without a connection, where the store changes from try to try.
    func testOfManyUploadsWithoutAnAnswerTheFirstAndTheNewestCount() async throws {
        let copies = (100 ..< 150).map { copy(UInt8($0)) }
        let note = PaykitWalletStore.lastBackupUrl(in: directory)
        try JSONSerialization.data(withJSONObject: [
            "appId": Data([0xC1]).hex, "copies": copies.map { Data(SHA256.hash(data: $0.data)).hex },
        ]).write(to: note)
        let stores = try await open()
        XCTAssertEqual(copies.filter(stores.isLast).count, 50)
        server.writeError = URLError(.networkConnectionLost)

        _ = await service(stores).triggerBackup(category: .paykitStore)

        XCTAssertEqual((copies + [copy(1)]).map(stores.isLast), [true, false] + Array(repeating: true, count: 49))
        let noted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: note)) as? [String: Any])
        XCTAssertEqual((noted["copies"] as? [String])?.count, 50)
    }

    func testOnlyTheNewestCopiesOfDeletedProfilesAreNoted() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let earlier = (0 ..< 500).map { "\($0)" }
        try Keychain.upsert(key: .paykitDeletedProfileBackups, data: JSONEncoder().encode(earlier))
        let stores = try await open()
        _ = await service(stores).triggerBackup(category: .paykitStore)

        stores.profileDeleted(appId: Data([0xC1]))

        let noted = try JSONDecoder().decode([String].self, from: XCTUnwrap(Keychain.load(key: .paykitDeletedProfileBackups)))
        XCTAssertEqual(noted.count, 500)
        XCTAssertEqual(noted.dropLast(), earlier.dropFirst())
        XCTAssertTrue(try stores.isOfDeletedProfile(copy(1)))
    }

    /// As after a sign-out, once the wallet of the next identity is restored.
    func testAnUploadThatEndsAfterARestoreStillCountsButLeavesWhichCopyIsThisPhones() async throws {
        let restored = PaykitStoreBackup.Store(appId: Data([0xD1]), cursor: .init(generation: 1, sequence: 5), data: Data([8]))
        for isSentBefore in [true, false] {
            server = Server()
            let stores = try await open()
            let service = service(stores)
            let (waiting, isWaiting) = AsyncStream<Void>.makeStream()
            let (held, release) = AsyncStream<Void>.makeStream()
            let hold: () async -> Void = {
                isWaiting.yield()
                for await _ in held {}
            }
            if isSentBefore {
                server.beforeWrite = hold
            } else {
                server.beforeBuild = hold
            }
            let underWay = Task { await service.triggerBackup(category: .paykitStore) }
            for await _ in waiting {
                break
            }

            stores.closed()
            stores.restored(restored)
            release.finish()
            let outcome = await underWay.value

            XCTAssertEqual(outcome, .completed, "sent before: \(isSentBefore)")
            let uploaded = try XCTUnwrap(PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
            XCTAssertTrue(stores.isLast(restored), "sent before: \(isSentBefore)")
            XCTAssertFalse(stores.isLast(uploaded), "sent before: \(isSentBefore)")
            defaults.removePersistentDomain(forName: suite)
        }
    }

    func testAnUploadThatEndsAfterAnotherPhoneTookOverIsntThisPhonesCopy() async throws {
        let stores = try await open()
        let service = service(stores)
        let (writing, isWriting) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        server.beforeWrite = {
            isWriting.yield()
            for await _ in held {}
        }
        let underWay = Task { await service.triggerBackup(category: .paykitStore) }
        for await _ in writing {
            break
        }

        stores.forgetLast()
        release.finish()
        _ = await underWay.value

        let uploaded = try XCTUnwrap(PaykitStoreBackup(stored: XCTUnwrap(server.stored)).store(of: identity))
        XCTAssertFalse(stores.isLast(uploaded))
    }

    func testAStoreThatDidNotOpenLeavesTheLastBackupAsItIs() async throws {
        let backup = try entry(sequence: 900, of: identity)
        server.stored = backup
        let stores = PaykitStoreBackups(directory: directory)
        let service = service(stores)

        // Also once something beside the store changed.
        stores.changed()
        await service.backUpChangedPaykitStore()
        _ = await service.triggerBackup(category: .paykitStore)

        XCTAssertEqual(server.writes, 0)
        XCTAssertEqual(server.stored, backup)
        let stored = try await service.storedPaykitStore(of: identity)
        XCTAssertEqual(stored?.sequence, 900, "The next sign-in finds it")
    }

    /// As the app does on its way to the background, before it closes the wallet.
    func testAPaymentIsBackedUpWhenTheUserLeavesTheAppOnItsResult() async throws {
        let stores = try await open()
        let service = service(stores)
        let sheets = SheetViewModel(allowsWalletWork: { true }, paykitStores: stores)
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        await service.backUpChangedPaykitStore()
        XCTAssertEqual(server.writes, 0)

        sheets.activeSheetConfiguration?.sendState?.navigationPath = [.success(paymentId: "id")]
        await service.backUpChangedPaykitStore()

        XCTAssertEqual(server.writes, 1)
        XCTAssertFalse(stores.needsBackup)
    }

    func testBeforeAResetARunningUploadEndsAndTheLastChangeFollows() async throws {
        let stores = try await open()
        let service = service(stores)
        let (writing, isWriting) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        server.beforeWrite = {
            isWriting.yield()
            for await _ in held {}
        }
        let running = Task { await service.triggerBackup(category: .paykitStore) }
        for await _ in writing {
            break
        }
        stores.changed()

        let last = Task { await service.backUpChangedPaykitStore() }
        try await Task.sleep(for: .milliseconds(100))
        release.finish()
        let outcome = await running.value
        await last.value

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(server.writes, 2)
        XCTAssertFalse(stores.needsBackup)
    }
}
