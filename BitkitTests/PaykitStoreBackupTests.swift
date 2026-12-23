@testable import Bitkit
import XCTest

final class PaykitStoreBackupTests: XCTestCase {
    private let identity = Data(repeating: 0xAB, count: 32)
    private let app = Data(repeating: 0xC1, count: 16)

    private func store(app: Data? = nil, _ generation: UInt64, _ sequence: UInt64, data: Data = Data([1])) -> PaykitStoreBackup.Store {
        PaykitStoreBackup.Store(appId: app ?? self.app, cursor: .init(generation: generation, sequence: sequence), data: data)
    }

    func testTheStoredCopyHasTheFormatBothAppsShare() throws {
        var backup = PaykitStoreBackup()
        try backup.set(store(2, 57, data: Data([0xFF, 0xFE, 0xFD, 0xFC])), of: identity, at: Date(timeIntervalSince1970: 1_798_000_000))

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: backup.encoded()) as? NSDictionary)

        XCTAssertEqual(json, [
            "version": 1,
            "createdAt": 1_798_000_000_000,
            "stores": [
                String(repeating: "ab", count: 32): [
                    "appId": String(repeating: "c1", count: 16), "generation": 2, "sequence": 57, "data": "//79/A==",
                ],
            ],
        ] as NSDictionary)
        XCTAssertEqual(try PaykitStoreBackup(stored: backup.encoded()), backup)
    }

    func testACopyThatCannotBeReadCountsAsEmptyAndANewerOneIsRefused() throws {
        for unreadable in ["", "no json", "{}", #"{"version":1}"#, #"{"version":1,"createdAt":1,"stores":{"ab":{"appId":"c1"}}}"#] {
            XCTAssertNil(try PaykitStoreBackup(stored: Data(unreadable.utf8)).store(of: identity), unreadable)
        }
        XCTAssertThrowsError(try PaykitStoreBackup(stored: Data(#"{"version":2,"apps":[]}"#.utf8))) {
            guard case PaykitStoreBackup.Refusal.newerVersion = $0 else { return XCTFail("\($0)") }
        }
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

    func testACopyTheServerWouldRefuseIsNotEncoded() throws {
        var backup = PaykitStoreBackup()
        try backup.set(store(1, 1, data: Data(count: PaykitStoreBackup.maxSize * 3 / 4)), of: identity)

        XCTAssertThrowsError(try backup.encoded()) {
            guard case PaykitStoreBackup.Refusal.tooLarge = $0 else { return XCTFail("\($0)") }
        }
    }
}
