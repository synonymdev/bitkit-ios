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
        var (told, records): ([Subject], [Data?]) = ([], [])
        let telling = underWay.wentThrough.sink {
            told.append($0.subject)
            records.append($0.record)
        }
        defer { telling.cancel() }
        for subject in subjects {
            (told, records) = ([], [])
            let before = ContinuousClock.now
            let first = start(.propose, on: subject)
            await call.waitForCall()
            underWay.feedWasRead(since: .now)
            XCTAssertEqual(underWay.action(on: subject), .propose, "A read says nothing of a call that hangs")
            call.answer(.failure(Refused()))
            _ = try? await first.value

            try await underWay.run(.propose, on: subject) {} record: { Data([7]) } isListed: { false }
            XCTAssertEqual(told, [subject], "Its sheet closes at once")
            underWay.feedWasRead(since: before)
            XCTAssertEqual(underWay.action(on: subject), .propose)

            underWay.feedWasRead(since: .now)
            XCTAssertNil(underWay.action(on: subject))
            XCTAssertEqual(told, [subject, subject], "A sheet opened again meanwhile closes too")
            XCTAssertEqual(records, [Data([7]), Data([7])], "Either shows which one was set")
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

            // The same when the list is what ends it.
            told = 0
            try await underWay.run(action, on: subjects[0]) {} isListed: {
                if isRefused {
                    self.underWay.keptWasRefused()
                }
                return true
            }
            XCTAssertNil(underWay.action(on: subjects[0]))
            XCTAssertEqual(told, count, "\(action) in the list, refused: \(isRefused)")
        }
    }

    func testACallDuringWhichPaykitRefusedWhatItHadKeptTellsOnlyOfANewAllowance() async {
        var told: [PaykitActionsUnderWay.Action] = []
        let telling = underWay.wentThrough.sink { told.append($0.action) }
        defer { telling.cancel() }
        for (index, action) in [PaykitActionsUnderWay.Action.accept, .decline, .end, .propose].enumerated() {
            let answering = start(action, on: subjects[0])
            await call.waitForCall(index + 1)
            underWay.keptWasRefused()
            call.answer()
            do {
                try await answering.value
                XCTAssertNotEqual(action, .end)
            } catch {
                XCTAssertTrue(action == .end && error is CancellationError, "\(action): \(error)")
            }
            XCTAssertNil(underWay.action(on: subjects[0]), "It can be made again")
        }
        XCTAssertEqual(told, [.propose, .propose])
    }

    /// A swipe goes back to its start for an error alone, and nothing else would free it in a sheet that stays.
    func testASwipeWhoseEndPaykitMayHaveRefusedStartsAgainAndSaysNothing() async throws {
        for isListed in [true, false] {
            do {
                try await underWay.run(.end, on: subjects[0]) { underWay.keptWasRefused() } isListed: { isListed }
                XCTFail("The swipe stays at its end, listed: \(isListed)")
            } catch {
                XCTAssertTrue(PaykitRequestsError.isQuietEnd(error, isShown: true), "\(error)")
            }
            XCTAssertEqual(underWay.action(on: subjects[0]), isListed ? nil : .end)
            underWay.reset()
        }
        // Its sheet closes.
        try await underWay.run(.end, on: subjects[0]) {}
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

    /// Someone else can be signed in by then.
    func testAnActionThatFailsAfterASignOutTellsNothing() async throws {
        for (index, subject) in subjects.enumerated() {
            let earlier = start(.accept, on: subject)
            await call.waitForCall(index + 1)

            underWay.reset()
            call.answer(.failure(Refused()))

            do {
                try await earlier.value
                XCTFail("It failed")
            } catch {
                XCTAssertTrue(PaykitRequestsError.isQuietEnd(error, isShown: true), "\(error)")
            }
        }
    }

    // MARK: Sheet

    func testASheetClosesOnceWhatItShowsWentThroughAndNoOtherSheetDoes() async throws {
        let contact = PubkyContact(publicKey: "pubky\(UUID().uuidString)", profile: .placeholder(publicKey: "pubkya"))
        let (subscription, allowance) = try (createdSubscription(), allowance())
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
            defer { Self.hide(window) }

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

    /// Its call goes on as after a sheet that the user closed, so nothing is done twice, and the list shows how it ended.
    func testASheetClosesWhenPaykitTakesLongToAnswer() async throws {
        // Without a wallet the list says that a proposal is gone, unless one still opens.
        ToastWindowManager.shared.hideToast()
        PaykitWalletStarts.shared.begin()
        defer { PaykitWalletStarts.shared.end() }
        let (underWay, call) = (PaykitActionsUnderWay.shared, call)
        let (proposal, subscription, allowance) = try (proposal(), createdSubscription(), allowance())
        let shown: [(SubscriptionSheetItem.Route, PaykitActionsUnderWay.Action, Subject)] = [
            (.review(proposal), .accept, .subscription(proposal.id)),
            (.cancel(subscription), .end, .subscription(subscription.id)),
            (.allowanceReview(allowance), .accept, .allowance(allowance.record)),
            (.allowanceReview(allowance), .decline, .allowance(allowance.record)),
            (.allowanceDetail(allowance), .end, .allowance(allowance.record)),
        ]
        for (index, (route, action, subject)) in shown.enumerated() {
            let (sheets, window) = try showSheet(route, answerLimit: .milliseconds(200))
            defer { Self.hide(window) }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertTrue(sheets.isAnySheetOpen, "\(action): nothing is under way yet")

            let answering = Task { try await underWay.run(action, on: subject) { try await call.make() } }
            await call.waitForCall(index + 1)
            XCTAssertNil(ToastWindowManager.shared.currentToast, "\(action)")
            try await waitUntil { !sheets.isAnySheetOpen }

            let toast = ToastWindowManager.shared.currentToast
            XCTAssertEqual(toast?.type, .info, "\(action)")
            XCTAssertEqual(toast?.description, t("subscriptions__unanswered_description"), "\(action)")
            ToastWindowManager.shared.removePaymentToasts()
            XCTAssertNil(ToastWindowManager.shared.currentToast, "\(action): it goes with the identity")
            XCTAssertEqual(underWay.action(on: subject), action, "It can't be made a second time")
            // One opened again shows that it is under way, and goes too.
            let (again, secondWindow) = try showSheet(route, answerLimit: .milliseconds(200))
            defer { Self.hide(secondWindow) }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(again.isAnySheetOpen, "\(action)")
            try await waitUntil { !again.isAnySheetOpen }
            XCTAssertNil(ToastWindowManager.shared.currentToast, "\(action): the user knows")

            let fails = !index.isMultiple(of: 2)
            call.answer(fails ? .failure(Refused()) : .success(()))
            do {
                try await answering.value
                XCTAssertFalse(fails)
            } catch {
                // As the sheet does, though it closed.
                SubscriptionSheet.report(error, app: AppViewModel()) { _ in }
                XCTAssertEqual(ToastWindowManager.shared.currentToast?.type, .error, "\(action): the user hears of it")
                ToastWindowManager.shared.hideToast()
            }
            XCTAssertNil(underWay.action(on: subject), "\(action)")
        }
    }

    func testTheUserHearsNothingOfAnUnconfirmedActionOnceTheyLeftItsSheet() async throws {
        ToastWindowManager.shared.hideToast()
        let allowance = try allowance()
        let (sheets, sheet) = try Self.sheet(.allowanceReview(allowance), answerLimit: .milliseconds(300))
        let hide = try await Self.present(sheet)
        defer { hide() }
        let call = call
        let answering = Task {
            try await PaykitActionsUnderWay.shared.run(.accept, on: .allowance(allowance.record)) { try await call.make() }
        }
        await call.waitForCall()
        try await Task.sleep(for: .milliseconds(50))

        sheet.dismiss(animated: true)
        try await waitUntil { !sheets.isAnySheetOpen }

        XCTAssertNil(ToastWindowManager.shared.currentToast)
        call.answer()
        try await answering.value
    }

    /// Paykit is stopped from waiting from the fifth second on, and answers about an Allowance within the next one.
    func testAnAllowancesSheetWaitsForPaykitsOwnAnswer() {
        XCTAssertEqual(SubscriptionSheet.answerLimit(for: subjects[0]), .seconds(5))
        XCTAssertEqual(SubscriptionSheet.answerLimit(for: subjects[1]), .seconds(8))
    }

    /// Nothing would show it: it is in no list yet.
    func testTheSheetOfANewAllowanceStaysWhilePaykitTakesLong() async throws {
        let contact = PubkyContact(publicKey: "pubky\(UUID().uuidString)", profile: .placeholder(publicKey: "pubkya"))
        let (underWay, call) = (PaykitActionsUnderWay.shared, call)
        let (sheets, window) = try showSheet(.allowanceSet(contact), answerLimit: .milliseconds(50))
        defer { Self.hide(window) }

        let saving = Task { try await underWay.run(.propose, on: .contact(contact.publicKey)) { try await call.make() } }
        await call.waitForCall()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(sheets.isAnySheetOpen)
        call.answer()
        try await saving.value
        try await waitUntil { !sheets.isAnySheetOpen }
    }

    func testTheSheetOfANewAllowanceShowsTheOneItsContactHadAlready() async throws {
        let contact = PubkyContact(publicKey: "pubky\(UUID().uuidString)", profile: .placeholder(publicKey: "pubkya"))
        let (underWay, earlier) = try (PaykitActionsUnderWay(), allowance())
        let allowances = PaykitAllowancesModel(underWay: underWay)
        let (sheets, window) = try showSheet(.allowanceSet(contact), allowances: allowances)
        defer { Self.hide(window) }

        for found in ["another", contact.publicKey] {
            underWay.foundEarlier.send((found, earlier))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(sheets.isAnySheetOpen, "It doesn't only close")
            // Ending an Allowance closes the sheet that shows it, and no other.
            try await underWay.run(.end, on: .allowance(earlier.record)) {}
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(sheets.isAnySheetOpen, found == "another", found)
        }
    }

    func testATryToSetAnAllowanceIsOverOnlyWhereTheUserIsShownWhatCameOfIt() async throws {
        enum Hidden: CaseIterable { case swipedDown, inBackground, underThePinScreen }
        let allowance = try allowance()
        let contact = PubkyContact(publicKey: allowance.counterparty, profile: .placeholder(publicKey: allowance.counterparty))
        let peer = try PaykitWalletContacts.peer(contact.publicKey)
        let identity = Data(repeating: 4, count: 32)
        let cases = [true, false].flatMap { isSet in ([nil] + Hidden.allCases).map { (isSet, $0) } }
        for (isSet, hidden) in cases {
            let state = PaykitStateFile<PaykitAllowanceState>(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("tries-\(UUID().uuidString).json")
            )
            defer { try? FileManager.default.removeItem(at: state.url) }
            try state.mutate {
                $0.setOpenTry(
                    PaykitAllowanceTry(seen: [], perPaymentSats: 1000, monthlySats: 10000, limits: nil, record: allowance.record),
                    of: identity, for: peer
                )
            }
            let host = PaykitWalletAllowances(wallet: { nil }, state: state, identity: { identity })
            let model = PaykitAllowancesModel(host: host, underWay: PaykitActionsUnderWay())
            let app = AppViewModel()
            let (_, sheet) = try Self.sheet(.allowanceSet(contact), allowances: model, app: app, isInBackground: { hidden == .inBackground })
            let hide = try await Self.present(sheet)
            defer { hide() }
            switch hidden {
            case .swipedDown: sheet.dismiss(animated: true)
            case .underThePinScreen: app.noteAppLocked()
            case .inBackground, nil: break
            }

            if isSet {
                try await model.underWay.run(.propose, on: .contact(contact.publicKey)) {} record: { allowance.record }
            } else {
                model.underWay.foundEarlier.send((contact.publicKey, allowance))
            }

            let isOver = try state.load().openTry(of: identity, for: peer) == nil
            XCTAssertEqual(isOver, hidden == nil, "set: \(isSet), \(String(describing: hidden))")
        }
    }

    func testASheetStaysWhenTheAnswerComesInTimeAndTheUserCanTryAgain() async throws {
        let allowance = try allowance()
        let (sheets, window) = try showSheet(.allowanceReview(allowance), answerLimit: .milliseconds(300))
        defer { Self.hide(window) }

        for _ in 0 ..< 2 {
            try? await PaykitActionsUnderWay.shared.run(.accept, on: .allowance(allowance.record)) {
                try await Task.sleep(for: .milliseconds(200))
                throw Refused()
            }
            try await Task.sleep(for: .milliseconds(200))
        }

        XCTAssertTrue(sheets.isAnySheetOpen, "Each try has the time for itself")
    }

    func testOnlyAnOpenSheetAsksAboutNotifications() async throws {
        let allowance = try allowance()
        for isOpen in [true, false] {
            var asked = 0
            let (sheets, window) = try showSheet(.allowanceReview(allowance)) { asked += 1 }
            defer { Self.hide(window) }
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
            let (sheets, sheet) = try Self.sheet(.allowanceReview(allowance), askAboutNotifications: { asked += 1 })
            let hide = try await Self.present(sheet)
            defer { hide() }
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

    private func createdSubscription() throws -> PaykitSubscription {
        var created = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1, note: "Gym", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        created.frequency = .monthly
        return try XCTUnwrap(PaykitSubscription(created))
    }

    private func proposal() throws -> PaykitSubscription {
        let startMs = Date().addingTimeInterval(60 * 60).paykitMs
        return try XCTUnwrap(PaykitSubscription(RecurringRequest(
            id: RequestId(payee: PaykitTestIdentity.payee, requestHash: Data(repeating: 1, count: 32)), record: Data([1]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", proposalExpiresAtMs: nil, acceptanceCreatedAtMs: nil,
            status: .open, recurrence: Recurrence(every: 1, unit: .month, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        ), payee: "pubkypayee"))
    }

    private func showSheet(
        _ route: SubscriptionSheetItem.Route, allowances: PaykitAllowancesModel? = nil,
        answerLimit: Duration? = nil, askAboutNotifications: @escaping () -> Void = {}
    ) throws -> (SheetViewModel, UIWindow) {
        let (sheets, sheet) = try Self.sheet(
            route, allowances: allowances, answerLimit: answerLimit, askAboutNotifications: askAboutNotifications
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = sheet
        window.makeKeyAndVisible()
        sheet.view.layoutIfNeeded()
        return (sheets, window)
    }

    /// Shows `sheet` as the app does, over another screen, so that it can be swiped down. Returns what takes both away.
    static func present(_ sheet: UIViewController) async throws -> () -> Void {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        sheet.modalPresentationStyle = .pageSheet
        var isShown = false
        root.present(sheet, animated: false) { isShown = true }
        // Also when the wait is cancelled.
        defer {
            if !isShown {
                hide(window)
                previousKeyWindow?.makeKey()
            }
        }
        // Only so that a stuck test ends: a slow machine takes some seconds for this.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !isShown, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(isShown ? true : nil, "The sheet didn't show")
        sheet.view.layoutIfNeeded()
        return {
            hide(window)
            previousKeyWindow?.makeKey()
        }
    }

    static func sheet(
        _ route: SubscriptionSheetItem.Route, allowances: PaykitAllowancesModel? = nil,
        answerLimit: Duration? = nil, askAboutNotifications: @escaping () -> Void = {},
        app: AppViewModel? = nil, isInBackground: @escaping () -> Bool = { false }, model: SubscriptionsModel? = nil,
        paymentRequests: PaymentRequestsModel? = nil, swipes: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        acceptanceEnded: @escaping () -> Void = {}, decidePermission: @escaping () async -> Void = {}
    ) throws -> (SheetViewModel, UIViewController) {
        let sheets = SheetViewModel()
        sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: route))
        let config = try XCTUnwrap(sheets.subscriptionSheetItem)
        let sheet = SubscriptionSheet(
            config: config, allowances: allowances, model: model, answerLimit: answerLimit,
            askAboutNotifications: askAboutNotifications, isInBackground: isInBackground, decidePermission: decidePermission, swipes: swipes,
            acceptanceEnded: acceptanceEnded
        )
        .environmentObject(app ?? AppViewModel())
        .environmentObject(sheets)
        .environmentObject(PubkyProfileManager())
        .environmentObject(ContactsManager())
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        .environment(paymentRequests ?? PaymentRequestsModel())
        return (sheets, UIHostingController(rootView: sheet))
    }

    private static func hide(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Still open", line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
