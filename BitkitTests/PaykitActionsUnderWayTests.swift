@testable import Bitkit
import Combine
import Foundation
import Paykit
import SwiftUI
import XCTest

@MainActor
final class PaykitActionsUnderWayTests: XCTestCase {
    private typealias Subject = PaykitActionsUnderWay.Subject

    private struct Refused: Error {}

    /// A call to Paykit whose server doesn't answer until the test does.
    @MainActor
    private final class HangingCall {
        private(set) var count = 0
        private var answers: [CheckedContinuation<Void, Error>] = []

        func make() async throws {
            count += 1
            try await withCheckedThrowingContinuation { answers.append($0) }
        }

        func answer(_ result: Result<Void, Error> = .success(())) {
            answers.removeFirst().resume(with: result)
        }

        func waitForCall(_ number: Int = 1) async {
            while count < number {
                await Task.yield()
            }
        }
    }

    private lazy var underWay = PaykitActionsUnderWay()
    private lazy var call = HangingCall()
    private let subjects: [Subject] = [.subscription(.sent(UUID())), .allowance(Data([1])), .contact("a")]

    private func start(_ action: PaykitActionsUnderWay.Action, on subject: Subject) -> Task<Void, Error> {
        let (underWay, call) = (underWay, call)
        return Task { try await underWay.run(action, on: subject) { try await call.make() } }
    }

    func testASecondTapOnTheSameMakesNoCallWhileTheFirstHangs() async throws {
        for (index, subject) in subjects.enumerated() {
            let first = start(.accept, on: subject)
            await call.waitForCall(index + 1)
            XCTAssertEqual(underWay.action(on: subject), .accept)

            // Also from a sheet opened again, and with another answer.
            for action in [PaykitActionsUnderWay.Action.accept, .decline, .end, .propose] {
                do {
                    try await underWay.run(action, on: subject) { XCTFail("\(action) after an acceptance of \(subject)") }
                    XCTFail("Nothing went through")
                } catch is CancellationError {}
            }
            var others = 0
            try await underWay.run(.accept, on: .contact("b")) { others += 1 }
            XCTAssertEqual(others, 1, "Another one can go on")

            call.answer()
            try await first.value
            XCTAssertNil(underWay.action(on: subject))
        }
    }

    func testARefusedCallCanBeMadeAgain() async throws {
        for (index, subject) in subjects.enumerated() {
            let first = start(.accept, on: subject)
            await call.waitForCall(2 * index + 1)
            XCTAssertEqual(underWay.action(on: subject), .accept)
            call.answer(.failure(Refused()))
            do {
                try await first.value
                XCTFail("The user hears why")
            } catch is Refused {}
            XCTAssertNil(underWay.action(on: subject))

            let again = start(.decline, on: subject)
            await call.waitForCall(2 * index + 2)
            XCTAssertEqual(underWay.action(on: subject), .decline)
            call.answer()
            try await again.value
        }
    }

    func testWhatTheListDoesntShowYetIsUnderWayUntilAReadOfTheWholeFeedThatBeganAfterIt() async throws {
        var told: [Subject] = []
        let telling = underWay.wentThrough.sink { told.append($0.subject) }
        defer { telling.cancel() }
        for subject in subjects {
            told = []
            let before = ContinuousClock.now
            let first = start(.propose, on: subject)
            await call.waitForCall()
            underWay.feedWasRead(since: .now)
            XCTAssertEqual(underWay.action(on: subject), .propose, "A read says nothing of a call that hangs")
            call.answer(.failure(Refused()))
            _ = try? await first.value

            try await underWay.run(.propose, on: subject) {} isListed: { false }
            XCTAssertEqual(told, [subject], "Its sheet closes at once")
            underWay.feedWasRead(since: before)
            XCTAssertEqual(underWay.action(on: subject), .propose)

            underWay.feedWasRead(since: .now)
            XCTAssertNil(underWay.action(on: subject))
            XCTAssertEqual(told, [subject, subject], "A sheet opened again meanwhile closes too")
            call = HangingCall()
        }
    }

    /// The read that the call itself asks for can begin before the call returns, and then doesn't count for it.
    func testOnlyWhatTheListDoesntShowYetHasTheFeedReadOnceMore() async throws {
        var reads = 0
        let underWay = PaykitActionsUnderWay { reads += 1 }
        for (isListed, count) in [(true, 0), (false, 1)] {
            reads = 0
            try await underWay.run(.accept, on: subjects[0]) { XCTAssertEqual(reads, 0) } isListed: { isListed }
            XCTAssertEqual(reads, count, "listed: \(isListed)")
            underWay.reset()
        }
        reads = 0
        _ = try? await underWay.run(.accept, on: subjects[0]) { throw Refused() } isListed: { false }
        XCTAssertEqual(reads, 0, "It is over")
    }

    func testAnActionThatEndedWhileTheListWasReadHasNoFeedRead() async throws {
        var reads = 0
        let underWay = PaykitActionsUnderWay { reads += 1 }

        try await underWay.run(.accept, on: subjects[0]) {} isListed: {
            // The user signs out meanwhile.
            underWay.reset()
            return false
        }

        XCTAssertEqual(reads, 0)
    }

    /// The list says how it ended. A new Allowance could have gone out all the same, and its sheet would send a second one.
    func testASheetOpenedAgainStaysWhenPaykitRefusedWhatItHadKeptUnlessItIsForANewAllowance() async throws {
        var told = 0
        let telling = underWay.wentThrough.sink { _ in told += 1 }
        defer { telling.cancel() }
        let cases: [(action: PaykitActionsUnderWay.Action, isRefused: Bool, told: Int)] = [
            (.accept, false, 2), (.accept, true, 1), (.end, true, 1), (.propose, true, 2),
        ]
        for (action, isRefused, count) in cases {
            told = 0
            // That was something else.
            underWay.keptWasRefused()
            try await underWay.run(action, on: subjects[0]) {} isListed: { false }
            if isRefused {
                underWay.keptWasRefused()
                XCTAssertEqual(underWay.action(on: subjects[0]), action, "Only the whole read says how things stand")
            }

            underWay.feedWasRead(since: .now)

            XCTAssertNil(underWay.action(on: subjects[0]), "It can be made again")
            XCTAssertEqual(told, count, "\(action), refused: \(isRefused)")
        }
    }

    func testAnActionFromBeforeASignOutTouchesNoneAfterIt() async throws {
        var told = 0
        let telling = underWay.wentThrough.sink { _ in told += 1 }
        defer { telling.cancel() }
        let subject = Subject.allowance(Data([1]))
        let earlier = start(.accept, on: subject)
        await call.waitForCall()

        underWay.reset()
        XCTAssertNil(underWay.action(on: subject))
        let later = start(.decline, on: subject)
        await call.waitForCall(2)
        call.answer()
        try await earlier.value

        XCTAssertEqual(underWay.action(on: subject), .decline)
        XCTAssertEqual(told, 0)
        call.answer()
        try await later.value
        XCTAssertGreaterThan(told, 0)
    }

    // MARK: Sheet

    func testASheetClosesOnceWhatItShowsWentThroughAndNoOtherSheetDoes() async throws {
        let contact = PubkyContact(publicKey: "pubky\(UUID().uuidString)", profile: .placeholder(publicKey: "pubkya"))
        var created = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1, note: "Gym", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        created.frequency = .monthly
        let subscription = try XCTUnwrap(PaykitSubscription(created))
        let allowance = try allowance()
        let (contactSubject, asked) = (Subject.contact(contact.publicKey), Subject.allowance(allowance.record))
        let shown: [(SubscriptionSheetItem.Route, PaykitActionsUnderWay.Action, Subject, others: [PaykitActionsUnderWay.Action])] = [
            (.allowanceSet(contact), .propose, contactSubject, []),
            (.cancel(subscription), .end, .subscription(subscription.id), [.accept]),
            (.allowanceReview(allowance), .accept, asked, [.end]),
            (.allowanceReview(allowance), .decline, asked, []),
            (.allowanceDetail(allowance), .end, asked, [.accept, .decline]),
        ]
        for (route, action, subject, others) in shown {
            let (sheets, window) = try showSheet(route)
            defer { hide(window) }

            try await PaykitActionsUnderWay.shared.run(action, on: .contact("another")) {}
            for other in others {
                try await PaykitActionsUnderWay.shared.run(other, on: subject) {}
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(sheets.isAnySheetOpen, "\(action) on \(subject): something else went through")

            try await PaykitActionsUnderWay.shared.run(action, on: subject) {}
            try await waitUntil { !sheets.isAnySheetOpen }
        }
    }

    func testOnlyAnOpenSheetAsksAboutNotifications() async throws {
        let allowance = try allowance()
        for isOpen in [true, false] {
            var asked = 0
            let (sheets, window) = try showSheet(.allowanceReview(allowance)) { asked += 1 }
            defer { hide(window) }
            try await Task.sleep(for: .milliseconds(100))
            if !isOpen {
                // It still slides out.
                sheets.hideSheet(reason: "test")
            }

            try await PaykitActionsUnderWay.shared.run(.accept, on: .allowance(allowance.record)) {}
            try await Task.sleep(for: .milliseconds(100))

            XCTAssertEqual(asked, isOpen ? 1 : 0)
            XCTAssertFalse(sheets.isAnySheetOpen)
        }
    }

    /// SwiftUI keeps its item until it is gone, so only the dismissal tells that the user left.
    func testASheetThatIsSwipedDownIsLeftAlreadyWhileItSlidesOut() async throws {
        let allowance = try allowance()
        for isSwipedDown in [false, true] {
            var asked = 0
            let (sheets, sheet) = try sheet(.allowanceReview(allowance)) { asked += 1 }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
            let previousKeyWindow = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            let root = UIViewController()
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer {
                hide(window)
                previousKeyWindow?.makeKey()
            }
            sheet.modalPresentationStyle = .pageSheet
            let shown = expectation(description: "The sheet is shown")
            root.present(sheet, animated: false) { shown.fulfill() }
            await fulfillment(of: [shown], timeout: 3)
            sheet.view.layoutIfNeeded()
            if isSwipedDown {
                sheet.dismiss(animated: true)
                XCTAssertTrue(sheet.isBeingDismissed)
                XCTAssertTrue(sheets.isAnySheetOpen)
            }

            try await PaykitActionsUnderWay.shared.run(.accept, on: .allowance(allowance.record)) {}

            XCTAssertEqual(asked, isSwipedDown ? 0 : 1)
            try await waitUntil { !sheets.isAnySheetOpen }
        }
    }

    private func allowance() throws -> PaykitAllowance {
        try XCTUnwrap(PaykitAllowance(AllowanceView(
            record: Data([1]), counterparty: PaykitTestIdentity.payee, role: .allower, proposedHere: false,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 1000, monthlySats: 10000), status: .proposed, consented: false
        )))
    }

    private func showSheet(
        _ route: SubscriptionSheetItem.Route, askAboutNotifications: @escaping () -> Void = {}
    ) throws -> (SheetViewModel, UIWindow) {
        let (sheets, sheet) = try sheet(route, askAboutNotifications: askAboutNotifications)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = sheet
        window.makeKeyAndVisible()
        sheet.view.layoutIfNeeded()
        return (sheets, window)
    }

    private func sheet(
        _ route: SubscriptionSheetItem.Route, askAboutNotifications: @escaping () -> Void
    ) throws -> (SheetViewModel, UIViewController) {
        let sheets = SheetViewModel()
        sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: route))
        let sheet = try SubscriptionSheet(config: XCTUnwrap(sheets.subscriptionSheetItem), askAboutNotifications: askAboutNotifications)
            .environmentObject(AppViewModel())
            .environmentObject(sheets)
            .environmentObject(ContactsManager())
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environment(PaymentRequestsModel())
        return (sheets, UIHostingController(rootView: sheet))
    }

    private func hide(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Still open", line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
