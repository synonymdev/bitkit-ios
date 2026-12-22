@testable import Bitkit
import XCTest

final class PaykitRingWalletTests: XCTestCase {
    private static let pubky = "pubky" + String(repeating: "y", count: 52)
    private static let otherPubky = "pubky" + String(repeating: "b", count: 52)

    func testOnlyAnEnrollmentRingApprovedForThePubkyOpens() {
        let approved = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: Self.pubky, scopes: "pay",
            ringSession: "session"
        )
        func opens(_ marker: PaykitEnrollmentState?, databaseExists: Bool = true) -> Bool {
            PaykitRingWallet.enrollment(of: Self.pubky, marker: marker, databaseExists: databaseExists, scopes: "pay") != nil
        }
        func changed(_ change: (inout PaykitEnrollmentState) -> Void) -> PaykitEnrollmentState {
            var marker = approved
            change(&marker)
            return marker
        }

        XCTAssertTrue(opens(approved))
        XCTAssertFalse(opens(nil))
        XCTAssertFalse(opens(approved, databaseExists: false))
        XCTAssertFalse(opens(changed { $0.identity = Self.otherPubky }))
        XCTAssertFalse(opens(changed { $0.scopes = "other" }))
        XCTAssertFalse(opens(changed { $0.appId = nil }))
        XCTAssertFalse(opens(changed { $0.ringSession = nil }), "An enrollment Bitkit approved itself")
    }

    func testTheApprovedStoreReplacesTheOldOneOnce() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-ring-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (pending, storage) = (root.appendingPathComponent("pending"), root.appendingPathComponent("paykit"))
        for (directory, content) in [(pending, "new"), (storage, "old")] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: directory.appendingPathComponent("file"))
        }

        for _ in 0 ..< 2 {
            try PaykitRingWallet.adoptStore(from: pending, to: storage)
            XCTAssertEqual(try Data(contentsOf: storage.appendingPathComponent("file")), Data("new".utf8))
            XCTAssertFalse(fileManager.fileExists(atPath: pending.path))
        }
    }
}
