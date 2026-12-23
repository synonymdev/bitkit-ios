@testable import Bitkit
import BitkitCore
import XCTest

/// Fixtures in `Fixtures/android-backup` are bitkit-android `BackupRepo` output, encoded by kotlinx.serialization.
final class AndroidBackupJsonTests: XCTestCase {
    func testAndroidActivityDecodesAfterNormalizing() throws {
        let data = try fixture("activity")
        XCTAssertThrowsError(try JSONDecoder().decode(ActivityBackupV1.self, from: data))

        let backup = try JSONDecoder().decode(ActivityBackupV1.self, from: AndroidBackupJson.normalized(data))

        guard case let .lightning(lightning) = backup.activities[0], case let .onchain(onchain) = backup.activities[1] else {
            return XCTFail("Unexpected activities \(backup.activities)")
        }
        XCTAssertEqual(lightning.txType, .sent)
        XCTAssertEqual(lightning.status, .succeeded)
        XCTAssertEqual(lightning.contact, "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw374y")
        XCTAssertEqual(onchain.txType, .received)
        XCTAssertNil(onchain.channelId)
        XCTAssertEqual(backup.activityTags.first?.tags, ["QA1164"])
    }

    func testAndroidBlocktankDecodesAfterNormalizing() throws {
        let data = try fixture("blocktank")
        XCTAssertThrowsError(try JSONDecoder().decode(BlocktankBackupV1.self, from: data))

        let backup = try JSONDecoder().decode(BlocktankBackupV1.self, from: AndroidBackupJson.normalized(data))

        XCTAssertEqual(backup.info?.onchain.network, .regtest)
        XCTAssertEqual(backup.orders.first?.state, .open)
        XCTAssertEqual(backup.orders.first?.state2, .executed)
        XCTAssertEqual(backup.orders.first?.channel?.state, .open)
        XCTAssertEqual(backup.cjitEntries.first?.state, .created)

        let payment = try XCTUnwrap(backup.orders.last?.payment)
        XCTAssertEqual(backup.orders.last?.state2, .paid)
        XCTAssertEqual(payment.state, .partiallyPaid)
        XCTAssertEqual(payment.state2, .refundAvailable)
        XCTAssertEqual(payment.bolt11Invoice?.state, .paid)
        XCTAssertEqual(payment.manualRefunds?.first?.state, .approved)
    }

    func testIosEnvelopePassesThroughUnchanged() throws {
        let android = try JSONDecoder().decode(ActivityBackupV1.self, from: AndroidBackupJson.normalized(fixture("activity")))
        let ios = try JSONEncoder().encode(android)

        let backup = try JSONDecoder().decode(ActivityBackupV1.self, from: AndroidBackupJson.normalized(ios))

        XCTAssertEqual(backup.activities, android.activities)
    }

    func testAndroidMetadataDecodesAsIs() throws {
        let backup = try JSONDecoder().decode(MetadataBackupV1.self, from: fixture("metadata"))

        XCTAssertEqual(backup.pubkySession?.kind, .localSeed)
        XCTAssertNil(backup.tagMetadata.first?.txId)
        XCTAssertEqual(backup.pubkyContactProfileOverrides?.values.first?.name, "Contact Wallet")
    }

    /// The same text is a test of bitkit-android, so each app reads what the other wrote.
    func testTheAddressesContactsGotReadTheSameInBothApps() throws {
        let key = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let json = #"""
        {"version":1,"createdAt":1,"transfers":[],"paykitGivenAddresses":{"\#(key)":[
          {"addressType":"nativeSegwit","receiveIndex":41,"address":"bcrt1q41"},
          {"addressType":"taproot","receiveIndex":3,"address":null},
          {"addressType":"nativeSegwit","receiveIndex":42,"address":"bcrt1q42"},
          {"addressType":"nativeSegwit","receiveIndex":7}
        ]}}
        """#
        let given = [
            PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 41, address: "bcrt1q41"),
            PaykitGivenAddress(addressType: "taproot", receiveIndex: 3, address: nil),
            PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 42, address: "bcrt1q42"),
            PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 7, address: nil),
        ]

        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: Data(json.utf8))
        let rewritten = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(payload))

        XCTAssertEqual(payload.paykitGivenAddresses, [key: given])
        XCTAssertEqual(rewritten["paykitGivenAddresses"], try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"\#(key)":[
          {"addressType":"nativeSegwit","receiveIndex":41,"address":"bcrt1q41"},
          {"addressType":"taproot","receiveIndex":3},
          {"addressType":"nativeSegwit","receiveIndex":42,"address":"bcrt1q42"},
          {"addressType":"nativeSegwit","receiveIndex":7}
        ]}
        """#.utf8)))
    }

    /// The same file is in bitkit-android's tests.
    func testTheContactsOfAMetadataBackupReadAndWriteAsAndroidDoes() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/contact-backup.json")
        let sample = try Data(contentsOf: url)
        let backup = try JSONDecoder().decode(MetadataBackupV1.self, from: sample)
        let (alice, bob) = ("pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy", "pubky1rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
        let me = "pubky5rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy"
        let profile = PubkyProfileData(
            name: "Alice", bio: "Bio", image: "pubky://image", links: [.init(label: "Site", url: "https://example.com")], tags: ["friend"]
        )

        XCTAssertEqual(backup.pubkyContactEdits, [
            "": [bob: PubkyContactEdit(profile: PubkyProfileData(name: "Bob", bio: "", image: nil, links: [], tags: []))],
            me: [alice: PubkyContactEdit(profile: profile, updatedAt: 1_793_351_854_000)],
        ])
        XCTAssertEqual(backup.pubkyRingContacts, [me: [RingContact(publicKey: alice, name: "Alice")]])
        XCTAssertEqual(backup.cache.hwActivityContacts, ["trezor:wallet:assigned": alice])
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as? NSDictionary)
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: sample) as? NSDictionary)
        for key in ["pubkyContactProfileOverrides", "pubkyContactEdits", "pubkyRingContacts", "pubkyDeletedContacts"] {
            XCTAssertEqual(written[key] as? NSDictionary, expected[key] as? NSDictionary, key)
        }
        XCTAssertEqual((written["cache"] as? NSDictionary)?["hwActivityContacts"] as? [String: String], ["trezor:wallet:assigned": alice])
    }

    func testAnUnreadableContactEntryLeavesTheOthers() throws {
        let sample = """
        {"version": 1, "createdAt": 1, "tagMetadata": [], "cache": {},
         "pubkyContactEdits": {"pubkyme": {"pubkyalice": {"profile": {"name": "Alice"}}, "pubkybob": {"updatedAt": 5}}, "pubkyother": 1},
         "pubkyRingContacts": {"pubkyme": [{"publicKey": "pubkyalice", "name": "Alice"}, {"name": "Bob"}], "pubkyother": 1}}
        """

        let backup = try JSONDecoder().decode(MetadataBackupV1.self, from: Data(sample.utf8))

        let alice = PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: [])
        XCTAssertEqual(backup.pubkyContactEdits, ["pubkyme": ["pubkyalice": PubkyContactEdit(profile: alice, updatedAt: 0)]])
        XCTAssertEqual(backup.pubkyRingContacts, ["pubkyme": [RingContact(publicKey: "pubkyalice", name: "Alice")]])
    }

    func testAndroidSettingsRestoreUnderIosKeysAndValues() throws {
        let suiteName = "AndroidBackupJsonTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = try SettingsBackupV1.decode(from: fixture("settings")).settings

        SettingsViewModel.writeRestoredSettings(settings, to: defaults)

        XCTAssertEqual(defaults.string(forKey: "addressTypesToMonitor"), "nativeSegwit,taproot")
        XCTAssertEqual(defaults.string(forKey: "selectedAddressType"), "nativeSegwit")
        XCTAssertEqual(defaults.string(forKey: "primaryDisplay"), "Fiat")
        XCTAssertEqual(defaults.string(forKey: "bitcoinDisplayUnit"), "classic")
        XCTAssertEqual(defaults.string(forKey: "defaultTransactionSpeed"), "fast")
        XCTAssertEqual(defaults.string(forKey: "coinSelectionMethod"), "manual")
        XCTAssertEqual(defaults.string(forKey: "coinSelectionAlgorithm"), "largestFirst")
    }

    func testAndroidMediumSpeedReadsAsNormal() {
        XCTAssertEqual(SettingsViewModel.iosSettingString("medium", forKey: "defaultTransactionSpeed"), "normal")
    }

    private func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/android-backup/\(name).json")
        return try Data(contentsOf: url)
    }
}
