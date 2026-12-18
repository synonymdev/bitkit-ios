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
        let session = PaykitV01Endpoints.Session(
            list: { dir in
                XCTAssertEqual(dir, PaykitV01Endpoints.path)
                return ["\(owner)\(dir)onchain", "\(owner)\(dir)lightning", "\(owner)\(dir)nested/"]
            },
            delete: { await homeserver.delete($0) }
        )

        try await PaykitV01Endpoints.remove(session: session, isCurrent: { true })

        let deleted = await homeserver.deleted
        XCTAssertEqual(deleted, ["\(PaykitV01Endpoints.path)onchain", "\(PaykitV01Endpoints.path)lightning"])
    }

    func testAMissingEndpointsDirectoryIsNothingToRemove() async throws {
        let session = PaykitV01Endpoints.Session(
            list: { _ in throw PubkyError.FetchFailed(reason: "404 Not Found") },
            delete: { _ in XCTFail("Nothing is listed, so nothing is deleted") }
        )

        try await PaykitV01Endpoints.remove(session: session, isCurrent: { true })
    }
}
