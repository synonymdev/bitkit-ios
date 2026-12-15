@testable import Bitkit
import XCTest

@MainActor
final class HwQrUnlockViewModelTests: XCTestCase {
    func testAnUnlockRequestScannedDuringAStepShowsTheReplyThenReturnsToTheStep() async throws {
        let signer = HwQrSigner()
        let reply = ["ur:jade-pin/1-2/a", "ur:jade-pin/2-2/b"]
        let sut = HwQrUnlockViewModel(signer: signer, fetchPinReply: { _ in reply })
        let shown = Task { try await signer.showAddress("bcrt1qaddress") }
        await waitFor { signer.request != nil }
        let requestId = signer.requestId

        sut.onPinRequestScanned(Data([1]), requestId: requestId)
        await waitFor { sut.state?.reply != nil }
        XCTAssertEqual(sut.state, .init(requestId: requestId, reply: reply))

        sut.onUnlockDone()
        XCTAssertNil(sut.state)
        XCTAssertEqual(signer.request, .verifyAddress("bcrt1qaddress"))
        signer.complete(requestId: requestId)
        try await shown.value
    }

    func testAPhotoFromTheUnlockStepDecodedAfterBackIsIgnored() async throws {
        let signer = HwQrSigner()
        let sut = HwQrUnlockViewModel(signer: signer, fetchPinReply: { _ in ["ur:jade-pin/1-1/a"] })
        let shown = Task { try await signer.showAddress("bcrt1qaddress") }
        await waitFor { signer.request != nil }
        let requestId = signer.requestId
        sut.onUnlockTapped(requestId: requestId)
        sut.onUnlockDone()

        sut.onPinRequestScanned(Data([1]), requestId: requestId, fromUnlockStep: true)

        XCTAssertNil(sut.state, "Back left the unlock step, so its late scan opens nothing")
        signer.complete(requestId: requestId)
        try await shown.value
    }

    func testAReplyLandingAfterItsStepEndedIsDropped() async throws {
        let signer = HwQrSigner()
        let gate = AsyncStream<Void>.makeStream()
        let sut = HwQrUnlockViewModel(signer: signer, fetchPinReply: { _ in
            for await _ in gate.stream {
                break
            }
            return ["ur:jade-pin/1-1/a"]
        })
        let first = Task { try await signer.showAddress("bcrt1qfirst") }
        await waitFor { signer.request != nil }
        let firstId = signer.requestId

        sut.onPinRequestScanned(Data([1]), requestId: firstId)
        signer.complete(requestId: firstId)
        try await first.value
        let next = Task { try await signer.showAddress("bcrt1qnext") }
        await waitFor { signer.request != nil }
        gate.continuation.yield()
        try await Task.sleep(for: .milliseconds(100))

        // The stale fetch never turned into a reply, and the next step shows as itself.
        XCTAssertEqual(sut.state, .init(requestId: firstId, isFetching: true))
        XCTAssertNotEqual(sut.state?.requestId, signer.requestId)
        signer.complete(requestId: signer.requestId)
        try await next.value
    }

    func testAFailedReplyShowsTheErrorAndANewScanRetries() async throws {
        let signer = HwQrSigner()
        var attempts = 0
        let sut = HwQrUnlockViewModel(signer: signer, fetchPinReply: { @MainActor _ in
            attempts += 1
            if attempts == 1 {
                throw URLError(.notConnectedToInternet)
            }
            return ["ur:jade-pin/1-1/a"]
        })
        let shown = Task { try await signer.showAddress("bcrt1qaddress") }
        await waitFor { signer.request != nil }
        let requestId = signer.requestId

        sut.onPinRequestScanned(Data([1]), requestId: requestId)
        await waitFor { sut.state?.showsError == true }
        XCTAssertEqual(sut.state, .init(requestId: requestId, showsError: true))

        sut.onPinRequestScanned(Data([1]), requestId: requestId)
        await waitFor { sut.state?.reply != nil }
        XCTAssertEqual(sut.state, .init(requestId: requestId, reply: ["ur:jade-pin/1-1/a"]))
        signer.complete(requestId: requestId)
        try await shown.value
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
