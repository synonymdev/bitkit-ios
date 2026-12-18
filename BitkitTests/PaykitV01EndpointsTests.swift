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

    func testARestoredIdentityRemovesItsEndpointsOnceAndRetriesAFailure() async throws {
        struct Offline: Error {}
        let defaults = try XCTUnwrap(UserDefaults(suiteName: #function))
        defaults.removePersistentDomain(forName: #function)
        let identity = "pubky" + String(repeating: "y", count: 52)
        let other = "pubky" + String(repeating: "b", count: 52)
        let homeserver = Homeserver()

        await PaykitV01Endpoints.removeOnce(identity: identity, defaults: defaults) { _ in throw Offline() }
        await PaykitV01Endpoints.removeOnce(identity: identity, defaults: defaults) { await homeserver.delete($0) }
        await PaykitV01Endpoints.removeOnce(identity: identity, defaults: defaults) { await homeserver.delete($0) }
        await PaykitV01Endpoints.removeOnce(identity: other, defaults: defaults) { await homeserver.delete($0) }

        let removals = await homeserver.deleted
        XCTAssertEqual(removals, [identity, other], "A failed removal runs again, a done one never does, and each identity has its own")
    }
}
