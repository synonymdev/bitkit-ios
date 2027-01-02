@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

/// Deletions and saves of a contact while the wallet's server gives no answer.
@MainActor
final class ContactChangeWaitTests: XCTestCase {
    private var alice = Key(publicKey: "", bytes: Data())
    private var bob = Key(publicKey: "", bytes: Data())
    private let owner = "pubky" + String(repeating: "o", count: 52)
    private let nextOwner = "pubky" + String(repeating: "n", count: 52)
    /// Nil when it can't be read.
    private lazy var identity: String? = owner
    private let signIn = SignIn()
    private var leaving: [Bool] = []
    /// What happens once Alice's deletion ended.
    private var onceGone: () -> Void = {}
    private var pauseChecks = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        try isolatePaykitStorage()
        for key in [ContactEdits.key, ContactEdits.olderKey, DeletedContacts.key, RememberedContacts.key] {
            snapshotAppDefaults(key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        (alice, bob) = try (key(1), key(2))
    }

    // MARK: - Deletions

    func testTheScreenDoesntWaitForAnyStepOfADeletionAndTheDeletionGoesOn() async throws {
        for step in Step.allCases where step != .keep {
            UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
            leaving = []
            let wallet = StepWallet(kept: [alice.bytes], granted: [alice.bytes])
            let (manager, host) = makeManager(wallet)
            try await manager.loadContacts(for: owner)
            if step == .turn {
                await wallet.hold(.keep)
                Task { try? await host.saveContact(publicKey: self.bob.publicKey) }
                await wallet.waitUntilHeld()
            } else {
                await wallet.hold(step)
            }

            let told = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }

            assertUnconfirmed(told, "\(step)")
            XCTAssertEqual(manager.contacts.map(\.publicKey), [alice.publicKey], "\(step)")
            XCTAssertFalse(manager.isRemoving(publicKey: alice.publicKey), "\(step): their screen closes once they are gone")
            XCTAssertEqual(isNoted(alice), step == .removeKept, "\(step): also if the app ends now")
            XCTAssertEqual(leaving, [true], "\(step)")

            await wallet.release()
            try await waitUntil { manager.contacts.isEmpty }
            let kept = await wallet.kept
            XCTAssertFalse(kept.contains(alice.bytes), "\(step)")
            XCTAssertTrue(isNoted(alice), "\(step)")
            XCTAssertEqual(leaving, [true, false], "\(step)")
        }
    }

    func testAContactIsNoLongerNotedWhenTheirDeletionIsRefusedAfterTheWait() async throws {
        // Without an answer to the removal itself, and to the question whether the wallet still has them.
        for step in [Step.removeKept, .list] {
            leaving = []
            let wallet = StepWallet(kept: [alice.bytes])
            let (manager, _) = makeManager(wallet)
            try await manager.loadContacts(for: owner)
            await wallet.fail(.removeKept, with: Refused())
            await wallet.hold(step, after: step == .list ? 1 : 0)

            let told = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }

            assertUnconfirmed(told, "\(step)")
            await wallet.waitUntilHeld()
            XCTAssertTrue(isNoted(alice), "\(step)")
            await wallet.release()
            try await waitUntil { !self.isNoted(self.alice) }
            XCTAssertEqual(manager.contacts.map(\.publicKey), [alice.publicKey], "\(step)")
            XCTAssertEqual(leaving, [true, false], "\(step)")
        }
    }

    func testAContactWhoseRemovalWasNeverTriedIsNotNoted() async throws {
        let kept = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1])))
        // Paykit removes the reply grant later, which leaves a contact one.
        for (step, error) in [(Step.list, Refused()), (.removeReply, Refused()), (.removeReply, kept)] as [(Step, Error)] {
            let name = "\(step), \(error)"
            let wallet = StepWallet(kept: [alice.bytes], granted: [alice.bytes])
            let (manager, _) = makeManager(wallet, isSilent: false)
            try await manager.loadContacts(for: owner)
            await wallet.fail(step, with: error)

            let result = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }

            XCTAssertThrowsError(try XCTUnwrap(result).get(), name) {
                XCTAssertNotEqual($0 as? PaykitContactsError, .unconfirmed, name)
                XCTAssertEqual($0 is Refused, error is Refused, name)
            }
            XCTAssertFalse(isNoted(alice), name)
            let calls = await wallet.calls
            XCTAssertEqual(calls.count(where: { $0 == .list }), 2, "\(name): after the load and its own read it asks nothing more")
        }
    }

    func testWhatAnotherPhoneNotedMeanwhileStays() async throws {
        let wallet = StepWallet(kept: [alice.bytes], granted: [alice.bytes])
        let (manager, _) = makeManager(wallet)
        try await manager.loadContacts(for: owner)
        await wallet.fail(.removeReply, with: Refused())
        await wallet.hold(.removeReply)

        let removal = Task { try await manager.removeContact(publicKey: self.alice.publicKey) }
        await wallet.waitUntilHeld()
        DeletedContacts().merge([owner: [alice.publicKey]])
        await wallet.release()

        _ = await removal.result
        try await waitUntil { self.leaving == [true, false] }
        XCTAssertTrue(isNoted(alice))
    }

    func testARemovalPaykitMayStillSendIsToldAsUnconfirmedAndTheContactGoesOnceItIsRead() async throws {
        for error in [
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")),
            .RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1]))),
        ] {
            let wallet = StepWallet(kept: [alice.bytes])
            let (manager, _) = makeManager(wallet, isSilent: false)
            try await manager.loadContacts(for: owner)
            await wallet.fail(.removeKept, with: error)
            await wallet.hold(.list, after: 1)

            let told = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }

            assertUnconfirmed(told, "\(error)")
            // It asks nothing more, which would have no answer.
            try await waitUntil { self.leaving.last == false }
            await wallet.release()
            XCTAssertEqual(manager.contacts.map(\.publicKey), [alice.publicKey], "\(error)")
            await wallet.forget(alice.bytes)
            try await manager.loadContacts(for: owner)
            XCTAssertTrue(manager.contacts.isEmpty, "\(error)")
            XCTAssertTrue(isNoted(alice), "\(error)")
        }
    }

    func testARemovalPaykitMayStillSendIsToldAsUnconfirmedAlsoWhileTheIdentityCantBeRead() async throws {
        identity = nil
        let kept = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1])))
        let ends: [(step: Step, error: Error, mayGo: Bool)] = [
            (.removeKept, WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), true),
            (.removeKept, kept, true),
            (.removeKept, Refused(), false),
            // Paykit removes the reply grant later, which leaves a contact one.
            (.removeReply, kept, false),
        ]
        for (step, error, mayGo) in ends {
            let name = "\(step), \(error)"
            let wallet = StepWallet(kept: [alice.bytes], granted: [alice.bytes])
            let (manager, _) = makeManager(wallet, isSilent: false)
            try await manager.loadContacts(for: owner)
            await wallet.fail(step, with: error)

            let told = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }

            XCTAssertThrowsError(try XCTUnwrap(told).get(), name) {
                XCTAssertEqual($0 as? PaykitContactsError == .unconfirmed, mayGo, "\(name): \($0)")
            }
            XCTAssertEqual(manager.contacts.map(\.publicKey), [alice.publicKey], name)
            let reads = await wallet.calls.count(where: { $0 == .list })
            XCTAssertEqual(reads, 2, "\(name): after the load and its own read it asks nothing more")
        }
    }

    func testAnotherTapOnDeleteWaitsForTheRunningDeletion() async throws {
        let wallet = StepWallet(kept: [alice.bytes])
        // Whether there is no sign of an answer, and how often a waiting screen asked for one.
        let signs = OSAllocatedUnfairLock(initialState: (isSilent: true, asked: 0))
        let (manager, _) = makeManager(open: OpenWallet(wallet), isSilent: {
            signs.withLock {
                $0.asked += 1
                return $0.isSilent
            }
        })
        try await manager.loadContacts(for: owner)
        await wallet.hold(.removeKept)

        for _ in 0 ..< 2 {
            let told = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }
            assertUnconfirmed(told)
        }
        signs.withLock { $0 = (false, 0) }
        let last = Task { try await manager.removeContact(publicKey: self.alice.publicKey) }
        try await waitUntil { signs.withLock { $0.asked } > 0 }
        await wallet.release()

        try await last.value
        XCTAssertTrue(manager.contacts.isEmpty)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.list, .withdrawList, .list, .removeKept], "The load, and one deletion")
        XCTAssertEqual(leaving, [true, false])
    }

    func testAContactLeavesFromTheirDeletionOnWhileItWaitsForTheirAddition() async throws {
        for isSignedOut in [false, true] {
            let variant = isSignedOut ? "signed out" : "signed in"
            leaving = []
            let wallet = StepWallet()
            let (manager, host) = makeManager(wallet)
            try await manager.loadContacts(for: owner)
            await wallet.hold(.keep)
            let save = Task { try await manager.addContact(publicKey: self.alice.publicKey, existingProfile: self.profile(self.alice, "Alice")) }
            // Also when the test ends early: nothing begun here may call back during a later test.
            addTeardownBlock { @MainActor in
                save.cancel()
                await wallet.release()
                let ended: Void? = await withDeadline(.seconds(30)) {
                    _ = await save.result
                    while self.leaving.last == true, !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    await host.changesEnded()
                }
                XCTAssertNotNil(ended, "\(variant), at the end: a change was still under way after 30 seconds")
            }
            // The screen can be told before the addition got as far as its save, which the rest of this takes for granted.
            guard try await wallet.holdsACall(within: .seconds(30)) else {
                return XCTFail("\(variant), addition: its save was not begun after 30 seconds")
            }
            await assertUnconfirmed(toldInTime { try await save.value }, "\(variant), addition")
            XCTAssertEqual(leaving, [], "\(variant), addition")

            await assertUnconfirmed(toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }, "\(variant), removal")
            XCTAssertEqual(leaving, [true], "\(variant), removal: it waits for the addition")

            if isSignedOut {
                signIn.change()
                manager.reset()
            }
            let early = await wallet.calls
            XCTAssertEqual(early, [.list, .list, .keep], "\(variant), before release: one save under way and nothing of the removal")
            await wallet.release()
            try await waitUntil(stage: "\(variant), after release") { self.leaving == [true, false] }
            let kept = await wallet.kept
            XCTAssertEqual(kept, isSignedOut ? [alice.bytes] : [], "\(variant), after release: signed out it isn't made any more")
            let calls = await wallet.calls
            XCTAssertEqual(calls.count(where: { $0 == .keep }), 1, "\(variant), after release")
        }
    }

    func testARefusalForAPauseThatNoScreenTellsHasTheWalletAskedForIt() async throws {
        for isTold in [true, false] {
            pauseChecks = 0
            leaving = []
            let wallet = StepWallet(kept: [alice.bytes])
            let (manager, _) = makeManager(wallet, isSilent: !isTold)
            try await manager.loadContacts(for: owner)
            await wallet.fail(.removeKept, with: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")))
            if !isTold {
                await wallet.hold(.removeKept)
            }

            let told = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }

            XCTAssertThrowsError(try XCTUnwrap(told).get()) {
                XCTAssertEqual(PaykitWalletPause.isRefusal($0), isTold, "\($0)")
            }
            XCTAssertEqual(pauseChecks, 0, "The screen's message has it asked")
            await wallet.release()
            try await waitUntil { self.leaving == [true, false] && self.pauseChecks == (isTold ? 0 : 1) }
        }
    }

    // MARK: - Saves

    func testTheScreenDoesntWaitForAnyStepOfASaveAndTheLastProfileIsListedOnce() async throws {
        for step in [Step.opening, .turn, .list, .keep] {
            try DeletedContacts().add(alice.publicKey, of: owner)
            let wallet = StepWallet()
            let (manager, host) = makeManager(wallet)
            try await manager.loadContacts(for: owner)
            if step == .turn {
                await wallet.hold(.keep)
                Task { try? await host.saveContact(publicKey: self.bob.publicKey) }
                await wallet.waitUntilHeld()
            } else {
                await wallet.hold(step)
            }

            for name in ["First", "Last"] {
                let told = await toldInTime {
                    try await manager.addContact(publicKey: self.alice.publicKey, existingProfile: self.profile(self.alice, name))
                }
                assertUnconfirmed(told, "\(step)")
                XCTAssertTrue(manager.contacts.isEmpty, "\(step)")
            }
            if step == .keep {
                // As a refresh shows them before the save ends.
                manager.contacts = [Bitkit.PubkyContact(publicKey: alice.publicKey, profile: profile(alice, "Older"))]
            }

            await wallet.release()
            try await waitUntil { manager.contacts.first.map { $0.profile.name != "Older" } == true }
            XCTAssertEqual(manager.contacts.map(\.profile.name), ["Last"], "\(step)")
            XCTAssertFalse(isNoted(alice), "\(step)")
            let saves = await wallet.calls.count(where: { $0 == .keep })
            XCTAssertEqual(saves, step == .turn ? 2 : 1, "\(step): saved once")
        }
    }

    func testAnAdditionPaykitMayStillSendIsToldAsUnconfirmedAndTheContactIsListedOnceItIsRead() async throws {
        let ends: [(error: Error, mayArrive: Bool)] = [
            (WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), true),
            (WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1]))), true),
            (WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_offline")), false),
        ]
        for (error, mayArrive) in ends {
            let wallet = StepWallet()
            let (manager, _) = makeManager(wallet, isSilent: false)
            try await manager.loadContacts(for: owner)
            await wallet.fail(.keep, with: error)

            // No call of this wallet goes unanswered here, so the limit only ends a test that hangs: a slow machine passes a short one.
            let told = await toldInTime(within: .seconds(30)) {
                try await manager.addContact(publicKey: self.alice.publicKey, existingProfile: self.profile(self.alice, "Alice"))
            }

            XCTAssertThrowsError(try XCTUnwrap(told, "\(error): still not told after 30 seconds").get()) {
                XCTAssertEqual($0 as? PaykitContactsError == .unconfirmed, mayArrive, "\(error): \($0)")
            }
            XCTAssertTrue(manager.contacts.isEmpty, "\(error)")
            await wallet.add(alice.bytes)
            try await manager.loadContacts(for: owner)
            XCTAssertEqual(manager.contacts.map(\.publicKey), [alice.publicKey], "\(error)")
        }
    }

    func testAnAdditionThatEndsBeforeItsSaveBeganIsToldAsFailed() async throws {
        let wallet = StepWallet()
        let (manager, _) = makeManager(wallet, isSilent: false)
        try await manager.loadContacts(for: owner)
        await wallet.fail(.list, with: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))

        // The wallet answers every call here, so the limit only ends a test that hangs.
        let told = await toldInTime(within: .seconds(30)) {
            try await manager.addContact(publicKey: self.alice.publicKey, existingProfile: self.profile(self.alice, "Alice"))
        }

        XCTAssertThrowsError(try XCTUnwrap(told, "still not told after 30 seconds").get()) {
            guard case let WalletError.RetryLater(failure) = $0 else { return XCTFail("It failed with \($0)") }
            XCTAssertEqual(failure.code(), "transport_no_answer")
            XCTAssertNil(failure.keptBatch())
        }
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.list, .list, .list], "The load, the read before the save, and the read after its failure")
        XCTAssertFalse(calls.contains(.keep))
        XCTAssertTrue(manager.contacts.isEmpty)
    }

    func testTheLastOfASaveAndADeletionCounts() async throws {
        for isDeletedLast in [true, false] {
            UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
            let wallet = StepWallet(kept: isDeletedLast ? [] : [alice.bytes])
            let (manager, _) = makeManager(wallet)
            try await manager.loadContacts(for: owner)
            let contact = Bitkit.PubkyContact(publicKey: alice.publicKey, profile: profile(alice, "Alice"))
            let save = { try await manager.addContact(publicKey: contact.publicKey, existingProfile: contact.profile) }
            let delete = { try await manager.removeContact(publicKey: contact.publicKey) }

            await wallet.hold(isDeletedLast ? .keep : .removeKept)
            await assertUnconfirmed(toldInTime(isDeletedLast ? save : delete))
            // As another phone's change shows them, or no longer does.
            manager.contacts = isDeletedLast ? [contact] : []
            await assertUnconfirmed(toldInTime(isDeletedLast ? delete : save))
            await wallet.release()

            try await waitUntil { manager.contacts.isEmpty == isDeletedLast && self.isNoted(self.alice) == isDeletedLast }
            let kept = await wallet.kept
            XCTAssertEqual(kept.isEmpty, isDeletedLast)
        }
    }

    // MARK: - Another identity or wallet

    func testASignOutDuringTheWaitKeepsTheLateEndOutOfTheNextIdentity() async throws {
        // Only a removal the wallet was asked for is noted, which the next sign-in with this pubky goes by.
        for (step, noted) in [(Step.list, [:]), (.removeKept, [owner: [alice.publicKey]])] {
            try await assertALateEndTouchesNothing(at: step, noted: noted) { manager in
                self.signIn.change()
                manager.reset()
            }
        }
    }

    func testTheEndOfAChangeIsntToldOnceTheSessionEndedRightAfterIt() async throws {
        for refusal in [nil, Refused()] as [Error?] {
            let wallet = StepWallet(kept: [alice.bytes])
            let (manager, _) = makeManager(wallet, isSilent: false)
            try await manager.loadContacts(for: owner)
            if let refusal {
                await wallet.fail(.removeKept, with: refusal)
            }
            // Before the screen goes on, which waits for the same thread.
            onceGone = { Task { self.signIn.change() } }

            let end = await toldInTime { try await manager.removeContact(publicKey: self.alice.publicKey) }

            XCTAssertThrowsError(try XCTUnwrap(end).get(), "\(String(describing: refusal))") {
                XCTAssertTrue($0 is CancellationError, "\($0)")
            }
        }
    }

    func testAWipeDuringTheWaitDoesntWaitForItAndKeepsTheLateEndOutOfTheNextWallet() async throws {
        for step in [Step.list, .removeKept] {
            try await assertALateEndTouchesNothing(at: step, noted: [:]) { manager in
                let wiped: Void? = await withDeadline(.seconds(2)) {
                    try? await AppReset.withPubkySessionsHeld(PubkySessionService(), contacts: manager, stopPaykitWallet: {}, stopSwapWork: {}) {
                        UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
                    }
                }
                XCTAssertNotNil(wiped)
                self.signIn.change()
            }
        }
    }

    /// Leaves while a deletion has no answer at `step` and a save waits behind it, their screens told already or still waiting. The
    /// next wallet has the same contact. Then the deletion is answered, first well and then with a refusal.
    private func assertALateEndTouchesNothing(
        at step: Step, noted: [String: [String]], leave: (ContactsManager) async -> Void
    ) async throws {
        for fails in [false, true] {
            for isTold in [true, false] {
                let name = "\(step), fails \(fails), told \(isTold)"
                UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
                leaving = []
                let (wallet, next) = (StepWallet(kept: [alice.bytes]), StepWallet(kept: [alice.bytes]))
                let open = OpenWallet(wallet)
                // A sign of an answer keeps the screens waiting until then.
                let isSilent = OSAllocatedUnfairLock(initialState: isTold)
                let (manager, _) = makeManager(open: open, isSilent: { isSilent.withLock { $0 } })
                try await manager.loadContacts(for: owner)
                if fails {
                    await wallet.fail(step, with: Refused())
                }
                await wallet.hold(step)
                let removal = Task { try await manager.removeContact(publicKey: self.alice.publicKey) }
                await wallet.waitUntilHeld()
                let save = Task { try await manager.addContact(publicKey: self.bob.publicKey, existingProfile: self.profile(self.bob, "Bob")) }
                // Twice by the load and by the removal, and by the save, which so belongs to this identity too.
                await open.waitUntilOpened(times: 5)
                let screens = [removal, save]
                if isTold {
                    for screen in screens {
                        await assertUnconfirmed(toldInTime { try await screen.value }, name)
                    }
                }

                await leave(manager)
                isSilent.withLock { $0 = true }
                await open.set(next)
                try await manager.loadContacts(for: nextOwner)
                if !isTold {
                    for screen in screens {
                        let end = await toldInTime { try await screen.value }
                        XCTAssertThrowsError(try XCTUnwrap(end).get(), name) {
                            XCTAssertTrue($0 is CancellationError, "\(name): nothing is told of it, \($0)")
                        }
                    }
                }
                await wallet.release()
                try await waitUntil { self.leaving == [true, false] }
                try await Task.sleep(for: .milliseconds(50))

                XCTAssertEqual(manager.contacts.map(\.publicKey), [alice.publicKey], name)
                XCTAssertEqual(DeletedContacts().all, noted, name)
                let (calls, late) = await (next.calls, wallet.calls)
                XCTAssertEqual(calls, [.list], "\(name): only the next identity's own load")
                XCTAssertFalse(late.contains(.keep), "\(name): a save that still waited isn't made")
                XCTAssertEqual(late.contains(.removeKept), step == .removeKept, name)
            }
        }
    }

    // MARK: - The message

    func testOnlyAnUnconfirmedChangeIsToldAsOne() {
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), askForPause: {})
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        ToastWindowManager.shared.hideToast()

        XCTAssertFalse(app.showContactUnconfirmed(PaykitContactsError.walletUnavailable))
        XCTAssertNil(ToastWindowManager.shared.currentToast)
        LocalizationHelper.inEnglish { XCTAssertTrue(app.showContactUnconfirmed(PaykitContactsError.unconfirmed)) }
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, "Pending")
        XCTAssertEqual(
            ToastWindowManager.shared.currentToast?.description,
            "We haven't confirmed this yet. It may still go through. Check the list before you try again."
        )
    }

    // MARK: - Helpers

    private func makeManager(_ wallet: StepWallet, isSilent: Bool = true) -> (manager: ContactsManager, host: PaykitWalletContacts) {
        makeManager(open: OpenWallet(wallet), isSilent: { isSilent })
    }

    private func makeManager(
        open: OpenWallet, isSilent: @escaping @Sendable () -> Bool
    ) -> (manager: ContactsManager, host: PaykitWalletContacts) {
        let host = PaykitWalletContacts(
            wallet: { await open.opened() },
            subscriptionEnds: { _ in
                await open.wallet.wait(at: .subscriptions)
                return []
            },
            denyListChanged: {}, contactGone: { _, _ in }, contactKept: { _ in }, contactsRead: { _ in }, requestsLeft: { _ in }
        )
        let identity = identity
        let signIn = signIn
        let manager = ContactsManager(
            contactsHost: host,
            contactLeaving: { [unowned self] in
                guard $0 == alice.publicKey else { return }
                leaving.append($1)
                if !$1 {
                    onceGone()
                }
            },
            askForPause: { [unowned self] in pauseChecks += 1 },
            answerWait: PaykitAnswerWait(limit: .milliseconds(50), lastStoreWrite: { isSilent() ? nil : .now }),
            fetchFollows: { _ in [] },
            fetchRemoteProfile: { _ in nil },
            currentIdentity: { identity },
            shopContactImporter: ShopContactImporter(
                listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false }
            ),
            legacyPaykitImport: LegacyPaykitImport(saved: PaykitWalletBackupStore(load: { nil }, save: { _ in })),
            walletStarts: PaykitWalletStarts(),
            openWalletIdentity: { nil },
            currentSignIn: { signIn.number },
            isPaykitUIEnabled: { false }
        )
        return (manager, host)
    }

    /// Nil when `change` still waits long after the limit.
    private func toldInTime(
        within limit: Duration = .seconds(2), _ change: @escaping () async throws -> Void
    ) async -> Result<Void, Error>? {
        await withDeadline(limit) {
            do {
                return try await .success(change())
            } catch {
                return .failure(error)
            }
        }
    }

    private func assertUnconfirmed(
        _ told: Result<Void, Error>?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case let .failure(error) = told else {
            return XCTFail("\(message): \(told == nil ? "still waits" : "worked")", file: file, line: line)
        }
        XCTAssertEqual(error as? PaykitContactsError, .unconfirmed, "\(message): \(error)", file: file, line: line)
    }

    private func isNoted(_ contact: Key) -> Bool {
        DeletedContacts().contains(contact.publicKey, of: owner)
    }

    private func waitUntil(
        stage: String? = nil, _ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                return XCTFail("\(stage.map { "\($0): " } ?? "")It didn't come to that", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func profile(_ contact: Key, _ name: String) -> Bitkit.PubkyProfile {
        Bitkit.PubkyProfile(publicKey: contact.publicKey, name: name, bio: "", imageUrl: nil, links: [], tags: [], status: nil)
    }

    private struct Key {
        let publicKey: String
        let bytes: Data
    }

    private func key(_ seed: UInt8) throws -> Key {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try Key(publicKey: publicKey, bytes: BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }
}

@MainActor
private final class SignIn {
    private(set) var number = 0

    func change() {
        number += 1
    }
}

private struct Refused: Error {}

/// What a change of a contact waits for, in the order of a deletion.
private enum Step: CaseIterable {
    case opening, subscriptions, turn, withdrawList, list, removeReply, removeKept, keep
}

private actor OpenWallet {
    private(set) var wallet: StepWallet
    private var openings = 0

    init(_ wallet: StepWallet) {
        self.wallet = wallet
    }

    func waitUntilOpened(times: Int) async {
        while openings < times {
            await Task.yield()
        }
    }

    func set(_ wallet: StepWallet) {
        self.wallet = wallet
    }

    func opened() async -> PaykitContactsWallet {
        let wallet = wallet
        openings += 1
        await wallet.wait(at: .opening)
        return wallet
    }
}

/// Holds one step without an answer until released, and can refuse others.
private actor StepWallet: PaykitContactsWallet {
    private(set) var kept: [Data]
    private(set) var calls: [Step] = []
    private var granted: [Data]
    private var refusals: [Step: Error] = [:]
    private var held: (step: Step, after: Int)?
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(kept: [Data] = [], granted: [Data] = []) {
        self.kept = kept
        self.granted = granted
    }

    /// `after` so many more of it were answered.
    func hold(_ step: Step, after: Int = 0) {
        held = (step, after)
    }

    func release() {
        held = nil
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func fail(_ step: Step, with error: Error) {
        refusals[step] = error
    }

    /// Another phone deleted them, or the removal arrived.
    func forget(_ peer: Data) {
        kept.removeAll { $0 == peer }
    }

    /// The addition arrived.
    func add(_ peer: Data) {
        kept.append(peer)
    }

    func waitUntilHeld() async {
        while waiting.isEmpty {
            await Task.yield()
        }
    }

    /// False when no call was held within `limit`.
    func holdsACall(within limit: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while waiting.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return !waiting.isEmpty
    }

    func wait(at step: Step) async {
        guard let held, held.step == step else { return }
        guard held.after == 0 else {
            self.held = (step, held.after - 1)
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func answer(_ step: Step) async throws {
        calls.append(step)
        await wait(at: step)
        if let refusal = refusals[step] {
            throw refusal
        }
    }

    func allowList() async throws -> AllowList {
        try await answer(.list)
        let peers = Set(kept + granted).map { peer in
            AllowedPeer(
                pubky: peer, kept: kept.contains(peer),
                reply: granted.contains(peer) ? ReplyGrant(origin: .app(appId: Data(repeating: 1, count: 16)), atMs: 1, lastUsedMs: nil) : nil
            )
        }
        return AllowList(peers: peers, deny: [], flagged: [], inviteCodes: [])
    }

    func keepPeer(peer: Data) async throws {
        try await answer(.keep)
        kept.append(peer)
    }

    func removeKeptPeer(peer: Data) async throws {
        try await answer(.removeKept)
        forget(peer)
    }

    func removeReply(peer: Data) async throws {
        try await answer(.removeReply)
        granted.removeAll { $0 == peer }
    }

    func withdrawListFrom(recipient _: Data) async throws {
        try await answer(.withdrawList)
    }

    func block(peer _: Data) async throws {}
    func unblock(peer _: Data) async throws {}
}
