@testable import Bitkit
import XCTest

/// ldk-node's data has the store id of the app's backups, so the app deletes only keys it names.
final class VssDeletableKeysTests: XCTestCase {
    func testDeleteAllDeletesExactlyTheNamedKeys() async throws {
        var deleted: [String] = []

        try await Bitkit.VssBackupClient.deleteAllAppKeys {
            deleted.append($0)
            // A key that was already missing does not end it.
            return false
        }

        XCTAssertEqual(
            deleted, ["ACTIVITY", "WALLET", "USDT_RECOVERY", "SETTINGS", "WIDGETS", "METADATA", "SPARK_EXIT", "BLOCKTANK"]
        )
    }

    func testEveryBackupOfTheAppCanBeDeleted() {
        let backups = BackupCategory.allCases.filter { $0 != .lightningConnections }.map(\.rawValue)
        XCTAssertEqual(Set(Bitkit.VssBackupClient.deletableAppKeys), Set(backups + [BackupService.blocktankBackupKey]))
    }

    func testAnyOtherKeyIsRefusedBeforeTheClientIsAsked() async {
        let others = [
            "manager", "monitors", "network_graph", "scorer", "vss_schema_version", "LIGHTNING_CONNECTIONS", "wallet", "",
            UsdtRecoveryBackupStore.prefix + "V1_0", BackupService.sparkExitRejectedKey, BackupService.sparkExitRejectedKey + "_0",
        ]
        for key in others {
            do {
                _ = try await Bitkit.VssBackupClient.shared.deleteKey(key)
                XCTFail("\(key) was not refused")
            } catch {
                XCTAssertEqual((error as? Bitkit.VssKeyNotDeletableError)?.key, key)
            }
        }
    }
}
