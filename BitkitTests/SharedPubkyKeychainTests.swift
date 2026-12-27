@testable import Bitkit
import os
import Security
import XCTest

final class SharedPubkyKeychainTests: XCTestCase {
    private static let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    private func makeSecretAndPubky() throws -> (secretKeyHex: String, pubky: String) {
        let secretKeyHex = try PubkyService.derivePubkySecretKey(mnemonic: Self.mnemonic)
        return try (secretKeyHex, SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: secretKeyHex))
    }

    func testAcceptsMatchingSecret() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        XCTAssertTrue(SharedPubkyKeychain.isValidSecret(secretKeyHex, pubky: pubky))
    }

    func testRejectsShortSecret() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        XCTAssertFalse(SharedPubkyKeychain.isValidSecret(String(secretKeyHex.dropLast(2)), pubky: pubky))
    }

    func testRejectsUppercaseSecret() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        XCTAssertFalse(SharedPubkyKeychain.isValidSecret(secretKeyHex.uppercased(), pubky: pubky))
    }

    func testRejectsNonHexSecret() throws {
        let (_, pubky) = try makeSecretAndPubky()
        XCTAssertFalse(SharedPubkyKeychain.isValidSecret(String(repeating: "z", count: 64), pubky: pubky))
    }

    func testRejectsSecretForAnotherPubky() throws {
        let (_, pubky) = try makeSecretAndPubky()
        let otherSecretKeyHex = String(repeating: "01", count: 32)
        XCTAssertNotEqual(try SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: otherSecretKeyHex), pubky)
        XCTAssertFalse(SharedPubkyKeychain.isValidSecret(otherSecretKeyHex, pubky: pubky))
    }

    private func ownRecord(_ pubky: String) -> String? {
        SharedPubkyKeychain.loadSecret(sourceApp: SharedPubkyKeychain.ownSourceApp, pubky: pubky)
    }

    /// The key goes before the records, so a record whose key was read already is out before they are removed.
    func testARemovalWaitsForTheOwnRecordThatIsBeingPublished() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        defer { SharedPubkyKeychain.removeOwn(pubky: pubky) }
        let removals: [(name: String, remove: @Sendable () -> Void)] = [
            ("the one", { SharedPubkyKeychain.removeOwn(pubky: pubky) }),
            ("all", { SharedPubkyKeychain.removeAllOwn() }),
            ("all or throw", { try? SharedPubkyKeychain.removeAllOwnOrThrow() }),
        ]
        for (name, remove) in removals {
            let key = OSAllocatedUnfairLock<String?>(initialState: secretKeyHex)
            let removing = DispatchSemaphore(value: 0)
            let removed = DispatchSemaphore(value: 0)

            try SharedPubkyKeychain.publishOwn {
                let read = key.withLock { $0 }
                DispatchQueue.global().async {
                    key.withLock { $0 = nil }
                    removing.signal()
                    remove()
                    removed.signal()
                }
                // Only once the removal runs does its wait show that it is held back.
                XCTAssertEqual(removing.wait(timeout: .now() + 10), .success, name)
                XCTAssertEqual(removed.wait(timeout: .now() + 0.2), .timedOut, name)
                return read
            }
            XCTAssertEqual(removed.wait(timeout: .now() + 10), .success, name)

            XCTAssertNil(ownRecord(pubky), name)
            try SharedPubkyKeychain.publishOwn { key.withLock { $0 } }
            XCTAssertNil(ownRecord(pubky), "\(name): no key, no record")
        }
    }

    func testTheOwnRecordStaysWhileItsKeyCantBeRead() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        defer { SharedPubkyKeychain.removeOwn(pubky: pubky) }
        var reads = 0
        let publish = {
            try SharedPubkyKeychain.publishOwn {
                reads += 1
                guard reads == 1 else { throw Bitkit.KeychainError.failedToLoad }
                return secretKeyHex
            }
        }

        try publish()
        XCTAssertEqual(ownRecord(pubky), secretKeyHex)

        XCTAssertThrowsError(try publish())
        XCTAssertEqual(ownRecord(pubky), secretKeyHex)
    }

    /// Such as one that a sign-out couldn't remove.
    func testTheOwnRecordsGoWithoutAKeyToPublish() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        defer { SharedPubkyKeychain.removeOwn(pubky: pubky) }
        for key in [nil, ""] {
            SharedPubkyKeychain.publishOwn(pubky: pubky, secretKeyHex: secretKeyHex)
            XCTAssertEqual(ownRecord(pubky), secretKeyHex)

            try SharedPubkyKeychain.publishOwn { key }

            XCTAssertTrue(SharedPubkyKeychain.isDefinitelyMissing(sourceApp: SharedPubkyKeychain.ownSourceApp, pubky: pubky))
        }
    }

    /// As after a sign-out that couldn't remove its record.
    func testPublishingAKeyLeavesNoOwnRecordOfAnotherPubky() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        let former = String(repeating: "y", count: 52)
        defer {
            SharedPubkyKeychain.removeOwn(pubky: pubky)
            SharedPubkyKeychain.removeOwn(pubky: former)
        }
        SharedPubkyKeychain.publishOwn(pubky: former, secretKeyHex: String(repeating: "01", count: 32))
        XCTAssertFalse(SharedPubkyKeychain.isDefinitelyMissing(sourceApp: SharedPubkyKeychain.ownSourceApp, pubky: former))

        try SharedPubkyKeychain.publishOwn { secretKeyHex }

        XCTAssertEqual(ownRecord(pubky), secretKeyHex)
        XCTAssertTrue(SharedPubkyKeychain.isDefinitelyMissing(sourceApp: SharedPubkyKeychain.ownSourceApp, pubky: former))
    }

    func testAKeyIsPublishedAlsoWhileAnotherRecordCantBeRemoved() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        let former = String(repeating: "y", count: 52)
        defer {
            SharedPubkyKeychain.removeOwn(pubky: pubky)
            SharedPubkyKeychain.removeOwn(pubky: former)
        }
        SharedPubkyKeychain.publishOwn(pubky: former, secretKeyHex: String(repeating: "01", count: 32))
        var refused: [String] = []

        try SharedPubkyKeychain.publishOwn(delete: { query in
            refused.append((query as NSDictionary)[kSecAttrAccount] as? String ?? "")
            return errSecInteractionNotAllowed
        }) { secretKeyHex }

        XCTAssertEqual(ownRecord(pubky), secretKeyHex)
        XCTAssertEqual(refused, ["\(SharedPubkyKeychain.ownSourceApp):\(former)"], "Never the one just published")
    }

    func testReadSecretDistinguishesMissingAndUnreadableRecords() throws {
        let (secretKeyHex, pubky) = try makeSecretAndPubky()
        let cases: [(status: OSStatus, data: Data?, expected: String?, fails: Bool)] = [
            (errSecItemNotFound, nil, nil, false),
            (errSecInteractionNotAllowed, nil, nil, true),
            (errSecSuccess, nil, nil, true),
            (errSecSuccess, Data([0xFF]), nil, true),
            (errSecSuccess, Data("invalid-key".utf8), nil, true),
            (errSecSuccess, Data(secretKeyHex.utf8), secretKeyHex, false),
            (errSecSuccess, Data(String(repeating: "01", count: 32).utf8), nil, false),
        ]
        for testCase in cases {
            let read = {
                try SharedPubkyKeychain.readSecret(sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: pubky) { query, result in
                    let query = query as NSDictionary
                    XCTAssertEqual(query[kSecAttrAccount] as? String, "\(SharedPubkyKeychain.ringSourceApp):\(pubky)")
                    result?.pointee = testCase.data as CFTypeRef?
                    return testCase.status
                }
            }
            if testCase.fails {
                XCTAssertThrowsError(try read())
            } else {
                XCTAssertEqual(try read(), testCase.expected)
            }
        }
    }

    /// Pubky Ring reads the entry of each build by this account and takes every account of the other service for a pubky made in Bitkit.
    func testASignerIdIsSharedUnderItsOwnServiceAndGoesWithTheLocalState() async {
        snapshotAppDefaultsDomain()
        SharedRingEntry.removeAll()
        defer { SharedRingEntry.removeAll() }
        let key = String(repeating: "y", count: 52)

        SharedRingEntry.signerId.share(Data(repeating: 0xAB, count: 16).hex, for: "pubky\(key)")

        XCTAssertEqual(signerIdEntry(SharedPubkyKeychain.ownSourceApp, key), String(repeating: "ab", count: 16))
        XCTAssertNotEqual(SharedRingEntry.signerId.service, SharedPubkyKeychain.service)

        await PubkyProfileManager.clearLocalAppState()

        XCTAssertNil(SharedRingEntry.signerId.shared(for: key))
    }

    func testASignerIdLeavesTheEntriesOfOtherBuildsAlone() {
        SharedRingEntry.removeAll()
        let key = String(repeating: "y", count: 52)
        let (ours, theirs) = (Data(repeating: 0xAB, count: 16), Data(repeating: 0xCD, count: 16))
        let otherBuilds = ["to.bitkit", "to.bitkit.tnet"]
        XCTAssertFalse(otherBuilds.contains(SharedPubkyKeychain.ownSourceApp))
        defer {
            SharedRingEntry.removeAll()
            otherBuilds.forEach { SecItemDelete(signerIdQuery($0, key) as CFDictionary) }
        }
        func add(_ signerId: Data, _ sourceApp: String) {
            let item = signerIdQuery(sourceApp, key).merging([kSecValueData as String: Data(signerId.hex.utf8)]) { $1 }
            XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        }
        otherBuilds.forEach { add(theirs, $0) }

        SharedRingEntry.signerId.share(theirs.hex, for: "other")
        SharedRingEntry.signerId.share(ours.hex, for: key)
        XCTAssertEqual(signerIdEntry(SharedPubkyKeychain.ownSourceApp, key), ours.hex)
        SharedRingEntry.signerId.share(Data(repeating: 0xEF, count: 16).hex, for: key)
        XCTAssertEqual(SharedRingEntry.signerId.shared(for: key), String(repeating: "ef", count: 16), "A new ID replaces the one before")
        SharedRingEntry.signerId.remove(for: key)
        XCTAssertNil(SharedRingEntry.signerId.shared(for: key))
        SharedRingEntry.signerId.share(ours.hex, for: key)
        SharedRingEntry.removeAll()

        XCTAssertNil(signerIdEntry(SharedPubkyKeychain.ownSourceApp, key))
        XCTAssertNil(SharedRingEntry.signerId.shared(for: "other"))
        for build in otherBuilds {
            XCTAssertEqual(signerIdEntry(build, key), theirs.hex, build)
        }

        SecItemDelete(signerIdQuery("to.bitkit", key) as CFDictionary)
        add(ours, "to.bitkit")
        SharedRingEntry.signerId.share(ours.hex, for: key)
        XCTAssertEqual(signerIdEntry("to.bitkit", key), ours.hex, "The released app's, also with the same ID")
        XCTAssertEqual(SharedRingEntry.signerId.shared(for: key), ours.hex)
    }

    /// Ring tells its library the name of the app with this App ID, also after it took the pubky over.
    func testTheAppIsSharedApartFromTheSignerIdAndGoesWithTheLocalState() async {
        snapshotAppDefaultsDomain()
        SharedRingEntry.removeAll()
        defer { SharedRingEntry.removeAll() }
        let key = String(repeating: "y", count: 52)
        let app = String(repeating: "ab", count: 16) + ":bitkit.to"
        SharedRingEntry.signerId.share(String(repeating: "cd", count: 16), for: key)

        SharedRingEntry.app.share(app, for: "pubky\(key)")
        SharedRingEntry.signerId.remove(for: key)

        XCTAssertEqual(SharedRingEntry.app.shared(for: key), app)
        XCTAssertNil(SharedRingEntry.signerId.shared(for: key))
        XCTAssertNotEqual(SharedRingEntry.app.service, SharedRingEntry.signerId.service)
        XCTAssertNotEqual(SharedRingEntry.app.service, SharedPubkyKeychain.service)

        await PubkyProfileManager.clearLocalAppState()

        XCTAssertNil(SharedRingEntry.app.shared(for: key))
    }

    /// Ring may read the entry at any moment, so a new ID replaces the one before without a moment with none.
    func testANewSignerIdIsWrittenIntoTheEntryThatIsThere() {
        SharedRingEntry.removeAll()
        defer { SharedRingEntry.removeAll() }
        let key = String(repeating: "y", count: 52)
        func entry() -> Data? {
            var item: AnyObject?
            let query = signerIdQuery(SharedPubkyKeychain.ownSourceApp, key).merging([kSecReturnPersistentRef as String: true]) { $1 }
            return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
        }
        SharedRingEntry.signerId.share(Data(repeating: 0xAB, count: 16).hex, for: key)
        let first = entry()

        SharedRingEntry.signerId.share(Data(repeating: 0xCD, count: 16).hex, for: key)

        XCTAssertEqual(SharedRingEntry.signerId.shared(for: key), String(repeating: "cd", count: 16))
        XCTAssertNotNil(first)
        XCTAssertEqual(entry(), first)
    }

    private func signerIdQuery(_ sourceApp: String, _ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
            kSecAttrService as String: SharedRingEntry.signerId.service, kSecAttrAccount as String: "\(sourceApp):\(key)",
        ]
    }

    private func signerIdEntry(_ sourceApp: String, _ key: String) -> String? {
        var item: AnyObject?
        let query = signerIdQuery(sourceApp, key).merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func testStrictOwnCleanupRejectsUnavailableOrMalformedEnumeration() {
        for status in [errSecInteractionNotAllowed, errSecSuccess] {
            XCTAssertThrowsError(try SharedPubkyKeychain.removeAllOwnOrThrow(copyMatching: { _, _ in status }, delete: { _ in
                XCTFail("Enumeration must succeed before deletion")
                return errSecSuccess
            }))
        }
    }

    func testStrictOwnCleanupPreservesForeignRecordsAndRequiresDeletionAcknowledgement() throws {
        let own = ["owned", "earlier"].map { "\(SharedPubkyKeychain.ownSourceApp):\($0)" }
        let foreign = "\(SharedPubkyKeychain.ringSourceApp):foreign"
        for deletionStatus in [errSecSuccess, errSecItemNotFound, errSecInteractionNotAllowed] {
            var deleted: [String] = []
            let operation = {
                try SharedPubkyKeychain.removeAllOwnOrThrow(copyMatching: { _, result in
                    result?.pointee = (own + [foreign]).map { [kSecAttrAccount as String: $0] } as CFArray
                    return errSecSuccess
                }, delete: { query in
                    deleted.append((query as NSDictionary)[kSecAttrAccount] as! String)
                    return deletionStatus
                })
            }
            if deletionStatus == errSecInteractionNotAllowed {
                XCTAssertThrowsError(try operation())
            } else {
                XCTAssertNoThrow(try operation())
            }
            XCTAssertEqual(deleted, own, "One that stays keeps no other")
        }
    }

    func testStrictOwnCleanupAcceptsOnlyConfirmedAbsence() throws {
        XCTAssertNoThrow(try SharedPubkyKeychain.removeAllOwnOrThrow(copyMatching: { _, _ in errSecItemNotFound }, delete: { _ in
            XCTFail("No owned records exist")
            return errSecSuccess
        }))
    }
}
