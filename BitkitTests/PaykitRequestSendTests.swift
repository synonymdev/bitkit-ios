@testable import Bitkit
import Combine
import os
import SwiftUI
import XCTest

/// What sending a payment request or proposing a subscription does before its order is saved, and after.
@MainActor
final class PaykitRequestSendTests: XCTestCase {
    private struct Refused: Error {}

    private let offline = CurrentValueSubject<Bool, Never>(false)
    private let order = PaykitSentRequest(
        id: UUID(), payer: "payer", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: "lnbcrt1", address: nil
    )

    private var connection: AnyPublisher<Bool, Never> {
        offline.eraseToAnyPublisher()
    }

    /// Answers late whether or not anybody still waits, as the node does without a network and Paykit without its server.
    private static func late(_ delay: TimeInterval = 2) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { continuation.resume(returning: "late") }
        }
    }

    private func run(
        _ send: PaykitRequestSend = PaykitRequestSend(), lateError: @escaping @MainActor (Error) -> Void = { XCTFail("Told late: \($0)") },
        _ work: @escaping () async throws -> PaykitSentRequest?
    ) async throws -> PaykitSentRequest? {
        try await send.run(offline: connection, lateError: lateError, work)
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

    // MARK: Before the order is saved

    func testWithoutANetworkNothingStartsAndTheUserReadsWhy() async {
        offline.value = true
        var starts = 0

        await assertNotSent("hardware__send_broadcast_failed_text") {
            try await run {
                starts += 1
                return nil
            }
        }

        XCTAssertEqual(starts, 0, "No invoice or address is made for it")
    }

    func testAConnectionLostBeforeTheSaveEndsItAtOnce() async {
        let send = PaykitRequestSend()
        let (offline, order) = (offline, order)
        let saves = OSAllocatedUnfairLock(initialState: 0)
        let ended = expectation(description: "The work goes on until its answer comes")

        await assertNotSent("hardware__send_broadcast_failed_text") {
            try await run(send) {
                defer { ended.fulfill() }
                offline.value = true
                _ = await Self.late(0.3)
                try send.save(order) { saves.withLock { $0 += 1 } }
                return order
            }
        }

        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(saves.withLock { $0 }, 0, "What is ready later isn't used")
    }

    /// Some invoice services refuse a text with characters that don't print, so the invoice gets the note without them.
    func testTheInvoiceDescriptionIsTheNoteWithoutCharactersThatDontPrint() async throws {
        let cases = [
            ("Lunch\r\nand\ncoffee\there", "Lunch  and coffee here"),
            ("Family 👨\u{200D}👩\u{200D}👧", "Family 👨👩👧"),
            ("full\u{3000}width and no\u{A0}break", "full width and no break"),
            ("own\u{E000}use", "ownuse"),
            ("Lunch at 8, Café 👍🏽 🇨🇭", "Lunch at 8, Café 👍🏽 🇨🇭"),
            // A note the field can hold that is over the invoice's limit only before it is cleaned.
            (String(repeating: "€", count: 213) + "\u{200D}", String(repeating: "€", count: 213)),
            (String(repeating: "€", count: 214), ""),
        ]

        for (note, expected) in cases {
            let description = OSAllocatedUnfairLock(initialState: [String]())
            _ = try await PaymentRequestEndpoints.build(
                sats: 1000, note: note, expiresAt: .distantFuture, rails: [.spending],
                invoice: { _, text, _ in
                    description.withLock { $0.append(text) }
                    return "lnbcrt1"
                },
                address: { "" }, usdtAddress: { "" }
            )

            XCTAssertEqual(description.withLock { $0 }.map { Array($0.unicodeScalars) }, [Array(expected.unicodeScalars)], note)
        }
    }

    func testTheInvoiceTextShowsBesideTheNoteOnlyWhereItSaysSomethingElse() {
        // The note a request keeps still has its joined emoji.
        let family = "Family 👨\u{200D}👩\u{200D}👧"
        let kept = PaykitPaymentReference.make(note: PaykitPaymentReference.entered(family), orderId: UUID())
        XCTAssertEqual(Array(kept.unicodeScalars), Array(family.unicodeScalars))

        for note in ["Family 👨\u{200D}👩\u{200D}👧", "Lunch\nand coffee", "full\u{3000}width", "Lunch"] {
            for description in [note, PaymentRequestEndpoints.invoiceText(note)] {
                XCTAssertFalse(PaymentRequestEndpoints.saysSomethingElse(description, than: note), description)
            }
        }
        XCTAssertTrue(PaymentRequestEndpoints.saysSomethingElse("Order 7", than: "Family 👨\u{200D}👩\u{200D}👧"))
        XCTAssertTrue(PaymentRequestEndpoints.saysSomethingElse("Order 7", than: nil))
    }

    func testAllWaysToPayShareOneLimit() async {
        XCTAssertEqual(PaykitRequestSend.limit, .seconds(10))
        let made = OSAllocatedUnfairLock(initialState: [String]())
        let make: @Sendable (String) async -> String = { way in
            made.withLock { $0.append(way) }
            return await Self.late(0.2)
        }

        await assertNotSent("other__try_again") {
            try await run(PaykitRequestSend(limit: .milliseconds(300))) {
                _ = try await PaymentRequestEndpoints.build(
                    sats: 1000, note: "", expiresAt: .distantFuture, rails: [.spending, .savings, .usdt],
                    invoice: { _, _, _ in await make("invoice") }, address: { await make("address") }, usdtAddress: { await make("usdt") }
                )
                return nil
            }
        }

        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(made.withLock { $0 }.contains("usdt"), "Nothing more is made once it ended")
    }

    func testAnyWayToPayThatIsntMadeInTimeEndsIt() async {
        for rail in PaykitPaymentOption.allCases {
            await assertNotSent("other__try_again", "\(rail)") {
                try await run(PaykitRequestSend(limit: .milliseconds(50))) {
                    _ = try await PaymentRequestEndpoints.build(
                        sats: 1000, note: "", expiresAt: .distantFuture, rails: [rail],
                        invoice: { _, _, _ in await Self.late() }, address: { await Self.late() }, usdtAddress: { await Self.late() }
                    )
                    return nil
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
            try await run(running) { [order] in
                shown.leave()
                try running.save(order) { isSaved = true }
                return order
            }
        }.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue(PaykitRequestsError.isQuietEnd($0, isShown: true), "\($0)") }
        XCTAssertFalse(isSaved)
        XCTAssertNil(send, "The button is free again")
    }

    /// The message comes a moment after the failure.
    func testAUserWhoLeavesRightAfterItFailedReadsNothing() async throws {
        var send: PaykitRequestSend? = PaykitRequestSend()
        let shown = Binding(get: { send }, set: { send = $0 })
        let running = try XCTUnwrap(send)

        let result = await Task { try await run(running) { throw Refused() } }.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is Refused, "\($0)") }
        XCTAssertTrue(running.isTold)
        XCTAssertTrue(shown.leave())
        XCTAssertFalse(running.isTold)
        XCTAssertThrowsError(try running.save(order) { XCTFail("Saved") })
    }

    func testAUserWhoLeavesAtTheMomentOfAnotherEndReadsNothing() async {
        for _ in 0 ..< 200 {
            let send = PaykitRequestSend()
            async let hasLeft = Task.detached { send.leave() }.value
            async let hasEnded = Task.detached { send.end(PaykitRequestSendError.tooSlow) }.value
            let (left, ended) = await (hasLeft, hasEnded)
            XCTAssertTrue(left && ended)
            XCTAssertFalse(send.isTold)
        }
    }

    func testOnlyTheFirstEndIsTold() async {
        await assertNotSent("hardware__send_broadcast_failed_text") {
            let send = PaykitRequestSend()
            return try await run(send) { [offline] in
                offline.value = true
                send.end(PaykitRequestSendError.tooSlow)
                throw Refused()
            }
        }
    }

    /// The button stays taken, so one more tap sends nothing twice.
    func testALateEndOfTheFirstSendLeavesTheSecondAlone() async throws {
        let (first, second) = (PaykitRequestSend(), PaykitRequestSend())
        var send: PaykitRequestSend? = first
        let shown = Binding(get: { send }, set: { send = $0 })
        let ended = expectation(description: "The first one's work goes on")

        let result = await Task {
            try await run(first) {
                defer { ended.fulfill() }
                XCTAssertTrue(shown.leave())
                shown.wrappedValue = second
                _ = await Self.late(0.3)
                throw Refused()
            }
        }.result
        shown.end(first)

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue(PaykitRequestsError.isQuietEnd($0, isShown: first.isTold), "\($0)") }
        XCTAssertTrue(send === second)
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertTrue(send === second)
        XCTAssertTrue(second.isTold)
        shown.end(second)
        XCTAssertNil(send)
    }

    func testLeavingAndSavingAtTheSameTimeNeverBothHappen() async {
        for _ in 0 ..< 200 {
            let (send, order) = (PaykitRequestSend(), order)
            let isSaved = OSAllocatedUnfairLock(initialState: false)
            async let hasEnded = Task.detached { send.leave() }.value
            async let saving: Void? = Task.detached { try? send.save(order) { isSaved.withLock { $0 = true } } }.value
            let (ended, _) = await (hasEnded, saving)
            XCTAssertNotEqual(ended, isSaved.withLock { $0 })
        }
    }

    func testAnOrderThatCouldntBeSavedStopsNobodyFromLeaving() {
        let send = PaykitRequestSend()

        XCTAssertThrowsError(try send.save(order) { throw Refused() })

        XCTAssertTrue(send.leave(), "Nothing of it goes out")
    }

    // MARK: Once it is saved

    func testNothingEndsItOnceItIsSaved() async throws {
        let send = PaykitRequestSend(limit: .milliseconds(100))
        let (offline, order) = (offline, order)
        var answer = order
        answer.status = .requested

        let sent = try await run(send) { [answer] in
            try send.save(order) {}
            offline.value = true
            _ = await Self.late(0.3)
            return answer
        }

        XCTAssertEqual(sent, answer)
        XCTAssertFalse(send.end())
    }

    /// Paykit's call goes on behind it, and only one that sent nothing is told.
    func testItsScreenGoesOnOnceTheUserLeavesOrTheAnswerTakesTooLong() async throws {
        XCTAssertEqual(PaykitRequestSend.answerLimit, .seconds(5))
        for (hasLeft, isRefused) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "left: \(hasLeft), refused: \(isRefused)"
            var send: PaykitRequestSend? = PaykitRequestSend(answerLimit: hasLeft ? .seconds(60) : .milliseconds(50))
            let shown = Binding(get: { send }, set: { send = $0 })
            let running = try XCTUnwrap(send)
            let order = order
            let ended = expectation(description: "\(name): Paykit's call goes on")
            let told = expectation(description: "\(name): the user hears of it")
            told.isInverted = !isRefused
            var calls = 0
            var isAnswered = false
            let wentOn = AsyncStream<Void>.makeStream()

            let result = try await run(running, lateError: { error in
                XCTAssertTrue(error is Refused, "\(name): \(error)")
                told.fulfill()
            }) {
                calls += 1
                try running.save(order) {}
                if hasLeft {
                    XCTAssertFalse(shown.leave(), "\(name): not back to what they entered")
                }
                // The answer comes only once the screen went on, or after a time in which it should have.
                _ = await withDeadline(.seconds(20)) { for await _ in wentOn.stream {} }
                isAnswered = true
                ended.fulfill()
                XCTAssertFalse(Task.isCancelled, name)
                guard isRefused else { return order }
                XCTAssertFalse(running.refuse(), "\(name): it stays listed")
                throw Refused()
            }

            XCTAssertEqual(result, order, "\(name): as it was saved")
            XCTAssertFalse(isAnswered, name)
            wentOn.continuation.finish()
            await fulfillment(of: [ended], timeout: 5)
            await fulfillment(of: [told], timeout: isRefused ? 5 : 0.3)
            XCTAssertEqual(calls, 1, name)
        }
    }

    /// The order goes then, as the user can send it again from there.
    func testWhatPaykitRefusesIsToldAtOnceWhileItsScreenWaits() async {
        let send = PaykitRequestSend()
        do {
            _ = try await run(send) { [order] in
                try send.save(order) {}
                XCTAssertTrue(send.refuse())
                throw Refused()
            }
            XCTFail("Told as sent")
        } catch {
            XCTAssertTrue(error is Refused, "\(error)")
        }
    }

    func testNothingIsToldOnceTheWalletThatKeepsTheOrderIsGone() throws {
        var identity: String?
        let send = PaykitRequestSend(openIdentity: { identity })
        XCTAssertTrue(send.isTold, "No wallet opened, so nothing was sent")
        identity = "first"

        try send.save(order) {}

        XCTAssertTrue(send.isTold)
        for other in [nil, "second"] {
            identity = other
            XCTAssertFalse(send.isTold, "\(other ?? "signed out")")
        }
    }

    func testNothingIsToldOfAnOrderThatIsSavedAsItsWalletCloses() throws {
        let send = PaykitRequestSend(openIdentity: { nil })

        try send.save(order) {}

        XCTAssertFalse(send.isTold)
    }
}
