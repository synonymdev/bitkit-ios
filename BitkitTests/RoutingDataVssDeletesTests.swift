@testable import Bitkit
import VssRustClientFfi
import XCTest

final class RoutingDataVssDeletesTests: XCTestCase {
    private actor Recorder {
        private(set) var deletes: [(key: String, isDefaultNamespace: Bool)] = []

        func record(_ key: String, _ namespace: LdkNamespace) {
            let isDefault = if case .default = namespace {
                true
            } else {
                false
            }
            deletes.append((key, isDefault))
        }
    }

    func testTheRoutingDataKeysAreLdkNodesGraphAndScorer() {
        XCTAssertEqual(VssBackupClient.ldkNetworkGraphKey, "network_graph")
        XCTAssertEqual(VssBackupClient.ldkScorerKey, "scorer")
        // The manual reset also deletes the former external scores cache.
        XCTAssertEqual(VssBackupClient.ldkScorerKeys, ["scorer", "external_pathfinding_scores_cache"])
        XCTAssertEqual(VssBackupClient.ldkSchemaVersionKey, "vss_schema_version")
    }

    func testEachKeyIsDeletedOnceInTheDefaultNamespace() async throws {
        let recorder = Recorder()
        let keys = [VssBackupClient.ldkNetworkGraphKey, VssBackupClient.ldkScorerKey]

        try await VssBackupClient.deleteLdkDefaultKeys(keys) { key, namespace in
            await recorder.record(key, namespace)
            // A key that was already missing.
            return false
        }

        let deletes = await recorder.deletes
        XCTAssertEqual(deletes.map(\.key), ["network_graph", "scorer"])
        XCTAssertTrue(deletes.allSatisfy(\.isDefaultNamespace))
    }

    func testACancelledCleanupSendsNoDelete() async {
        let recorder = Recorder()
        let cleanup = Task {
            // Cancelled before it deletes: the caller gave up, and the node may be built by now.
            while !Task.isCancelled {
                await Task.yield()
            }
            try await VssBackupClient.deleteLdkDefaultKeys(VssBackupClient.ldkScorerKeys) { key, namespace in
                await recorder.record(key, namespace)
                return true
            }
        }
        cleanup.cancel()

        let result = await cleanup.result
        let deletes = await recorder.deletes

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(deletes.isEmpty)
    }

    func testACancellationBetweenTwoDeletesStopsBeforeTheSecond() async {
        let recorder = Recorder()
        let cleanup = Task {
            try await VssBackupClient.deleteLdkDefaultKeys(VssBackupClient.ldkScorerKeys) { key, namespace in
                await recorder.record(key, namespace)
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }

        _ = await cleanup.result
        let deletes = await recorder.deletes

        XCTAssertEqual(deletes.map(\.key), ["scorer"])
    }

    func testAFailedDeleteStopsTheRest() async {
        struct DeleteFailed: Error {}
        let recorder = Recorder()

        do {
            try await VssBackupClient.deleteLdkDefaultKeys(VssBackupClient.ldkScorerKeys) { key, namespace in
                await recorder.record(key, namespace)
                throw DeleteFailed()
            }
            XCTFail("Expected the delete error")
        } catch {
            XCTAssertTrue(error is DeleteFailed)
        }
        let deletes = await recorder.deletes
        XCTAssertEqual(deletes.map(\.key), ["scorer"])
    }
}
