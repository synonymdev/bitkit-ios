@testable import Bitkit
import BitkitCore
import XCTest

final class PaykitV01EndpointsTests: XCTestCase {
    private actor Homeserver {
        var deleted: [String] = []
        func delete(_ path: String) {
            deleted.append(path)
        }
    }

    func testOnlyTheV01EndpointFilesAreDeleted() async throws {
        let homeserver = Homeserver()
        let owner = "pubky://abc"
        let app = "/pub/paykit/v0/apps/bitkit/endpoints/"
        let root = "/pub/paykit/v0/"
        let session = PaykitV01Endpoints.Session(
            list: { dir, _ in
                switch dir {
                case app: ["\(owner)\(app)onchain", "\(owner)\(app)lightning"]
                case root: [
                        "\(owner)\(root)app-registry.json", "\(owner)\(root)apps/bitkit/endpoints/onchain", "\(owner)\(root)btc-onchain",
                        "\(owner)\(root)private/slot", "\(owner)\(root)shared-state.bin", "\(owner)\(root)shared-state-writes/a",
                    ]
                default: []
                }
            },
            delete: { await homeserver.delete($0) }
        )

        try await PaykitV01Endpoints.remove(session: session, isCurrent: { true })

        let deleted = await homeserver.deleted
        XCTAssertEqual(
            deleted, ["\(app)onchain", "\(app)lightning", "\(root)btc-onchain"],
            "The app folder's endpoints and the older flat ones go; the registry, shared state and private data stay"
        )
    }

    func testAFailedDeleteLeavesTheOthersGoingAndAFileAlreadyGoneIsDone() async throws {
        struct Dropped: Error {}
        let homeserver = Homeserver()
        let dir = "/pub/paykit/v0/apps/bitkit/endpoints/"
        let session = PaykitV01Endpoints.Session(
            list: { listed, _ in
                guard listed == dir else { throw PubkyError.FetchFailed(reason: "404 Not Found") }
                return ["pubky://abc\(dir)gone", "pubky://abc\(dir)failing", "pubky://abc\(dir)onchain"]
            },
            delete: { path in
                if path.hasSuffix("gone") {
                    throw PubkyError.WriteFailed(reason: "delete failed: Request failed: Server responded with an error: 404 Not Found - Not Found")
                }
                if path.hasSuffix("failing") {
                    throw Dropped()
                }
                await homeserver.delete(path)
            }
        )

        do {
            try await PaykitV01Endpoints.remove(session: session, isCurrent: { true })
            XCTFail("The failed delete is reported")
        } catch is Dropped {}

        let deleted = await homeserver.deleted
        XCTAssertEqual(deleted, ["\(dir)onchain"], "The files after a failed one are still deleted")
    }

    func testAMissingEndpointsDirectoryIsNothingToRemove() async throws {
        let session = PaykitV01Endpoints.Session(
            list: { _, _ in throw PubkyError.FetchFailed(reason: "404 Not Found") },
            delete: { _ in XCTFail("Nothing is listed, so nothing is deleted") }
        )

        try await PaykitV01Endpoints.remove(session: session, isCurrent: { true })
    }

    func testAFolderLongerThanOneListingIsReadPageByPage() async throws {
        let homeserver = Homeserver()
        let dir = "/pub/paykit/v0/apps/bitkit/endpoints/"
        let files = (0 ..< Int(PaykitV01Endpoints.pageSize) + 1).map { "pubky://abc\(dir)method-\($0)" }
        let session = PaykitV01Endpoints.Session(
            list: { listed, cursor in
                guard listed == dir else { return [] }
                let start = cursor.flatMap { files.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                return Array(files[start...].prefix(Int(PaykitV01Endpoints.pageSize)))
            },
            delete: { await homeserver.delete($0) }
        )

        try await PaykitV01Endpoints.remove(session: session, isCurrent: { true })

        let deleted = await homeserver.deleted
        XCTAssertEqual(deleted.count, files.count, "The file on the second page goes too")
    }

    func testTheUpdatesIdentityHasItsEndpointsRemovedOnceAndAFailureIsRetried() async throws {
        struct Offline: Error {}
        let defaults = try makeIsolatedDefaults()
        let identity = "pubky" + String(repeating: "y", count: 52)
        let other = "pubky" + String(repeating: "b", count: 52)
        let homeserver = Homeserver()

        await PaykitV01Endpoints.removeOnce(identity: identity, isPaykitAvailable: true, defaults: defaults) { await homeserver.delete($0) }
        let unowed = await homeserver.deleted
        XCTAssertEqual(unowed, [], "Without the update's mark, no identity's endpoints are removed")

        defaults.set(true, forKey: PaykitV01Endpoints.owedKey)
        await PaykitV01Endpoints.removeOnce(identity: identity, isPaykitAvailable: true, defaults: defaults) { _ in throw Offline() }
        PaykitV01Endpoints.dropUnnamedOwedRemoval(defaults: defaults)
        await PaykitV01Endpoints.removeOnce(identity: other, isPaykitAvailable: true, defaults: defaults) { await homeserver.delete($0) }
        await PaykitV01Endpoints.removeOnce(identity: identity, isPaykitAvailable: true, defaults: defaults) { await homeserver.delete($0) }
        await PaykitV01Endpoints.removeOnce(identity: identity, isPaykitAvailable: true, defaults: defaults) { await homeserver.delete($0) }
        let removals = await homeserver.deleted
        XCTAssertEqual(
            removals, [identity],
            "The first restore names the identity, whose failed removal runs again through a session change; a done one never does"
        )

        defaults.set(true, forKey: PaykitV01Endpoints.owedKey)
        PaykitV01Endpoints.dropUnnamedOwedRemoval(defaults: defaults)
        await PaykitV01Endpoints.removeOnce(identity: other, isPaykitAvailable: true, defaults: defaults) { await homeserver.delete($0) }
        let afterChange = await homeserver.deleted
        XCTAssertEqual(afterChange, [identity], "A session change before any restore named an identity drops the removal")
    }

    func testTheEndpointsStayUntilAPaykitWalletCanOpenAndThenGoOnce() async throws {
        let defaults = try makeIsolatedDefaults()
        let identity = "pubky" + String(repeating: "y", count: 52)
        let homeserver = Homeserver()
        defaults.set(true, forKey: PaykitV01Endpoints.owedKey)

        let launches: [(isPaykitAvailable: Bool, removals: [String])] = [
            (false, []), (false, []), (true, [identity]), (true, [identity]),
        ]
        for (index, launch) in launches.enumerated() {
            await PaykitV01Endpoints.removeOnce(identity: identity, isPaykitAvailable: launch.isPaykitAvailable, defaults: defaults) {
                await homeserver.delete($0)
            }
            // A sign-in between two launches.
            PaykitV01Endpoints.dropUnnamedOwedRemoval(defaults: defaults)

            let removals = await homeserver.deleted
            XCTAssertEqual(removals, launch.removals, "Launch \(index)")
        }
    }

    func testOnlyARemovalTheUserAskedForIn32GoesWithoutAPaykitWallet() async throws {
        let identity = "pubky" + String(repeating: "y", count: 52)
        // 3.2 also marked endpoints it still had to publish.
        for (shares, isPending, isAskedFor) in [(false, true, true), (true, true, false), (false, false, false)] {
            // Migration 4 switches sharing off.
            for version in [3, 5] {
                let name = "version \(version), shares \(shares), pending \(isPending)"
                let defaults = try makeIsolatedDefaults("\(#function) \(name)")
                defaults.set(version, forKey: AppDataMigrations.versionKey)
                defaults.set(shares, forKey: AppDataMigrations.publicPaykitPublishingEnabledKey)
                defaults.set(isPending, forKey: AppDataMigrations.publicPaykitCleanupPendingKey)
                AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { true })

                let homeserver = Homeserver()
                for _ in 0 ..< 2 {
                    await PaykitV01Endpoints.removeOnce(identity: identity, isPaykitAvailable: false, defaults: defaults) {
                        await homeserver.delete($0)
                    }
                }
                let removals = await homeserver.deleted
                XCTAssertEqual(removals, isAskedFor ? [identity] : [], name)
                XCTAssertEqual(
                    PaykitV01Endpoints.claimOwedRemoval(identity: identity, isPaykitAvailable: true, defaults: defaults),
                    isAskedFor ? nil : identity, "\(name): once a Paykit wallet can open"
                )
            }
        }
    }

    func testARestoreNamesTheOwedIdentityAtOnceAndARemovalBeforeASignOutSettlesIt() throws {
        let defaults = try makeIsolatedDefaults()
        let identity = "pubky" + String(repeating: "y", count: 52)
        let other = "pubky" + String(repeating: "b", count: 52)
        defaults.set(true, forKey: PaykitV01Endpoints.owedKey)

        XCTAssertEqual(PaykitV01Endpoints.claimOwedRemoval(identity: identity, isPaykitAvailable: true, defaults: defaults), identity)
        // A sign-out right after the restore, before the removal ran, keeps it owed for that identity.
        PaykitV01Endpoints.dropUnnamedOwedRemoval(defaults: defaults)
        XCTAssertNil(PaykitV01Endpoints.claimOwedRemoval(identity: other, isPaykitAvailable: true, defaults: defaults))

        PaykitV01Endpoints.settleOwedRemoval(removedFor: other, defaults: defaults)
        XCTAssertEqual(
            PaykitV01Endpoints.claimOwedRemoval(identity: identity, isPaykitAvailable: true, defaults: defaults), identity,
            "Another identity's removal settles nothing"
        )
        PaykitV01Endpoints.settleOwedRemoval(removedFor: identity, defaults: defaults)
        XCTAssertNil(
            PaykitV01Endpoints.claimOwedRemoval(identity: identity, isPaykitAvailable: true, defaults: defaults),
            "A later session of it removes nothing"
        )
    }

    /// Both lists change in one step, whoever else changes them.
    func testARemovalThatEndsKeepsThoseOwedMeanwhile() throws {
        nonisolated(unsafe) let defaults = try makeIsolatedDefaults()
        func identities(_ group: UInt8) -> [String] {
            (0 ..< 200).map { "pubky" + PubkyPublicKeyFormat.zBase32(Data([group, UInt8($0)]) + Data(count: 30)) }
        }
        let (ending, leaving, automatic) = (identities(1), identities(2), identities(3))
        ending.forEach { PaykitV01Endpoints.askForRemoval(identity: $0, defaults: defaults) }
        defaults.set(automatic, forKey: PaykitV01Endpoints.owedIdentitiesKey)

        DispatchQueue.concurrentPerform(iterations: 3 * ending.count) { index in
            let number = index / 3
            switch index % 3 {
            case 0: PaykitV01Endpoints.settleOwedRemoval(removedFor: ending[number], defaults: defaults)
            case 1: PaykitV01Endpoints.askForRemoval(identity: leaving[number], defaults: defaults)
            default:
                guard number.isMultiple(of: 2) else { break }
                PaykitV01Endpoints.settleOwedRemoval(removedFor: automatic[number], defaults: defaults)
            }
        }

        func owed(isPaykitAvailable: Bool) -> [String] {
            (ending + leaving + automatic).filter {
                PaykitV01Endpoints.claimOwedRemoval(identity: $0, isPaykitAvailable: isPaykitAvailable, defaults: defaults) != nil
            }
        }
        XCTAssertEqual(owed(isPaykitAvailable: false), leaving)
        XCTAssertEqual(owed(isPaykitAvailable: true), leaving + automatic.indices.filter { !$0.isMultiple(of: 2) }.map { automatic[$0] })
    }

    func testAPageThatFailsStillLeavesThePagesBeforeItDeleted() async throws {
        struct Dropped: Error {}
        for failure in [PubkyError.FetchFailed(reason: "404 Not Found") as Error, Dropped()] {
            let homeserver = Homeserver()
            let dir = "/pub/paykit/v0/apps/bitkit/endpoints/"
            let first = (0 ..< Int(PaykitV01Endpoints.pageSize)).map { "pubky://abc\(dir)method-\($0)" }
            let session = PaykitV01Endpoints.Session(
                list: { listed, cursor in
                    guard listed == dir else { return [] }
                    guard cursor == nil else { throw failure }
                    return first
                },
                delete: { await homeserver.delete($0) }
            )

            do {
                try await PaykitV01Endpoints.remove(session: session, isCurrent: { true })
                XCTAssertTrue(failure is PubkyError, "Only a failure other than a missing page is reported")
            } catch is Dropped {}

            let deleted = await homeserver.deleted
            XCTAssertEqual(deleted.count, first.count, "The first page's files are deleted: \(failure)")
        }
    }
}
