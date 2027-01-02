@testable import Bitkit
import os
import UserNotifications
import XCTest

final class ForegroundNotificationTests: XCTestCase {
    func testSystemPermissionDoesNotOverrideTheNotificationSwitchWithTheRelay() {
        XCTAssertFalse(PushNotificationManager.shouldRegister(authorized: true, enabled: false, relayEnabled: true))
        XCTAssertFalse(PushNotificationManager.shouldRegister(authorized: false, enabled: true, relayEnabled: true))
        XCTAssertTrue(PushNotificationManager.shouldRegister(authorized: true, enabled: true, relayEnabled: true))
    }

    func testWithoutTheRelayExistingWalletsKeepTheirAPNsRegistrationEvenWithTheDefaultSwitch() {
        for enabled in [false, true] {
            XCTAssertTrue(PushNotificationManager.shouldRegister(authorized: true, enabled: enabled, relayEnabled: false))
            XCTAssertFalse(PushNotificationManager.shouldRegister(authorized: false, enabled: enabled, relayEnabled: false))
        }
    }

    func testDueSubscriptionPaymentShowsNoBannerInTheForeground() {
        let options = AppDelegate.foregroundPresentationOptions(for: ["bitkit_action": "paykit_subscription_due"])

        XCTAssertEqual(options, [], "The in-app due sheet already shows the payment")
    }

    func testOtherNotificationsShowABannerInTheForeground() {
        XCTAssertEqual(AppDelegate.foregroundPresentationOptions(for: [:]), [.banner, .badge, .sound])
        XCTAssertEqual(
            AppDelegate.foregroundPresentationOptions(for: ["bitkit_action": "paykit_allowance"]),
            [.banner, .badge, .sound]
        )
    }

    func testLimitReachedPostsNothingWhileTheAppIsActive() {
        XCTAssertFalse(
            PaykitAllowanceNotifier.shouldPost(skipsWhileActive: true, isAppActive: true),
            "The Payment Request sheet already shows the request"
        )
    }

    func testLimitReachedIsPostedInTheBackground() {
        XCTAssertTrue(PaykitAllowanceNotifier.shouldPost(skipsWhileActive: true, isAppActive: false))
    }

    func testOutcomesTheAppDoesNotShowArePostedWhileTheAppIsActive() {
        XCTAssertTrue(
            PaykitAllowanceNotifier.shouldPost(skipsWhileActive: false, isAppActive: true),
            "Other allowance outcomes, and Limit Reached behind the PIN screen, are posted"
        )
    }

    @MainActor
    func testAnOutcomeIsANotificationOnlyWhileIOSAndBitkitAllowThem() async {
        for (isEnabled, status) in [(true, .authorized), (true, .denied), (false, .authorized)] as [(Bool, UNAuthorizationStatus)] {
            let center = useNoticeCenter(isEnabled: isEnabled)
            var isToast = false
            await PaykitAllowanceNotifier.post(title: "Paid", body: "Alex", authorization: { status }) { isToast = true }?.value

            let isNotice = isEnabled && status == .authorized
            XCTAssertEqual(center.shown.count, isNotice ? 1 : 0)
            XCTAssertEqual(isToast, !isNotice)
        }
    }

    @MainActor
    func testNotificationsTurnedOffWhileIOSAnswersAreOff() async {
        let center = useNoticeCenter()
        var isToast = false
        await PaykitAllowanceNotifier.post(title: "Paid", body: "Alex", authorization: {
            await MainActor.run { SettingsViewModel.shared.enableNotifications = false }
            return .authorized
        }) { isToast = true }?.value

        XCTAssertEqual(center.shown, [])
        XCTAssertTrue(isToast)
    }

    @MainActor
    func testAMessageStillOnItsWayIsNotShownOnceItsIdentityLeft() async {
        for leaves in [false, true] {
            var isShown = false
            let (settings, answer) = AsyncStream<UNAuthorizationStatus>.makeStream()
            let posted = PaykitAllowanceNotifier.post(
                title: "Paid", body: "Alex", authorization: { await settings.first { _ in true } ?? .denied }
            ) { isShown = true }

            if leaves {
                ToastWindowManager.shared.removePaymentToasts()
            }
            answer.yield(.denied)

            await posted?.value
            XCTAssertEqual(isShown, !leaves)
        }
    }

    @MainActor
    func testAMessageWaitsUntilItCanBeReadAndGoesWithItsIdentity() async {
        await hideToasts()
        var (shown, reads, isUnlocked) = ([String](), 0, false)
        let message = PaykitAllowanceMessage { reads += 1 }
        message.tell(if: isUnlocked) { shown.append("first") }
        XCTAssertEqual(shown, [], "Behind the PIN screen, or with the app not in front")
        message.tell(if: isUnlocked) { shown.append("second") }
        // Behind the others it would only be queued.
        isUnlocked = true
        _ = await withCheckedContinuation { (waiting: CheckedContinuation<Bool, Never>) in
            message.tell(if: isUnlocked, delivery: PaykitNoticeDelivery(waiting)) { shown.append("paid") }
        }
        isUnlocked = false
        message.show(if: true)
        message.show(if: false)
        XCTAssertEqual(shown, ["first"], "The next one waits, as the app can be locked again once this one is gone")
        ToastWindowManager.shared.showToast(Bitkit.Toast(type: .warning, title: "Warning", autoHide: false, interruptible: false))
        message.show(if: true)
        XCTAssertEqual(shown, ["first"], "Behind another message it could come up on the PIN screen")
        await hideToasts()
        message.show(if: true)
        XCTAssertEqual(shown, ["first", "second"], "In the order they came")
        XCTAssertEqual(reads, 0)
        for _ in 0 ..< 2 {
            message.show(if: true)
        }
        XCTAssertEqual(shown, ["first", "second"], "Each once")
        XCTAssertEqual(reads, 1, "The payment comes after them")

        message.tell(if: isUnlocked) { shown.append("third") }
        ToastWindowManager.shared.removePaymentToasts()
        message.tell(if: isUnlocked) { shown.append("the next identity's") }
        message.show(if: true)
        XCTAssertEqual(shown, ["first", "second", "the next identity's"])

        _ = await withCheckedContinuation { (waiting: CheckedContinuation<Bool, Never>) in
            message.tell(if: isUnlocked, delivery: PaykitNoticeDelivery(waiting)) { shown.append("paid") }
        }
        ToastWindowManager.shared.removePaymentToasts()
        message.show(if: true)
        XCTAssertEqual(reads, 1, "Nor is the next identity's feed read for it")

        // Without a PIN screen in between, nothing else asks for a message.
        message.tell(if: isUnlocked) { shown.append("fourth") }
        ToastWindowManager.shared.removePaymentToasts()
        isUnlocked = true
        let isTold = await withCheckedContinuation { (waiting: CheckedContinuation<Bool, Never>) in
            let delivery = PaykitNoticeDelivery(waiting)
            message.tell(if: isUnlocked, delivery: delivery) {
                shown.append("the next identity's payment")
                delivery.end(isTold: true)
            }
        }
        XCTAssertTrue(isTold, "Not behind a message of the identity that left")
        XCTAssertEqual(shown.suffix(2), ["the next identity's", "the next identity's payment"])
    }

    @MainActor
    func testTheNextMessageWaitsForTheUnlockOnceTheOneBeforeItIsGone() async {
        await hideToasts()
        addTeardownBlock { await self.hideToasts() }
        let toasts = ToastWindowManager.shared
        let messages = ["first", "second", "third"].map { Bitkit.Toast(type: .success, title: $0, autoHide: false, interruptible: false) }
        var (isUnlocked, gone) = (true, 0)
        let message = PaykitAllowanceMessage()
        let ends = toasts.becameFree.sink { gone += 1 }
        defer { ends.cancel() }

        for toast in messages {
            message.tell(if: isUnlocked) { toasts.showToast(toast) }
        }
        XCTAssertEqual(toasts.currentToast, messages[0])
        isUnlocked = false
        toasts.hideToast()
        await eventually("the first one is gone") { gone > 0 }
        XCTAssertNil(toasts.currentToast)

        isUnlocked = true
        message.show(if: isUnlocked)
        XCTAssertEqual(toasts.currentToast, messages[1])
        toasts.hideToast()
        await eventually("the third one follows by itself") { toasts.currentToast == messages[2] }
    }

    @MainActor
    func testAStalledBalanceNoticeDoesNotHoldAnOutcomeIndefinitely() async {
        _ = useNoticeCenter()
        let (answers, answer) = AsyncStream<Void>.makeStream()
        let (started, start) = AsyncStream<Void>.makeStream()
        let first = Task {
            await PaykitAllowanceNotifier.postInsufficientBalance(requestKey: "one", subjectText: "one", identity: nil, authorization: {
                start.finish()
                for await _ in answers {}
                return .denied
            })
        }
        for await _ in started {}
        var shown = false
        let outcome = PaykitAllowanceNotifier.post(title: "Paid", body: "Alex", authorization: { .denied }) { shown = true }
        try? await Task.sleep(for: PaykitAllowanceNotifier.waitLimit + .milliseconds(500))
        XCTAssertTrue(shown)
        answer.finish()
        _ = await first.value
        await outcome?.value
    }

    @MainActor
    func testTheMessagesOfOneIdentityStayInOrderHoweverLongIOSTakes() async {
        _ = useNoticeCenter()
        var shown = [String]()
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        let first = PaykitAllowanceNotifier.post(title: "Limit", body: "Alex", authorization: {
            for await _ in answers {}
            return .denied
        }) { shown.append("first") }
        // A balance step in between doesn't let the second one pass the first.
        PaykitAllowanceNotifier.removeInsufficientBalance(requestKeys: ["one"])
        let second = PaykitAllowanceNotifier.post(title: "Accepted", body: "Alex", authorization: { .denied }) { shown.append("second") }

        try? await Task.sleep(for: PaykitAllowanceNotifier.waitLimit + .milliseconds(500))
        XCTAssertEqual(shown, [])
        answer.finish()
        await first?.value
        await second?.value

        XCTAssertEqual(shown, ["first", "second"])
    }

    @MainActor
    func testTheNotificationsOfAnAllowanceGoWithTheIdentityTheyAreFor() async {
        let center = useNoticeCenter()
        center.shown = ["spark-exit-1"]
        await postNotice()
        XCTAssertEqual(center.shown.count, 2)
        ToastWindowManager.shared.removePaymentToasts()
        // The next identity's.
        await postNotice()
        XCTAssertEqual(center.shown, ["spark-exit-1"] + center.added.suffix(1))

        // One that iOS takes only while the identity leaves.
        center.whileAdding = { ToastWindowManager.shared.removePaymentToasts() }
        await postNotice()
        center.whileAdding = {}
        await postNotice()
        XCTAssertEqual(center.shown, ["spark-exit-1"] + center.added.suffix(1))

        // One that iOS took and shows later, or while it answers which ones it has.
        center.showsLater = true
        for showsWhileAsked in [false, true] {
            center.showsWhileAsked = showsWhileAsked
            await postNotice()
            XCTAssertEqual(center.pending, center.added.suffix(1))
            await PaykitAllowanceNotifier.removeAll().value
            center.showPending()
            XCTAssertEqual(center.shown, ["spark-exit-1"], "Shows while asked: \(showsWhileAsked)")
        }
    }

    @MainActor
    func testASignOutLeavesNoNotificationOfAnAllowanceWhileTheWalletStillCloses() async throws {
        let center = useNoticeCenter()
        center.shown = ["spark-exit-1"]
        await postNotice()

        try await signOutWhileTheWalletCloses(PubkyProfileManager())

        XCTAssertEqual(center.shown, ["spark-exit-1"])
    }

    @MainActor
    func testASignOutEndsWhileIOSDoesNotAnswerAndTheNotificationsGoOnceItDoes() async throws {
        let center = useNoticeCenter()
        center.shown = ["spark-exit-1"]
        await postNotice()
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        center.answers = answers
        let signedOut = expectation(description: "Signed out while iOS doesn't answer")

        let signOut = Task {
            try await signOutWhileTheWalletCloses(PubkyProfileManager())
            signedOut.fulfill()
        }
        await fulfillment(of: [signedOut], timeout: 10)
        XCTAssertEqual(center.shown.count, 2)

        answer.finish()
        try await signOut.value
        await eventually("the notification goes") { center.shown == ["spark-exit-1"] }
    }

    @MainActor
    func testTheAppShowsAsSignedOutOnlyOnceTheNotificationsAreGone() async throws {
        try isolateKeychain(.paykitSession, .pubkySecretKey)
        snapshotAppDefaultsDomain()
        AdoptedPubkyReference.current = nil
        UserDefaults.standard.set("Alex", forKey: "pubky_profile_name")
        let manager = PubkyProfileManager()
        let center = useNoticeCenter()
        await postNotice()
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        center.answers = answers

        let signOut = Task { try await signOutWhileTheWalletCloses(manager) }
        await eventually("iOS is asked for them") { center.isAsked }
        XCTAssertEqual(ProfileDestinationView.destination(for: manager, hasSeenIntro: true), .profile)
        answer.finish()
        try await signOut.value

        XCTAssertEqual(center.shown, [])
        XCTAssertEqual(ProfileDestinationView.destination(for: manager, hasSeenIntro: true), .pubkyChoice)
    }

    /// The wallet closes as in the app.
    @MainActor
    func testTheWalletsCloseAndTheSignOutWaitOnlyOnceForNotifications() async throws {
        try isolatePaykitStorage()
        snapshotAppDefaultsDomain()
        let center = useNoticeCenter()
        await postNotice()
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        center.answers = answers
        TeardownSeams.stub()
        addTeardownBlock { @MainActor in TeardownSeams.restore() }
        PubkyProfileManager.stopPaykitWallet = { _ in await PaykitWalletService.shared.shutdown(identityLeaves: true) }

        let start = ContinuousClock.now
        try await PubkyProfileManager().signOutOrForget(allowDuringProfileDeletion: false, forgetSessionAccess: {}, signOutRestored: {})

        XCTAssertTrue(center.isAsked)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5), "Each on its own takes three")
    }

    @MainActor
    private func signOutWhileTheWalletCloses(_ manager: PubkyProfileManager) async throws {
        snapshotAppDefaultsDomain()
        TeardownSeams.stub()
        let (closed, close) = AsyncStream<Void>.makeStream()
        addTeardownBlock { @MainActor in
            close.finish()
            TeardownSeams.restore()
        }
        PubkyProfileManager.stopPaykitWallet = { _ in
            await Task.detached {
                for await _ in closed {}
            }.value
        }
        try await manager.signOutOrForget(
            allowDuringProfileDeletion: false, deadline: .now.advanced(by: .milliseconds(50)),
            forgetSessionAccess: {}, signOutRestored: {}
        )
    }

    @MainActor
    func testTheNotificationsOfAnAllowanceAreGoneOnceTheWalletOfItsIdentityIsClosed() async throws {
        try isolatePaykitStorage()
        let center = useNoticeCenter()
        center.shown = ["spark-exit-1"]
        await postNotice()

        await PaykitWalletService.shared.shutdown(identityLeaves: true)

        XCTAssertEqual(center.shown, ["spark-exit-1"])
    }

    /// The next wallet opens in the turn after the close, as here while nobody is signed in.
    @MainActor
    func testTheNextWalletKeepsItsStateAndNoticesWhileIOSDoesNotAnswerForTheOneBefore() async throws {
        try isolatePaykitStorage()
        let center = useNoticeCenter()
        await postNotice()
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        center.answers = answers
        let (service, pause, tap) = (PaykitWalletService.shared, PaykitWalletPause.shared, PaykitSubscriptionReminders.Tap.shared)
        addTeardownBlock { @MainActor in
            pause.set(false)
            tap.due = nil
        }
        pause.set(true)
        // Something goes before the close, so the opening is in line behind it before it begins.
        let (held, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let attempt = await service.lifecycle.currentAttempt()
        let isHeld = expectation(description: "The close has to wait")
        let before = Task {
            await service.lifecycle.whileClosed { _ -> Bool? in
                isHeld.fulfill()
                for await _ in held {}
                return nil
            }
        }
        await fulfillment(of: [isHeld], timeout: 10)

        let closing = Task { await service.shutdown(identityLeaves: true) }
        await eventually("the close is in line") { !attempt.isCurrent }
        let next = PaykitSubscriptionReminders.Reminder(requestHash: Data([1]), periodStart: 1)
        let isNew = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let opening = Task {
            await service.lifecycle.whileClosed { _ -> Bool? in
                let wasForgotten = !pause.stands
                pause.set(true)
                await MainActor.run { tap.due = next }
                isNew.withLock { $0 = wasForgotten }
                return nil
            }
        }
        await Task.yield()
        _ = await service.lifecycle.openWallet()
        release.finish()
        _ = await before.value

        await eventually("the next wallet opens") { isNew.withLock { $0 } != nil }
        XCTAssertEqual(isNew.withLock { $0 }, true)
        let post = Task { await postNotice() }
        await eventually("its notice shows") { center.shown.count == 2 }
        answer.finish()
        await post.value
        await closing.value
        _ = await opening.value

        XCTAssertTrue(pause.stands)
        XCTAssertEqual(tap.due, next)
        await eventually("only the first notice goes") { center.shown == center.added.suffix(1) }
    }

    @MainActor
    func testTheNextIdentitysRemindersWaitForNoneOfTheOneBefore() async throws {
        try isolatePaykitStorage()
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        let isReading = expectation(description: "The identity that leaves has a refresh under way")
        let before = Task {
            await PaykitSubscriptionReminders.refresh {
                isReading.fulfill()
                for await _ in answers {}
                return nil
            }
        }
        await fulfillment(of: [isReading], timeout: 5)

        await PaykitWalletService.shared.shutdown(identityLeaves: true)
        let isScheduled = expectation(description: "The next identity's are scheduled")
        await PaykitSubscriptionReminders.refresh(from: { [] }, schedule: { _, _ in isScheduled.fulfill() })
        await fulfillment(of: [isScheduled], timeout: 1)

        answer.finish()
        await before.value
    }

    @MainActor
    func testRemindersFoundLateGoButForTheNextIdentitysOwn() async throws {
        let center = NoticeCenter()
        center.showsLater = true
        let ids = ["1", "2"].map { PaykitSubscriptionReminders.idPrefix + $0 }
        try await center.add(UNNotificationRequest(identifier: ids[0], content: UNMutableNotificationContent(), trigger: nil))
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        center.answers = answers
        let left = PaykitSubscriptionReminders.Generation.shared
        let removal = Task { await PaykitSubscriptionReminders.removePending(center: center, in: left) }
        await eventually("iOS is asked for them") { center.isAsked }

        PaykitSubscriptionReminders.Generation.identityLeft()
        let next = PaykitSubscriptionReminders.Generation.shared
        await PaykitSubscriptionReminders.refresh(from: { nil })
        let isScheduled = await next.schedules(ids[1], at: next.value)
        XCTAssertTrue(isScheduled)
        try await center.add(UNNotificationRequest(identifier: ids[1], content: UNMutableNotificationContent(), trigger: nil))
        answer.finish()
        await removal.value

        XCTAssertEqual(center.pending, [ids[1]])
    }

    private enum Return: CaseIterable {
        case staysAway, hasReminder, turnsNotificationsOff, isRefused, isRefusedAfterTheFirst, refreshesMeanwhile
    }

    /// The same subscription's reminder has the same ID once its pubky is back.
    @MainActor
    func testAReminderAddedLateGoesUnlessItsPubkyIsBackAndHasItAgain() async {
        let reminder = PaykitSubscriptionReminders.Reminder(
            requestHash: Data(repeating: 7, count: 32), periodStart: Date().addingTimeInterval(3600).paykitMs
        )
        for comesBack in Return.allCases {
            let center = NoticeCenter()
            center.showsLater = true
            let (answers, answer) = AsyncStream<Void>.makeStream()
            defer { answer.finish() }
            let isAdding = expectation(description: "iOS is given the first one")
            center.whileAdding = {
                isAdding.fulfill()
                for await _ in answers {}
            }
            let left = PaykitSubscriptionReminders.Generation.shared
            let started = await left.value
            let first = Task { await PaykitSubscriptionReminders.add(reminder, to: center, at: started, in: left) }
            await fulfillment(of: [isAdding], timeout: 5)

            await PaykitSubscriptionReminders.removeAll(in: left, removePending: {})
            PaykitSubscriptionReminders.Generation.identityLeft()
            let next = PaykitSubscriptionReminders.Generation.shared
            center.whileAdding = {
                switch comesBack {
                case .isRefused:
                    throw CancellationError()
                case .isRefusedAfterTheFirst:
                    answer.finish()
                    _ = await first.value
                    throw CancellationError()
                case .refreshesMeanwhile:
                    await PaykitSubscriptionReminders.refresh(in: next, from: { nil })
                case .staysAway, .hasReminder, .turnsNotificationsOff:
                    break
                }
            }
            if comesBack != .staysAway {
                let goesOn = await PaykitSubscriptionReminders.add(reminder, to: center, at: next.value, in: next)
                XCTAssertEqual(goesOn, comesBack != .refreshesMeanwhile)
            }
            if comesBack == .turnsNotificationsOff {
                await PaykitSubscriptionReminders.removePending(center: center, in: next)
            }
            answer.finish()
            let isFirstAdded = await first.value

            XCTAssertFalse(isFirstAdded)
            XCTAssertEqual(center.pending.contains(reminder.id), comesBack == .hasReminder, "\(comesBack)")
        }
    }

    /// An opening closes the wallet of a pubky that isn't signed in any more.
    @MainActor
    func testTheMessagesAboutPaymentsAreGoneOnceTheWalletOfAnotherIdentityIsClosed() async throws {
        try isolatePaykitStorage()
        let toasts = ToastWindowManager.shared
        toasts.removePaymentToasts()
        toasts.hideToast()
        toasts.showToast(Bitkit.Toast(type: .lightning, title: "Paid", accessibilityIdentifier: "AllowancePaidToast"))
        XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "AllowancePaidToast")
        let removals = ToastWindowManager.paymentToastRemovals

        await PaykitWalletService.operations.otherClosed()

        XCTAssertNil(toasts.currentToast)
        XCTAssertGreaterThan(ToastWindowManager.paymentToastRemovals, removals, "One still on its way doesn't show either")
    }

    @MainActor
    private func postNotice() async {
        await PaykitAllowanceNotifier.post(title: "Paid", body: "Alex", authorization: { .authorized }) { XCTFail("It is a notification") }?.value
    }

    /// Takes the notices of this test. `isEnabled` is Bitkit's own setting.
    @MainActor
    private func useNoticeCenter(isEnabled: Bool = true) -> NoticeCenter {
        let center = NoticeCenter()
        let wasEnabled = SettingsViewModel.shared.enableNotifications
        addTeardownBlock { @MainActor in
            PaykitAllowanceNotifier.center = UNUserNotificationCenter.current()
            SettingsViewModel.shared.enableNotifications = wasEnabled
        }
        PaykitAllowanceNotifier.center = center
        SettingsViewModel.shared.enableNotifications = isEnabled
        return center
    }

    private final class NoticeCenter: PaykitNoticeCenter {
        var shown = [String]()
        private(set) var added = [String]()
        private(set) var requests = [UNNotificationRequest]()
        /// Those it took and hasn't shown, which `showsLater` keeps until `showPending`.
        private(set) var pending = [String]()
        var showsLater = false
        /// Shows them once it answered either question.
        var showsWhileAsked = false
        /// Runs before a notification shows. iOS refuses one where it throws.
        var whileAdding: @MainActor () async throws -> Void = {}
        /// It answers which ones it has only once this ends.
        var answers: AsyncStream<Void>?
        private(set) var isAsked = false

        func add(_ request: UNNotificationRequest) async throws {
            try await whileAdding()
            requests.append(request)
            added.append(request.identifier)
            pending.append(request.identifier)
            if !showsLater {
                showPending()
            }
        }

        func showPending() {
            shown += pending
            pending = []
        }

        func pendingIds() async -> [String] {
            isAsked = true
            if let answers {
                for await _ in answers {}
            }
            defer { answered() }
            return pending
        }

        /// Late, as iOS takes its time to answer.
        func deliveredIds() async -> [String] {
            try? await Task.sleep(for: .milliseconds(50))
            defer { answered() }
            return shown
        }

        private func answered() {
            if showsWhileAsked {
                showPending()
            }
        }

        func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
            pending.removeAll(where: identifiers.contains)
        }

        func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
            shown.removeAll(where: identifiers.contains)
        }
    }

    @MainActor
    func testANotificationSentAsItsIdentityLeavesIsWithdrawn() async {
        _ = useNoticeCenter()
        for leaves in [false, true] {
            var (added, withdrawn) = ([String](), [String]())
            var isShown = false
            let posted = PaykitAllowanceNotifier.post(
                title: "Paid", body: "Alex", authorization: { .authorized },
                add: { request in
                    added.append(request.identifier)
                    if leaves {
                        ToastWindowManager.shared.removePaymentToasts()
                    }
                },
                withdraw: { withdrawn.append($0) }
            ) { isShown = true }

            await posted?.value
            XCTAssertEqual(added.count, 1)
            XCTAssertEqual(withdrawn, leaves ? added : [])
            XCTAssertFalse(isShown)
        }
    }

    func testOnlyPaykitV01NotificationsAreRemovedAfterTheUpdate() {
        let ids = [
            "paykit-subscription-pubkyme|pubkythem|request-1|2026-12-01T00:00:00.000Z",
            "paykit-allowance-3F2504E0",
            "paykit-subscription-9f86d081884c7d65",
            "spark-exit-1",
        ]

        XCTAssertEqual(
            AppDelegate.legacyPaykitNotificationIds(ids),
            ["paykit-subscription-pubkyme|pubkythem|request-1|2026-12-01T00:00:00.000Z", "paykit-allowance-3F2504E0"],
            "A Paykit v0.2 reminder shares the prefix and stays"
        )
    }

    func testInsufficientBalanceShowsBannerAndStaysInNotificationCenterInForeground() {
        XCTAssertEqual(
            AppDelegate.foregroundPresentationOptions(
                for: ["bitkit_action": PaykitPushContext.insufficientBalanceAction]
            ),
            [.banner, .list, .badge, .sound]
        )
    }

    @MainActor
    func testInsufficientBalanceNoticePostsExactInformationalCopyAndNeverReplacesOtherAlerts() async {
        let center = useNoticeCenter(isEnabled: true)
        await postNotice()
        XCTAssertEqual(center.shown.count, 1)
        let otherAlertId = center.shown[0]

        let posted = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-1",
            subjectText: "request:req-1",
            identity: "pubky" + String(repeating: "a", count: 52),
            authorization: { .authorized },
            notificationsEnabled: { true }
        )

        XCTAssertTrue(posted)
        XCTAssertEqual(center.shown.count, 2, "Must not replace other allowance alerts")
        XCTAssertTrue(center.shown.contains(otherAlertId))
        let notice = center.requests.last
        XCTAssertEqual(notice?.identifier, "\(PaykitPushContext.insufficientBalanceIdPrefix)req-1")
        XCTAssertEqual(notice?.content.title, "Insufficient balance")
        XCTAssertEqual(notice?.content.body, "A payment request is waiting for funds.")
        XCTAssertNil(notice?.content.userInfo[PaykitPushContext.requestKey], "Must never route tap to a manual payment prompt")
        XCTAssertEqual(
            notice?.content.userInfo["bitkit_action"] as? String,
            PaykitPushContext.insufficientBalanceAction
        )
        XCTAssertEqual(
            notice?.content.userInfo[PaykitPushContext.insufficientBalanceRequestKey] as? String,
            "request:req-1"
        )
        let activeKeys = await PaykitAllowanceNotifier.activeInsufficientBalanceKeys()
        XCTAssertEqual(activeKeys, ["req-1"])

        await PaykitAllowanceNotifier.removeInsufficientBalance(requestKeys: ["req-1"]).value
        XCTAssertEqual(center.shown, [otherAlertId], "Targeted removal must preserve unrelated alerts")

        let secondPosted = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-2",
            subjectText: "request:req-2",
            identity: "pubky" + String(repeating: "a", count: 52),
            authorization: { .provisional },
            notificationsEnabled: { true }
        )
        XCTAssertTrue(secondPosted)
        await PaykitAllowanceNotifier.removeAllInsufficientBalance().value
        XCTAssertEqual(center.shown, [otherAlertId], "Bulk insufficient-balance removal must preserve unrelated alerts")

        _ = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-3",
            subjectText: "request:req-3",
            identity: "pubky" + String(repeating: "a", count: 52),
            authorization: { .authorized },
            notificationsEnabled: { true }
        )
        await PaykitAllowanceNotifier.removeAll().value
        XCTAssertEqual(center.shown, [], "Sign-out clears both insufficient-balance and other allowance notices")
    }

    @MainActor
    func testInsufficientBalanceNoticeIsNotAddedOnceTheShortfallEnded() async {
        let center = useNoticeCenter(isEnabled: true)
        let posted = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-funded",
            subjectText: "request:req-funded",
            identity: nil,
            isStillShort: { false },
            authorization: { .authorized },
            notificationsEnabled: { true }
        )
        XCTAssertFalse(posted)
        XCTAssertEqual(center.shown, [])
    }

    @MainActor
    func testInsufficientBalanceNoticeRespectsPrivacySettingsAndShowsNoFallbackToast() async {
        for (enabled, status) in [(false, .authorized), (true, .denied), (true, .notDetermined)] as [(Bool, UNAuthorizationStatus)] {
            let center = useNoticeCenter(isEnabled: enabled)
            let posted = await PaykitAllowanceNotifier.postInsufficientBalance(
                requestKey: "req-denied",
                subjectText: "request:req-denied",
                identity: nil,
                authorization: { status },
                notificationsEnabled: { enabled }
            )
            XCTAssertFalse(posted)
            XCTAssertEqual(center.shown, [])
        }

        let center = useNoticeCenter(isEnabled: true)
        center.whileAdding = { throw NSError(domain: "test", code: 1) }
        let failedAdd = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-fail",
            subjectText: "request:req-fail",
            identity: nil,
            authorization: { .authorized },
            notificationsEnabled: { true }
        )
        XCTAssertFalse(failedAdd)
        XCTAssertEqual(center.shown, [])

        var withdrawn = [String]()
        var removeTask: Task<Void, Never>?
        let withdrawnOnSignOut = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-signout",
            subjectText: "request:req-signout",
            identity: nil,
            authorization: { .authorized },
            notificationsEnabled: { true },
            add: { _ in removeTask = PaykitAllowanceNotifier.removeAll() },
            withdraw: { withdrawn.append($0) }
        )
        await removeTask?.value
        XCTAssertFalse(withdrawnOnSignOut)
        XCTAssertEqual(withdrawn, ["\(PaykitPushContext.insufficientBalanceIdPrefix)req-signout"])
    }

    @MainActor
    func testInsufficientBalanceCannotLeaveTheWalletThatRequestedIt() async {
        for beforeAdd in [true, false] {
            let open = OSAllocatedUnfairLock(initialState: true)
            var added = false
            var withdrawn = false
            let posted = await PaykitAllowanceNotifier.postInsufficientBalance(
                requestKey: "old", subjectText: "request:old", identity: "old",
                isCurrent: { open.withLock { $0 } },
                authorization: {
                    open.withLock { $0 = !beforeAdd }
                    return .authorized
                },
                notificationsEnabled: { true },
                add: { _ in
                    added = true
                    open.withLock { $0 = false }
                },
                withdraw: { _ in withdrawn = true }
            )
            XCTAssertFalse(posted)
            XCTAssertEqual(added, !beforeAdd)
            XCTAssertEqual(withdrawn, added)
        }
    }

    @MainActor
    func testInsufficientBalanceTapIsConsumedWithoutPayloadLoggingOrNavigation() {
        PaykitPushTap.Pending.shared.tap = nil
        SparkExitManager.shared.opensProgress = false
        PaykitSubscriptionReminders.Tap.shared.due = nil
        var unhandledCalled = false
        let userInfo: [AnyHashable: Any] = [
            "bitkit_action": PaykitPushContext.insufficientBalanceAction,
            PaykitPushContext.insufficientBalanceRequestKey: "request:req-private",
            PaykitPushContext.identityKey: "pubky" + String(repeating: "a", count: 52),
        ]

        AppDelegate.handleNotificationResponse(
            userInfo: userInfo,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            onUnhandled: { _ in unhandledCalled = true }
        )

        XCTAssertFalse(unhandledCalled, "Informational tap must never fall through to payload-logging handler")
        XCTAssertNil(PaykitPushTap.Pending.shared.tap, "Informational tap must never route to a payment sheet")
        XCTAssertFalse(SparkExitManager.shared.opensProgress)
        XCTAssertNil(PaykitSubscriptionReminders.Tap.shared.due)
    }

    @MainActor
    func testTargetedAndBulkInsufficientBalanceRemovalDuringAddWithdrawsLatePost() async {
        _ = useNoticeCenter(isEnabled: true)
        var withdrawn = [String]()
        var removeTask: Task<Void, Never>?

        let targetedPosted = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-targeted-race",
            subjectText: "request:req-targeted-race",
            identity: nil,
            authorization: { .authorized },
            notificationsEnabled: { true },
            add: { _ in
                removeTask = PaykitAllowanceNotifier.removeInsufficientBalance(requestKeys: ["req-targeted-race"])
            },
            withdraw: { withdrawn.append($0) }
        )
        await removeTask?.value
        XCTAssertFalse(targetedPosted)
        XCTAssertEqual(withdrawn, ["\(PaykitPushContext.insufficientBalanceIdPrefix)req-targeted-race"])

        withdrawn.removeAll()
        let bulkPosted = await PaykitAllowanceNotifier.postInsufficientBalance(
            requestKey: "req-bulk-race",
            subjectText: "request:req-bulk-race",
            identity: nil,
            authorization: { .authorized },
            notificationsEnabled: { true },
            add: { _ in
                removeTask = PaykitAllowanceNotifier.removeAllInsufficientBalance()
            },
            withdraw: { withdrawn.append($0) }
        )
        await removeTask?.value
        XCTAssertFalse(bulkPosted)
        XCTAssertEqual(withdrawn, ["\(PaykitPushContext.insufficientBalanceIdPrefix)req-bulk-race"])
    }
}
