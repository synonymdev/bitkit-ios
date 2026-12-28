@testable import Bitkit
import XCTest

@MainActor
final class ShopContactImporterTests: XCTestCase {
    private let buyer = String(repeating: "y", count: 52)
    private let seller = String(repeating: "b", count: 51) + "y"
    private let other = String(repeating: "n", count: 51) + "y"

    func testPaginationImportsHistoricalMarkersAndSkipsHandledSellersOnRescan() async throws {
        let root = "pubky://\(buyer)\(ShopContactImporter.markerPath)"
        let first = "\(root)\(seller).json"
        let second = "\(root)\(other).json"
        var cursors: [String?] = []
        var reads: [String] = []
        var saves: [[String]] = []
        let importer = ShopContactImporter(listPage: { _, cursor, limit in
            XCTAssertEqual(limit, 10)
            cursors.append(cursor)
            switch cursor {
            case nil: return [first]
            case first: return [second]
            default: return []
            }
        }, fetchFile: { uri, _ in
            reads.append(uri)
            let key = uri.contains(self.seller) ? self.seller : self.other
            return self.file(uri: uri, seller: key)
        }, saveContacts: { keys, _, current in
            let valid = await current()
            XCTAssertTrue(valid)
            saves.append(keys)
            return !keys.isEmpty
        })
        for _ in 0 ..< 4 {
            _ = try await importer.importPage(publicKey: "pubky\(buyer)") { true }
        }
        XCTAssertEqual(cursors, [nil, first, second, nil])
        XCTAssertEqual(saves.filter { !$0.isEmpty }, [["pubky\(seller)"], ["pubky\(other)"]])
        XCTAssertEqual(reads.count, 4)
    }

    func testInvalidMarkersAreReadOnceAndAMissingStorefrontCanRetry() async throws {
        let root = "pubky://\(buyer)\(ShopContactImporter.markerPath)"
        let uri = "\(root)\(seller).json"
        var marker = "{}"
        var storefrontAvailable = false
        var storefront: String?
        var saves: [[String]] = []
        var markerReads = 0
        let importer = ShopContactImporter(listPage: { _, cursor, _ in
            cursor == nil ? ["\(root)\(self.buyer).json", "pubky://\(self.other)\(ShopContactImporter.markerPath)\(self.seller).json", uri] : []
        }, fetchFile: { path, _ in
            if path == uri {
                markerReads += 1
                return Data(marker.utf8)
            }
            guard storefrontAvailable else { throw PubkyServiceError.profileNotFound }
            if let storefront {
                return Data(storefront.utf8)
            }
            return self.file(uri: path, seller: self.seller)
        }, saveContacts: { keys, _, _ in
            saves.append(keys)
            return !keys.isEmpty
        })
        for invalid in ["{}", "{\"seller\":\"\(other)\",\"completedAt\":1}", "{\"seller\":\"\(seller)\",\"completedAt\":0}"] {
            marker = invalid
            markerReads = 0
            for _ in 0 ..< 4 {
                _ = try await importer.importPage(publicKey: buyer) { true }
            }
            XCTAssertEqual(markerReads, 1, "An invalid marker isn't read again on every pass")
            importer.reset()
        }
        marker = "{\"seller\":\"\(seller)\",\"completedAt\":1}"
        _ = try await importer.importPage(publicKey: buyer) { true }
        _ = try await importer.importPage(publicKey: buyer) { true }
        XCTAssertTrue(saves.allSatisfy(\.isEmpty))
        storefrontAvailable = true
        for invalid in [
            "{}",
            "{\"schemaVersion\":2,\"recordType\":\"shop\",\"ownerPubky\":\"\(seller)\"}",
            "{\"schemaVersion\":1,\"recordType\":\"listing\",\"ownerPubky\":\"\(seller)\"}",
            "{\"schemaVersion\":1,\"recordType\":\"shop\",\"ownerPubky\":\"\(other)\"}",
        ] {
            storefront = invalid
            markerReads = 0
            for _ in 0 ..< 4 {
                let changed = try await importer.importPage(publicKey: buyer) { true }
                XCTAssertFalse(changed)
            }
            XCTAssertEqual(markerReads, 1, "Nor is that of a seller whose storefront doesn't count")
            importer.reset()
        }
        storefront = nil
        let changed = try await importer.importPage(publicKey: buyer) { true }
        XCTAssertTrue(changed)
        XCTAssertEqual(saves.last, ["pubky\(seller)"])
    }

    func testOverlappingPollsCoalesceAndResetDiscardsAReadInFlight() async throws {
        let started = expectation(description: "listing started")
        var release: CheckedContinuation<[String], Never>?
        var saves = 0
        let importer = ShopContactImporter(listPage: { _, _, _ in
            await withCheckedContinuation { release = $0; started.fulfill() }
        }, fetchFile: { _, _ in XCTFail("A reset invalidates the page"); return Data() }, saveContacts: { _, _, _ in
            saves += 1
            return true
        })
        let pending = Task { try await importer.importPage(publicKey: buyer) { true } }
        await fulfillment(of: [started], timeout: 2)
        let overlap = try await importer.importPage(publicKey: buyer) { true }
        XCTAssertFalse(overlap)
        importer.reset()
        release?.resume(returning: ["pubky://\(buyer)\(ShopContactImporter.markerPath)\(seller).json"])
        do { _ = try await pending.value; XCTFail("Reset must invalidate the page") } catch PubkyServiceError.identityChanged {}
        XCTAssertEqual(saves, 0)
        let cancelled = Task { () throws -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await importer.importPage(publicKey: buyer) { true }
        }
        do { _ = try await cancelled.value; XCTFail("Cancellation must stop new reads") } catch is CancellationError {}
    }

    func testAnImportAfterAResetRunsWhileTheCancelledOnesReadStillWaits() async throws {
        let started = expectation(description: "listing started")
        var release: CheckedContinuation<[String], Never>?
        var listings = 0
        let importer = ShopContactImporter(listPage: { _, _, _ in
            listings += 1
            guard listings == 1 else { return [] }
            return await withCheckedContinuation { release = $0; started.fulfill() }
        }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false })
        let stuck = Task { try await importer.importPage(publicKey: buyer) { true } }
        await fulfillment(of: [started], timeout: 2)

        importer.reset()
        _ = try await importer.importPage(publicKey: buyer) { true }

        XCTAssertEqual(listings, 2, "The next session's import isn't dropped behind the old read")
        release?.resume(returning: [])
        _ = try? await stuck.value
    }

    func testCommittedImportRefreshRetriesBeforeDiscoveryAfterInterruption() async throws {
        for interruptedSave in [false, true] {
            var discoveryAvailable = true
            var interrupted = false
            var writes = 0
            var refreshes = 0
            let importer = ShopContactImporter(listPage: { _, _, _ in
                guard discoveryAvailable else { throw PubkyServiceError.profileNotFound }
                return ["pubky://\(self.buyer)\(ShopContactImporter.markerPath)\(self.seller).json"]
            }, fetchFile: { uri, _ in self.file(uri: uri, seller: self.seller) }, saveContacts: { _, _, _ in
                writes += 1
                if interruptedSave, !interrupted {
                    interrupted = true
                    throw CancellationError()
                }
                return false
            })
            let refresh = {
                refreshes += 1
                if !interruptedSave, !interrupted {
                    interrupted = true
                    throw PubkyServiceError.profileNotFound
                }
            }
            do {
                _ = try await importer.importPage(publicKey: buyer, refreshContacts: refresh) { true }
                XCTFail("The interrupted attempt must fail")
            } catch is CancellationError {
                XCTAssertTrue(interruptedSave)
            } catch PubkyServiceError.profileNotFound {
                XCTAssertFalse(interruptedSave)
            }
            let before = refreshes
            discoveryAvailable = false
            do {
                _ = try await importer.importPage(publicKey: buyer, refreshContacts: refresh) { true }
                XCTFail("Discovery is offline")
            } catch PubkyServiceError.profileNotFound {}
            XCTAssertEqual(refreshes, before + 1)
            XCTAssertEqual(writes, 1)
            discoveryAvailable = true
            _ = try await importer.importPage(publicKey: buyer, refreshContacts: refresh) { true }
            XCTAssertEqual(refreshes, before + 2)
        }
    }

    func testSaveToTheWalletSkipsSavedAndBlockedSellersAndStopsForAnotherSession() async throws {
        let saved = "pubky\(seller)"
        let blocked = "pubky\(other)"
        let fresh = "pubky" + String(repeating: "r", count: 52)
        let host = RecordingContactsHost(saved: [saved], blocked: [blocked])
        let save = try ShopContactImporter.saveContacts(to: host, deleted: DeletedContacts(defaults: makeIsolatedDefaults())) {}

        let changed = try await save([saved, blocked, fresh], "pubky\(buyer)") { true }
        XCTAssertTrue(changed)
        var saves = await host.saves
        XCTAssertEqual(saves, [fresh], "A blocked seller stays blocked")

        let unchanged = try await save([saved, blocked, fresh], "pubky\(buyer)") { true }
        XCTAssertFalse(unchanged)

        let next = "pubky" + String(repeating: "q", count: 52)
        do {
            _ = try await save([next], "pubky\(buyer)") { false }
            XCTFail("A save for a session that ended must stop")
        } catch PubkyServiceError.identityChanged {}
        saves = await host.saves
        XCTAssertEqual(saves, [fresh])
    }

    func testASellerTheUserAddsAndDeletesDuringAnEarlierSaveStaysDeleted() async throws {
        let first = "pubky\(seller)"
        let second = "pubky\(other)"
        let owner = "pubky\(buyer)"
        let deleted = try DeletedContacts(defaults: makeIsolatedDefaults())
        let host = RecordingContactsHost(saved: [], blocked: [])
        await host.whenSaving(first) { try? deleted.add(second, of: owner) }

        _ = try await ShopContactImporter.saveContacts(to: host, deleted: deleted, readDeletions: {})([first, second], owner) { true }

        let saves = await host.saves
        XCTAssertEqual(saves, [first])
    }

    func testASellerDeletedOnAnotherDeviceDuringAnEarlierSaveStaysDeleted() async throws {
        let (first, second, owner) = ("pubky\(seller)", "pubky\(other)", "pubky\(buyer)")
        let deleted = try DeletedContacts(defaults: makeIsolatedDefaults())
        let host = RecordingContactsHost(saved: [], blocked: [])

        _ = try await ShopContactImporter.saveContacts(to: host, deleted: deleted, readDeletions: {
            if await host.saves == [first] {
                deleted.merge([owner: [second]])
            }
        })([first, second], owner) { true }

        let saves = await host.saves
        XCTAssertEqual(saves, [first])
    }

    func testASellerDeletedOnAnotherDeviceStaysAwayUntilThatIsKnown() async throws {
        let (sold, owner) = ("pubky\(seller)", "pubky\(buyer)")
        let deleted = try DeletedContacts(defaults: makeIsolatedDefaults())
        let host = RecordingContactsHost(saved: [], blocked: [])

        do {
            _ = try await ShopContactImporter.saveContacts(to: host, deleted: deleted) {
                throw URLError(.notConnectedToInternet)
            }([sold], owner) { true }
            XCTFail("Nothing is saved before the other device's deletions are read")
        } catch is URLError {}
        let changed = try await ShopContactImporter.saveContacts(to: host, deleted: deleted) {
            deleted.merge([owner: [sold]])
        }([sold], owner) { true }

        XCTAssertFalse(changed)
        let saves = await host.saves
        XCTAssertTrue(saves.isEmpty)
    }

    func testAnImportWithNothingNewReadsNoDeletions() async throws {
        let (sold, gone, owner) = ("pubky\(seller)", "pubky\(other)", "pubky\(buyer)")
        let deleted = try DeletedContacts(defaults: makeIsolatedDefaults())
        try deleted.add(gone, of: owner)
        let host = RecordingContactsHost(saved: [sold], blocked: [])

        let changed = try await ShopContactImporter.saveContacts(to: host, deleted: deleted) {
            XCTFail("The contact and the deleted seller need no read")
        }([sold, gone], owner) { true }

        XCTAssertFalse(changed)
    }

    func testADeletedSellerStaysAwayAfterARelaunchUntilTheUserAddsIt() async throws {
        let (owner, sold) = ("pubky\(buyer)", "pubky\(seller)")
        let defaults = try makeIsolatedDefaults()
        let host = RecordingContactsHost(saved: [], blocked: [])
        try DeletedContacts(defaults: defaults).add(seller, of: buyer)

        // Every launch lists the buyer's markers from the start.
        func launch() async throws -> Bool {
            let importer = ShopContactImporter(
                listPage: { _, _, _ in ["pubky://\(self.buyer)\(ShopContactImporter.markerPath)\(self.seller).json"] },
                fetchFile: { uri, _ in self.file(uri: uri, seller: self.seller) },
                saveContacts: ShopContactImporter.saveContacts(to: host, deleted: DeletedContacts(defaults: defaults)) {}
            )
            return try await importer.importPage(publicKey: owner) { true }
        }

        for _ in 0 ..< 2 {
            let changed = try await launch()
            XCTAssertFalse(changed)
        }
        DeletedContacts(defaults: defaults).remove(sold, of: owner)
        let changed = try await launch()
        XCTAssertTrue(changed)
        let saves = await host.saves
        XCTAssertEqual(saves, [sold])
    }

    private func file(uri: String, seller: String) -> Data {
        if uri.hasSuffix("shop.json") {
            return Data("{\"schemaVersion\":1,\"recordType\":\"shop\",\"ownerPubky\":\"\(seller)\"}".utf8)
        }
        return Data("{\"seller\":\"\(seller)\",\"completedAt\":1}".utf8)
    }
}

private actor RecordingContactsHost: PaykitContactsHost {
    private var saved: [String]
    private var blockedKeys: [String]
    private(set) var saves: [String] = []
    private var duringSave: (publicKey: String, run: @Sendable () async -> Void)?

    init(saved: [String], blocked: [String]) {
        self.saved = saved
        blockedKeys = blocked
    }

    func whenSaving(_ publicKey: String, run: @escaping @Sendable () async -> Void) {
        duringSave = (publicKey, run)
    }

    func contacts() async throws -> [PaykitContactEntry] {
        saved.map { PaykitContactEntry(publicKey: $0, hasReplyGrant: false) }
    }

    func saveContact(publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool) async throws {
        blockedKeys.removeAll { $0 == publicKey }
        saves.append(publicKey)
        saved.append(publicKey)
        if let duringSave, duringSave.publicKey == publicKey {
            await duringSave.run()
        }
    }

    func saveContactUnlessBlocked(
        publicKey: String, isDeleted: @escaping @Sendable () -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool {
        guard await isStillCurrent() else { throw PubkyServiceError.identityChanged }
        guard !isDeleted(), !blockedKeys.contains(publicKey) else { return false }
        try await saveContact(publicKey: publicKey, isStillCurrent: isStillCurrent)
        return true
    }

    func removeContact(
        publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool, willRemove: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await willRemove()
        saved.removeAll { $0 == publicKey }
    }
}
