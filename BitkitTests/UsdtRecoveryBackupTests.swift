@testable import Bitkit
import BitkitCore
import CryptoKit
import XCTest

@MainActor
final class UsdtRecoveryBackupTests: XCTestCase {
    func testRecoveryDoesNotExportPaykitOrReplaceCompleteWalletBackup() async throws {
        let remote = RecoveryRemote()
        let original = Data("complete-wallet-backup".utf8)
        await remote.seed(key: "WALLET", data: original)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = BackupService(defaults: defaults, backupData: { _ in
            XCTFail("USDT recovery must not export unrelated Paykit state")
            throw UsdtError.NetworkUnavailable
        }, usdtRecoveryBackup: store(remote))
        try await service.persistUsdtRecoveryBackup(snapshot: "signed-operation")
        let saved = try await store(remote).snapshots()
        XCTAssertEqual(saved.map(\.usdtWallet), ["signed-operation"])
        let wallet = await remote.read("WALLET")
        XCTAssertEqual(wallet, original)
    }

    func testLostAcknowledgementAndRestartRetryTheSameImmutableRecord() async throws {
        let remote = RecoveryRemote()
        await remote.failNextAcknowledgement()
        do {
            try await store(remote).persist(snapshot: "same-signed-operation")
            XCTFail("A missing acknowledgement must fail the backup callback")
        } catch UsdtError.BackupUnavailable {}
        let restarted = store(remote)
        try await restarted.persist(snapshot: "same-signed-operation")
        let keys = await remote.list()
        XCTAssertEqual(keys.count, 1)
        let restored = try await restarted.snapshots()
        XCTAssertEqual(restored.map(\.usdtWallet), ["same-signed-operation"])
    }

    func testConcurrentWritersRetainBothRecoverySnapshots() async throws {
        let remote = RecoveryRemote()
        let first = store(remote)
        let second = store(remote)
        async let one: Void = first.persist(snapshot: "operation-one")
        async let two: Void = second.persist(snapshot: "operation-two")
        _ = try await (one, two)
        let snapshots = try await store(remote).snapshots()
        XCTAssertEqual(Set(snapshots.map(\.usdtWallet)), ["operation-one", "operation-two"])
    }

    func testUnknownVersionMissingRecordAndCorruptionFailClosed() async throws {
        for value in [Data("unknown".utf8), Data()] {
            let remote = RecoveryRemote()
            await remote.seed(key: "USDT_RECOVERY_V2_future", data: value)
            do { _ = try await store(remote).snapshots(); XCTFail("Unknown recovery versions must not be skipped") }
            catch UsdtError.InvalidBackup {}
        }
        let remote = RecoveryRemote()
        try await store(remote).persist(snapshot: "signed")
        let keys = await remote.list()
        let key = try XCTUnwrap(keys.first)
        await remote.seed(key: key, data: Data("corrupt".utf8))
        do { _ = try await store(remote).snapshots(); XCTFail("Corruption must stop restore") }
        catch UsdtError.InvalidBackup {}
        var missing = store(remote)
        missing.get = { _ in nil }
        do { _ = try await missing.snapshots(); XCTFail("Listed records must all be readable") }
        catch UsdtError.InvalidBackup {}
    }

    func testRestoreGateSurvivesManagerRestartAndBlocksNetworkRecovery() async throws {
        try UsdtRecoveryRestoreGate.begin()
        defer { try? UsdtRecoveryRestoreGate.complete() }
        for _ in 0 ..< 2 {
            let manager = UsdtWalletManager(loadCredentials: {
                XCTFail("No network wallet operation may start before recovery is complete")
                throw UsdtError.InvalidCredentials
            })
            XCTAssertFalse(manager.canRecoverTransfers)
            do { _ = try await manager.quoteMaximum(recipient: "recipient", destination: .arbitrum); XCTFail("Restore is pending") }
            catch UsdtError.BackupUnavailable {}
            await manager.refresh()
        }
        try UsdtRecoveryRestoreGate.complete()
        XCTAssertTrue(UsdtWalletManager().canRecoverTransfers)
    }

    func testInterruptedMigrationReplaysLegacyAndJournalBeforeClearingRestoreGate() async throws {
        let remote = RecoveryRemote()
        try await store(remote).persist(snapshot: "signed-one")
        try await store(remote).persist(snapshot: "signed-two")
        defer { try? UsdtRecoveryRestoreGate.complete() }
        for failureAt in 0 ..< 3 {
            try UsdtRecoveryRestoreGate.begin()
            var step = 0
            var restored = Set<String>()
            do {
                try await store(remote).restore(legacyWallet: "legacy") { value in
                    defer { step += 1 }
                    if step == failureAt {
                        throw UsdtError.BackupUnavailable
                    }
                    restored.insert(value)
                }
                XCTFail("Injected restore failure must propagate")
            } catch UsdtError.BackupUnavailable {}
            XCTAssertTrue(UsdtRecoveryRestoreGate.isPending)
            let restarted = store(remote)
            try await restarted.restore(legacyWallet: "legacy") { restored.insert($0) }
            try UsdtRecoveryRestoreGate.complete()
            XCTAssertEqual(restored, ["legacy", "signed-one", "signed-two"])
            XCTAssertFalse(UsdtRecoveryRestoreGate.isPending)
        }
    }

    func testAndroidAndIosEnvelopeEncodingsRestoreWithTheirOriginalContentHashes() async throws {
        let remote = RecoveryRemote()
        await remote.seed(
            key: "USDT_RECOVERY_V1_c3b84c73c7a42be59f530edc24ed338ebb15475f10229a7c3fe49125beb532c2",
            data: Data(#"{"version":1,"usdtWallet":"{\"identity\":\"42161:0x1111111111111111111111111111111111111111\",\"transfers\":[]}","paykitUsdtState":{"attempts":[],"receipts":[]}}"#
                .utf8)
        )
        await remote.seed(
            key: "USDT_RECOVERY_V1_54006dcc1f1a5af1d8c31954fee58bc3ab35f5c3c0d3cb81b63e4fd7c3ea9c5c",
            data: Data(#"{"paykitUsdtState":{"attempts":[],"receipts":[]},"usdtWallet":"{\"identity\":\"42161:0x1111111111111111111111111111111111111111\",\"transfers\":[]}","version":1}"#
                .utf8)
        )
        let restored = try await store(remote).snapshots()
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(Set(restored.map(\.usdtWallet)), [#"{"identity":"42161:0x1111111111111111111111111111111111111111","transfers":[]}"#])
        XCTAssertTrue(restored.allSatisfy { $0.paykitUsdtState == UsdtRecoveryBackupV1.emptyPaykitUsdtState })
    }

    func testPaykitUsdtStateIsKeptAsWrittenAndNewRecordsStayReadableByTheV01Format() async throws {
        let state = #"{"attempts":[{"quoteId":"q1","paymentStarted":true,"amountAtomic":18446744073709551615}],"receipts":[]}"#
        let masterRecord = Data(#"{"version":1,"usdtWallet":"master","paykitUsdtState":\#(state)}"#.utf8)
        let master = try JSONDecoder().decode(UsdtRecoveryBackupV1.self, from: masterRecord)
        let expected = try JSONDecoder().decode(JSONValue.self, from: Data(state.utf8))
        XCTAssertEqual(master.paykitUsdtState, expected)
        let reencoded = try JSONDecoder().decode(UsdtRecoveryBackupV1.self, from: JSONEncoder().encode(master))
        XCTAssertEqual(reencoded.paykitUsdtState, expected, "The v0.1 state survives a round trip unchanged")
        let dropped = try JSONDecoder().decode(UsdtRecoveryBackupV1.self, from: Data(#"{"version":1,"usdtWallet":"dropped"}"#.utf8))
        XCTAssertNil(dropped.paykitUsdtState)

        let written = RecoveryRemote()
        try await store(written).persist(snapshot: "new")
        let keys = await written.list()
        let key = try XCTUnwrap(keys.first)
        let stored = await written.read(key)
        let data = try XCTUnwrap(stored)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["paykitUsdtState"] as? NSDictionary, ["attempts": [Any](), "receipts": [Any]()] as NSDictionary)
        var restored: [String] = []
        try await store(written).restore(legacyWallet: nil) { restored.append($0) }
        XCTAssertEqual(restored, ["new"])
    }

    func testFailedMigrationRetainsLegacyPayloadAndBlocksReplacementAcrossRestart() async throws {
        defer { try? UsdtRecoveryRestoreGate.complete() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = Data(#"{"version":1,"createdAt":1,"transfers":[],"usdtWallet":"legacy-signed-operation"}"#.utf8)
        var downloads = 0
        let recovery = UsdtRecoveryBackupStore(
            keys: { throw UsdtError.NetworkUnavailable },
            get: { key in
                XCTAssertEqual(key, BackupCategory.wallet.rawValue)
                downloads += 1
                guard downloads == 1 else { throw UsdtError.NetworkUnavailable }
                return legacy
            }
        )
        for _ in 0 ..< 2 {
            let connection = ConnectionRecoveryService(
                owner: { .init(walletIndex: 0, network: "regtest", binding: "legacy-test-wallet") },
                load: { nil }, store: { _ in XCTFail("No connection correction is being saved") },
                clear: { XCTFail("No connection correction is being completed") }, defaults: defaults
            )
            let service = BackupService(defaults: defaults, connectionRecovery: connection, backupData: { _ in
                XCTFail("A partial wallet must not replace the retained backup")
                return Data()
            }, usdtRecoveryBackup: recovery, uploadBackup: { _, _ in
                XCTFail("A replacement upload must remain blocked")
            })
            do {
                try await service.restoreUsdtRecoveryAfterLegacyMigration()
                XCTFail("The journal is unavailable")
            } catch UsdtError.NetworkUnavailable {}
            XCTAssertEqual(try UsdtRecoveryRestoreGate.begin(), legacy)
            XCTAssertTrue(service.hasPendingWalletRestore())
            do {
                try await service.persistWalletBackup()
                XCTFail("Incomplete restoration must block replacement")
            } catch UsdtError.BackupUnavailable {}
            service.setWiping(true)
            await service.stopObservingBackups()
        }
        XCTAssertEqual(downloads, 1)
    }

    func testAUsdtRecoveryByItselfAddsTheVersionOnePaymentsOfItsRecordsToTheOnesKept() async throws {
        defer { try? UsdtRecoveryRestoreGate.complete() }
        let remote = try await recoveryRemote()
        try await remote.seed(key: BackupCategory.wallet.rawValue, data: JSONEncoder().encode(WalletBackupV1(
            version: 1, createdAt: 1, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil, paykitSdkBackupState: "sdk",
            paykitPaymentState: .init(activeOnchainAttempt: nil, legacyPaykitState: usdtAttempts([("both", false), ("uploaded", true)]))
        )))
        let earlier = try LegacyPaykitWalletBackup(
            paykitSdkBackupState: "sdk", paykitPaymentState: usdtAttempts([("both", false), ("earlier", true)])
        )
        // Before the first upload these fields are still in the uploaded copy only.
        for (own, other) in [(nil, "uploaded"), (earlier, "earlier")] {
            let kept = MemoryLegacyStorage()
            try own?.save(to: kept.storage)
            var locked = kept.storage
            locked.save = { _ in throw CocoaError(.fileWriteNoPermission) }
            do {
                try await restoringService(remote, legacyPaykit: locked).restoreUsdtRecoveryAfterLegacyMigration()
                XCTFail("The payments can't be kept")
            } catch {}
            XCTAssertTrue(UsdtRecoveryRestoreGate.isPending, "A recovery that couldn't keep its payments runs again")

            for _ in 0 ..< 2 {
                try await restoringService(remote, legacyPaykit: kept.storage).restoreUsdtRecoveryAfterLegacyMigration()
                XCTAssertFalse(UsdtRecoveryRestoreGate.isPending)
            }

            let after = try JSONDecoder().decode(LegacyPaykitWalletBackup.self, from: XCTUnwrap(kept.data))
            XCTAssertEqual(after.paykitSdkBackupState, "sdk")
            XCTAssertEqual(after.paykitPaymentState?["usdt"], try usdtAttempts([("new", true), ("both", true), (other, true)])["usdt"])
        }
    }

    func testAUsdtRecoveryByItselfKeepsTheReceiptsOfTheWalletBackupThatNoRecordHas() async throws {
        defer { try? UsdtRecoveryRestoreGate.complete() }
        let remote = RecoveryRemote()
        try await store(remote).persist(snapshot: "signed")
        let kept = MemoryLegacyStorage()

        try await restoringService(remote, legacyPaykit: kept.storage).restoreUsdtRecoveryAfterLegacyMigration()
        XCTAssertNil(kept.data, "Without a wallet backup there is nothing to keep")

        let usdt = #"{"usdt":{"attempts":[],"receipts":[{"wallet":"w","paymentId":"42161:0xaa:0"}]}}"#
        try await remote.seed(key: BackupCategory.wallet.rawValue, data: JSONEncoder().encode(WalletBackupV1(
            version: 1, createdAt: 1, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil, paykitSdkBackupState: "sdk",
            paykitPaymentState: .init(
                activeOnchainAttempt: nil, legacyPaykitState: JSONDecoder().decode([String: JSONValue].self, from: Data(usdt.utf8))
            )
        )))
        try await restoringService(remote, legacyPaykit: kept.storage).restoreUsdtRecoveryAfterLegacyMigration()

        let recorded = try LegacyPaykitWalletBackup.recordedUsdtTransfers(
            storage: kept.storage, isRestorePending: { UsdtRecoveryRestoreGate.isPending }
        )
        XCTAssertEqual(recorded, ["42161:0xaa:0"])
    }

    func testAFullRestoreWithoutAWalletBackupKeepsTheVersionOnePaymentsOfTheRecoveryRecords() async throws {
        defer { try? UsdtRecoveryRestoreGate.complete() }
        let kept = MemoryLegacyStorage()

        // The other categories need a server, so the restore itself fails after the recovery.
        try? await restoringService(recoveryRemote(), legacyPaykit: kept.storage).performFullRestoreFromLatestBackup()

        XCTAssertFalse(UsdtRecoveryRestoreGate.isPending)
        let after = try JSONDecoder().decode(LegacyPaykitWalletBackup.self, from: XCTUnwrap(kept.data))
        XCTAssertEqual(after.paykitPaymentState, try usdtAttempts([("both", true), ("new", true)]))
    }

    private func usdtAttempts(_ attempts: [(id: String, isStarted: Bool)]) throws -> [String: JSONValue] {
        let entries = attempts.map { #"{"wallet":"w","quoteId":"\#($0.id)","paymentStarted":\#($0.isStarted)}"# }
        let json = #"{"usdt":{"attempts":[\#(entries.joined(separator: ","))],"receipts":[]}}"#
        return try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
    }

    /// Two recovery records, one of them with the v0.1 payments "both" and "new".
    private func recoveryRemote() async throws -> RecoveryRemote {
        let remote = RecoveryRemote()
        try await store(remote).persist(snapshot: "signed")
        let record = try JSONEncoder().encode(UsdtRecoveryBackupV1(
            version: 1, usdtWallet: "signed", paykitUsdtState: usdtAttempts([("both", true), ("new", true)])["usdt"]
        ))
        await remote.seed(key: "USDT_RECOVERY_V1_" + SHA256.hash(data: record).map { String(format: "%02x", $0) }.joined(), data: record)
        return remote
    }

    private lazy var usdtWallet = UsdtWalletManager(core: RestorableUsdtWallet(noPointer: .init()))

    private func restoringService(_ remote: RecoveryRemote, legacyPaykit: LegacyPaykitWalletBackup.Storage) throws -> BackupService {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        var marker: Data?
        let service = BackupService(
            defaults: defaults,
            connectionRecovery: ConnectionRecoveryService(
                owner: { .init(walletIndex: 0, network: "regtest", binding: "restored-test-wallet") },
                load: { nil }, store: { _ in }, clear: {}, defaults: defaults
            ),
            usdtRecoveryBackup: store(remote),
            legacyPaykit: legacyPaykit,
            walletRestoreGate: WalletBackupRestoreGate(load: { marker }, store: { marker = $0 }, clear: { marker = nil }),
            fetchBackup: { await remote.read($0) }
        )
        service.usdtWallet = usdtWallet
        return service
    }

    private func store(_ remote: RecoveryRemote) -> UsdtRecoveryBackupStore {
        UsdtRecoveryBackupStore(put: { try await remote.write($0, data: $1) },
                                keys: { await remote.list() }, get: { await remote.read($0) })
    }
}

private final class RestorableUsdtWallet: UsdtWallet, @unchecked Sendable {
    override func history() throws -> [UsdtTransfer] {
        []
    }

    override func restoreBackup(snapshot _: String) async throws {}
}

private actor RecoveryRemote {
    private var records: [String: Data] = [:]
    private var failAcknowledgement = false

    func seed(key: String, data: Data) {
        records[key] = data
    }

    func list() -> [String] {
        Array(records.keys)
    }

    func read(_ key: String) -> Data? {
        records[key]
    }

    func failNextAcknowledgement() {
        failAcknowledgement = true
    }

    func write(_ key: String, data: Data) throws {
        records[key] = data
        if failAcknowledgement {
            failAcknowledgement = false
            throw UsdtError.BackupUnavailable
        }
    }
}
