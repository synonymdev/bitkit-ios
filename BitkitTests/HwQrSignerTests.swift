@testable import Bitkit
import BitkitCore
import XCTest

@MainActor
final class HwQrSignerTests: XCTestCase {
    func testAddressRequestShowsUntilCompleted() async throws {
        let sut = HwQrSigner()

        let shown = Task { try await sut.showAddress("bcrt1qaddress") }
        await waitForRequest(sut)
        XCTAssertEqual(sut.request, .verifyAddress("bcrt1qaddress"))

        sut.complete(requestId: sut.requestId)
        try await shown.value
        XCTAssertNil(sut.request)
    }

    func testCancelEndsTheOpenRequestAndTheOneWaiting() async {
        let sut = HwQrSigner()
        let first = Task { try await sut.showAddress("first") }
        await waitForRequest(sut)
        let second = Task { try await sut.showAddress("second") }
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        sut.cancel()

        for task in [first, second] {
            do {
                try await task.value
                XCTFail("A cancelled request must throw")
            } catch {
                XCTAssertEqual(error as? JadeError, .UserCancelled)
            }
        }
        XCTAssertNil(sut.request)
    }

    func testASecondCompletionIsIgnored() async throws {
        let sut = HwQrSigner()
        let shown = Task { try await sut.showAddress("bcrt1qaddress") }
        await waitForRequest(sut)

        let id = sut.requestId
        sut.complete(requestId: id)
        sut.complete(requestId: id)

        try await shown.value
        XCTAssertNil(sut.request)
    }

    func testAScanForAnEndedRequestLeavesTheNextOneOpen() async throws {
        let sut = HwQrSigner()
        let first = Task { try await sut.showAddress("first") }
        await waitForRequest(sut)
        let staleId = sut.requestId
        sut.cancel()
        _ = try? await first.value

        let second = Task { try await sut.showAddress("second") }
        await waitForRequest(sut)
        sut.complete(requestId: staleId)

        XCTAssertEqual(sut.request, .verifyAddress("second"))
        sut.complete(requestId: sut.requestId)
        try await second.value
    }

    func testCancellingAQueuedCallerLeavesTheOpenRequest() async throws {
        let sut = HwQrSigner()
        let first = Task { try await sut.showAddress("first") }
        await waitForRequest(sut)
        let queued = Task { try await sut.showAddress("queued") }
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        queued.cancel()

        do {
            try await queued.value
            XCTFail("A cancelled queued request must throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(sut.request, .verifyAddress("first"))
        sut.complete(requestId: sut.requestId)
        try await first.value
        XCTAssertNil(sut.request)
    }

    private func waitForRequest(_ sut: HwQrSigner) async {
        for _ in 0 ..< 100 where sut.request == nil {
            await Task.yield()
        }
    }
}
