@testable import Bitkit
import VssRustClientFfi
import XCTest

/// Covers how the app's merge closures meet the client's blocking merge loop; the loop itself is tested in the client.
/// The test target compiles its own copy of `VssBackupClient.swift`, so the app's types are named through `Bitkit.`.
final class VssBackupClientTests: XCTestCase {
    private struct ActivityUploadFailed: Error {}

    func testAHandlerFailureReachesTheCallerAsTheClosuresOwnError() {
        let failure = Bitkit.VssBackupClient.mergeFailure(.Handler(reason: "x"), key: "METADATA", handlerFailure: ActivityUploadFailed())
        XCTAssertTrue(failure is ActivityUploadFailed)
        XCTAssertTrue(Bitkit.VssBackupClient.mergeFailure(.Conflict, key: "METADATA", handlerFailure: nil) is Bitkit.VssMergeConflict)
        XCTAssertEqual(Bitkit.VssBackupClient.mergeFailure(.Rejected, key: "METADATA", handlerFailure: nil) as? VssMergeError, .Rejected)
    }

    func testTransportFailuresAreTemporaryAndARejectedWriteIsNot() {
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(VssMergeError.Unavailable(errorDetails: "timeout")))
        XCTAssertFalse(BackupService.isTemporaryBackupFailure(VssMergeError.Read(errorDetails: "unauthorized")))
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(VssMergeError.OutcomeUnknown))
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(VssMergeError.ClientNotInitialized))
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(Bitkit.VssBackupClient.mergeFailure(.Conflict, key: "METADATA", handlerFailure: nil)))
        XCTAssertFalse(BackupService.isTemporaryBackupFailure(VssMergeError.Rejected))
    }

    func testOnlyAMergeThatCannotDecodeTheCopyWritesOverIt() {
        let decoding = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))
        XCTAssertUndecodable(Bitkit.VssMergeBridge.handlerError(for: decoding, isMerge: true))
        XCTAssertFailed(Bitkit.VssMergeBridge.handlerError(for: decoding, isMerge: false))
        XCTAssertFailed(Bitkit.VssMergeBridge.handlerError(for: CancellationError(), isMerge: true))
    }

    func testTheBridgeRunsTheClosuresAndKeepsTheirLastError() throws {
        let bridge = Bitkit.VssMergeBridge(key: "METADATA", merge: { _ in throw ActivityUploadFailed() }, build: { Data("built".utf8) })

        let built = try onClientThread { try bridge.build() }
        XCTAssertEqual(built, Data("built".utf8))
        XCTAssertNil(bridge.failure)

        XCTAssertThrowsError(try onClientThread { try bridge.merge(stored: Data()) }) {
            XCTAssertFailed($0 as? VssMergeHandlerError)
        }
        XCTAssertTrue(bridge.failure is ActivityUploadFailed)
    }

    func testACancelledMergeStopsItsClosuresWithACancellation() {
        let bridge = Bitkit.VssMergeBridge(key: "METADATA", merge: { _ in try Task.checkCancellation() }, build: nil)
        bridge.cancel()

        XCTAssertThrowsError(try onClientThread { try bridge.merge(stored: Data()) })
        XCTAssertTrue(bridge.failure is CancellationError)
    }

    func testACancelledTasksMergedCallsStartNothing() async {
        let ran = expectation(description: "a closure ran")
        ran.isInverted = true
        let client = Bitkit.VssBackupClient.shared

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await XCTAssertThrowsCancellation {
                _ = try await client.putMerged(
                    key: "METADATA", seen: Bitkit.MergedCopy(version: 0, digest: nil),
                    merge: { _ in ran.fulfill() }, build: { ran.fulfill(); return Data() }
                )
            }
            await XCTAssertThrowsCancellation {
                _ = try await client.mergeStored(key: "METADATA", seen: Bitkit.MergedCopy(version: 0, digest: nil)) { _ in ran.fulfill() }
            }
        }
        await task.value

        await fulfillment(of: [ran], timeout: 0.5)
    }

    func testCancellingARunningMergeStopsItsClosure() {
        let started = DispatchSemaphore(value: 0)
        let bridge = Bitkit.VssMergeBridge(key: "METADATA", merge: { _ in
            started.signal()
            try await Task.sleep(nanoseconds: 30_000_000_000)
        }, build: nil)
        DispatchQueue.global().async {
            started.wait()
            bridge.cancel()
        }

        XCTAssertThrowsError(try onClientThread { try bridge.merge(stored: Data()) })
        XCTAssertTrue(bridge.failure is CancellationError)
        XCTAssertTrue(bridge.isCancelled)
    }

    /// Calls the bridge the way the client does: blocking a thread outside the cooperative pool and the main thread.
    private func onClientThread<T>(_ call: @escaping () throws -> T) throws -> T {
        let result = ResultSlot<T>()
        let done = expectation(description: "client thread")
        DispatchQueue.global().async {
            result.value = Result { try call() }
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(result.value).get()
    }

    private func XCTAssertUndecodable(_ error: VssMergeHandlerError?, file: StaticString = #filePath, line: UInt = #line) {
        guard case .Undecodable = error else { return XCTFail("\(String(describing: error))", file: file, line: line) }
    }

    private func XCTAssertFailed(_ error: VssMergeHandlerError?, file: StaticString = #filePath, line: UInt = #line) {
        guard case .Failed = error else { return XCTFail("\(String(describing: error))", file: file, line: line) }
    }
}

/// Guarded, as a call still running after the wait times out writes it late.
private final class ResultSlot<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?

    var value: Result<T, Error>? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private func XCTAssertThrowsCancellation(
    _ call: () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await call()
        XCTFail("expected a cancellation", file: file, line: line)
    } catch {
        XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
    }
}
