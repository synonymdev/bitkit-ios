@testable import Bitkit
import Combine
import os
import SwiftUI
import XCTest

/// What sending a payment request or proposing a subscription does before its order is saved, and after.
@MainActor
final class PaykitRequestSendTests: XCTestCase {
    private let offline = CurrentValueSubject<Bool, Never>(false)

    private var connection: AnyPublisher<Bool, Never> {
        offline.eraseToAnyPublisher()
    }

    /// Answers late whether or not anybody still waits, as the node does without a network.
    private static func late(_ delay: TimeInterval = 2) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { continuation.resume(returning: "late") }
        }
    }

    private func assertNotSent(
        _ message: String, _ note: String = "", file: StaticString = #filePath, line: UInt = #line, _ run: () async throws -> some Any
    ) async {
        let start = ContinuousClock.now
        do {
            _ = try await run()
            XCTFail("Sent \(note)", file: file, line: line)
        } catch {
            XCTAssertEqual(AppViewModel.toastDescription(for: error), t(message), note, file: file, line: line)
            XCTAssertFalse(PaykitRequestsError.isQuietEnd(error, isShown: true), note, file: file, line: line)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1.5), note, file: file, line: line)
    }

    func testWithoutANetworkNothingStartsAndTheUserReadsWhy() async {
        offline.value = true
        var starts = 0

        await assertNotSent("hardware__send_broadcast_failed_text") {
            try await PaykitRequestSend().run(offline: connection) { starts += 1 }
        }

        XCTAssertEqual(starts, 0, "No invoice or address is made for it")
    }

    func testAConnectionLostBeforeTheSaveEndsItAtOnce() async {
        let send = PaykitRequestSend()
        let offline = offline
        let saves = OSAllocatedUnfairLock(initialState: 0)
        let ended = expectation(description: "The work goes on until its answer comes")

        await assertNotSent("hardware__send_broadcast_failed_text") {
            try await send.run(offline: connection) {
                defer { ended.fulfill() }
                offline.value = true
                _ = await Self.late(0.3)
                try send.save { saves.withLock { $0 += 1 } }
            }
        }

        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(saves.withLock { $0 }, 0, "What is ready later isn't used")
    }

    func testAllWaysToPayShareOneLimit() async {
        XCTAssertEqual(PaykitRequestSend.limit, .seconds(10))
        let made = OSAllocatedUnfairLock(initialState: [String]())
        let make: @Sendable (String) async -> String = { way in
            made.withLock { $0.append(way) }
            return await Self.late(0.2)
        }

        await assertNotSent("other__try_again") {
            try await PaykitRequestSend().run(within: .milliseconds(300), offline: connection) {
                try await PaymentRequestEndpoints.build(
                    sats: 1000, note: "", expiresAt: .distantFuture, rails: [.spending, .savings, .usdt],
                    invoice: { _, _, _ in await make("invoice") }, address: { await make("address") }, usdtAddress: { await make("usdt") }
                )
            }
        }

        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(made.withLock { $0 }.contains("usdt"), "Nothing more is made once it ended")
    }

    func testAnyWayToPayThatIsntMadeInTimeEndsIt() async {
        for rail in PaykitPaymentOption.allCases {
            await assertNotSent("other__try_again", "\(rail)") {
                try await PaykitRequestSend().run(within: .milliseconds(50), offline: connection) {
                    try await PaymentRequestEndpoints.build(
                        sats: 1000, note: "", expiresAt: .distantFuture, rails: [rail],
                        invoice: { _, _, _ in await Self.late() }, address: { await Self.late() }, usdtAddress: { await Self.late() }
                    )
                }
            }
        }
    }

    func testAUserWhoLeavesBeforeTheSaveEndsItWithoutAMessage() async throws {
        var send: PaykitRequestSend? = PaykitRequestSend()
        let shown = Binding(get: { send }, set: { send = $0 })
        let running = try XCTUnwrap(send)
        var isSaved = false

        let result = await Task {
            try await running.run(offline: connection) {
                shown.leave()
                try running.save { isSaved = true }
            }
        }.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue(PaykitRequestsError.isQuietEnd($0, isShown: true), "\($0)") }
        XCTAssertFalse(isSaved)
        XCTAssertNil(send, "The button is free again")
    }

    func testNothingEndsItOnceItIsSaved() async throws {
        var send: PaykitRequestSend? = PaykitRequestSend()
        let shown = Binding(get: { send }, set: { send = $0 })
        let running = try XCTUnwrap(send)
        let offline = offline

        let answer = try await running.run(within: .milliseconds(100), offline: connection) {
            try running.save {}
            shown.leave()
            offline.value = true
            return await Self.late(0.3)
        }

        XCTAssertEqual(answer, "late")
        XCTAssertFalse(running.end())
        XCTAssertNotNil(send, "Its sheet keeps it, so that the user can't send it twice")
    }

    func testLeavingAndSavingAtTheSameTimeNeverBothHappen() async {
        for _ in 0 ..< 200 {
            let send = PaykitRequestSend()
            let isSaved = OSAllocatedUnfairLock(initialState: false)
            async let hasEnded = Task.detached { send.end() }.value
            async let saving: Void? = Task.detached { try? send.save { isSaved.withLock { $0 = true } } }.value
            let (ended, _) = await (hasEnded, saving)
            XCTAssertNotEqual(ended, isSaved.withLock { $0 })
        }
    }
}
