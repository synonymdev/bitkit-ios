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

        sut.complete()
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

        sut.complete()
        sut.complete()

        try await shown.value
        XCTAssertNil(sut.request)
    }

    private func waitForRequest(_ sut: HwQrSigner) async {
        for _ in 0 ..< 100 where sut.request == nil {
            await Task.yield()
        }
    }
}
