@testable import Bitkit
import XCTest

/// Support can ask a user to install version 3.2.1 again and restore there, so what this version writes under `WALLET` has
/// to stay readable for it: no field it needs goes, and no enum gets a value it does not know.
final class WalletBackupFormatTests: XCTestCase {
    private func fixture() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/wallet-backup/wallet-3.2.1.json"))
    }

    func testAFullWalletBackupOfTheVersionWithANodeIsReadAndWrittenWithAllItsFields() throws {
        let data = try fixture()
        let backup = try JSONDecoder().decode(WalletBackupV1.self, from: data)
        XCTAssertEqual(backup.transfers.count, 6)
        let sweeps = [String(repeating: "3", count: 64): String(repeating: "c", count: 64)]
        XCTAssertEqual(TransferService.savedSweeps(in: backup.transfers), sweeps)

        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(backup))
        try assertHolds(written, JSONSerialization.jsonObject(with: data), path: "WALLET")
    }

    func testNoTransferTypeWasAdded() {
        for type in [Bitkit.TransferType.toSpending, .toSavings, .manualSetup, .forceClose, .coopClose, .sparkExit] {
            switch type {
            // A new case fails to compile here: version 3.2.1 cannot restore a backup that holds it
            case .toSpending, .toSavings, .manualSetup, .forceClose, .coopClose, .sparkExit: continue
            }
        }
    }

    private func assertHolds(_ written: Any?, _ expected: Any, path: String) throws {
        switch expected {
        case is NSNull: break
        case let expected as [String: Any]:
            let written = try XCTUnwrap(written as? [String: Any], path)
            for (key, value) in expected {
                try assertHolds(written[key], value, path: "\(path).\(key)")
            }
        case let expected as [Any]:
            let written = try XCTUnwrap(written as? [Any], path)
            XCTAssertEqual(written.count, expected.count, path)
            for (index, value) in expected.enumerated() where index < written.count {
                try assertHolds(written[index], value, path: "\(path)[\(index)]")
            }
        default:
            XCTAssertEqual(written as? NSObject, expected as? NSObject, path)
        }
    }
}
