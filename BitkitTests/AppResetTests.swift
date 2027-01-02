@testable import Bitkit
import XCTest

@MainActor
final class AppResetTests: XCTestCase {
    func testAWipeResetsContactsBeforeThePaykitWalletStops() async throws {
        let contacts = ContactsManager()
        contacts.shouldOpenAddContactSheet = true
        var resetBeforeStop: Bool?

        try await AppReset.withPubkySessionsHeld(PubkySessionService(), contacts: contacts, stopPaykitWallet: {
            resetBeforeStop = !contacts.shouldOpenAddContactSheet
        }) {}

        XCTAssertEqual(resetBeforeStop, true)
    }

    func testNoMessageAboutAPaymentOutlivesAWipe() async throws {
        await hideToasts()
        PaykitAppOutcomeEffects.show(.paid)

        try await AppReset.withPubkySessionsHeld(PubkySessionService(), contacts: nil, stopPaykitWallet: {
            PaykitAppOutcomeEffects.show(.contactPaymentFailed)
        }) {}

        let left = await hideToasts()
        XCTAssertEqual(left, [])
    }

    /// A step that fails keeps the wipe pending, and the next attempt runs it again.
    func testUsdtFilesThatStayKeepTheWipePendingAfterEveryOtherDeletion() async throws {
        let suite = "AppResetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func setWritable(_ isWritable: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: isWritable ? 0o700 : 0o500], ofItemAtPath: directory.path)
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? setWritable(true)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("usdt-old.sqlite")
        try Data("old wallet".utf8).write(to: file)
        let usdtWallet = UsdtWalletManager(storageDirectory: directory, defaults: defaults)
        try setWritable(false)

        let store = FakePinLockoutStore()
        store.pin = "1234"
        let recording = RecordingWipeExecutor(device: FakeWipedDevice(store: store))
        let executor = UsdtWipeExecutor(recording: recording, usdtWallet: usdtWallet)
        let coordinator = WipeCoordinator(store: store, makeExecutor: { executor }, retryDelays: [])

        try coordinator.begin(.userReset)
        await coordinator.waitForCurrentAttempt()

        XCTAssertEqual(coordinator.progress, .failed(.wipeUsdtFiles))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(
            recording.ranSteps.contains([.wipeKeychain, .wipeLightningStorage, .wipeDatabases, .clearPubkyState, .resetSettings]),
            "The Paykit wallet and everything else go whether or not the files do"
        )
        XCTAssertEqual(store.pin, "1234")
        XCTAssertNotNil(store.intent)

        try setWritable(true)
        coordinator.retry()
        await coordinator.waitForCurrentAttempt()

        XCTAssertEqual(coordinator.gate, .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "A retry deletes what the failed attempt left")
    }

    func testRemoteCleanupThatIgnoresCancellationDoesNotHoldTheWipe() async {
        let started = ContinuousClock.now

        await RemoteCleanup(limit: .milliseconds(50)).run { _ in
            await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
        }

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testAllRemoteStepsOfAWipeShareOneLimit() async {
        let cleanup = RemoteCleanup(limit: .seconds(60))
        for steps in 0 ..< 3 {
            var left = Duration.seconds(61)
            await cleanup.run { deadline in
                left = deadline - ContinuousClock.now
                try? await Task.sleep(for: .milliseconds(200))
            }

            let limit = Duration.seconds(60) - Duration.milliseconds(200 * steps)
            XCTAssertLessThanOrEqual(left, limit, "One limit in total, not one for each step: \(steps) before")
        }

        let spent = RemoteCleanup(limit: .milliseconds(200))
        await spent.run { _ in
            await Task.detached { try? await Task.sleep(for: .seconds(10)) }.value
        }
        var left = Duration.zero
        await spent.run { deadline in left = deadline - ContinuousClock.now }
        XCTAssertLessThanOrEqual(left, .zero, "A step that used the limit up leaves the next one none")
    }

    func testARemoteStepWithoutAnAnswerLeavesTheNextOneItsTime() async {
        let cleanup = RemoteCleanup(limit: .seconds(2))
        var hasUnregistered = false

        await cleanup.run(leaving: .milliseconds(1800)) { _ in
            await Task.detached { try? await Task.sleep(for: .seconds(10)) }.value
        }
        await cleanup.run { _ in
            guard await (try? Task.sleep(for: .milliseconds(50))) != nil else { return }
            hasUnregistered = true
        }

        XCTAssertTrue(hasUnregistered)
    }

    func testRemoteCleanupThatFinishesInTimeRunsAndLeavesTimeForTheNextStep() async {
        let cleanup = RemoteCleanup()
        var steps: [String] = []

        await cleanup.run { _ in steps.append("first") }
        let answer = await cleanup.run { _ in
            steps.append("second")
            return "answer"
        }

        XCTAssertEqual(steps, ["first", "second"])
        XCTAssertEqual(answer, "answer")
    }

    func testAWipeThatOpensTheStoredSessionHasTimeForIt() async {
        for (opensSession, seconds) in [(false, 3), (true, 15)] {
            let started = ContinuousClock.now
            var deadline = started
            await RemoteCleanup(opensSession: opensSession).run(leaving: .seconds(2)) { deadline = $0 }

            let time = deadline - started
            XCTAssertTrue(time >= .seconds(seconds) && time < .seconds(seconds + 1), "opens the session: \(opensSession), \(time)")
        }
    }

    func testABoundedWaitThatRunsOverFailsTheStep() async {
        let started = ContinuousClock.now

        await assertThrowsAsync {
            try await AppReset.bounded("test", timeout: .milliseconds(50)) {
                await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
            }
        }

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testTheSettingsStepKeepsOnlyTheRemovalsThatWereAskedFor() throws {
        let domain = "AppResetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { defaults.removePersistentDomain(forName: domain) }
        let asked = "pubky" + String(repeating: "y", count: 52)
        PaykitV01Endpoints.askForRemoval(identity: asked, defaults: defaults)
        defaults.set(true, forKey: PaykitV01Endpoints.owedKey)
        defaults.set(["pubky" + String(repeating: "b", count: 52)], forKey: PaykitV01Endpoints.owedIdentitiesKey)
        defaults.set("setting", forKey: "setting")

        // Twice, as a wipe that is cut off after this step runs it again.
        for _ in 0 ..< 2 {
            PaykitV01Endpoints.clearPreferences(defaults, domain: domain)

            XCTAssertEqual(defaults.persistentDomain(forName: domain)?.keys.sorted(), [PaykitV01Endpoints.askedIdentitiesKey])
            XCTAssertEqual(defaults.stringArray(forKey: PaykitV01Endpoints.askedIdentitiesKey), [asked])
        }

        PaykitV01Endpoints.settleOwedRemoval(removedFor: asked, defaults: defaults)
        defaults.set("setting", forKey: "setting")
        PaykitV01Endpoints.clearPreferences(defaults, domain: domain)

        XCTAssertNil(defaults.object(forKey: "setting"))
    }

    func testThePreferencesCountAsSavedOnlyWhereThereAreSome() throws {
        let domain = "AppResetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { defaults.removePersistentDomain(forName: domain) }

        XCTAssertFalse(PaykitV01Endpoints.arePreferencesSaved(defaults, domain: domain))
        defaults.set("setting", forKey: "setting")
        XCTAssertTrue(PaykitV01Endpoints.arePreferencesSaved(defaults, domain: domain))
    }

    func testTheKeychainStepKeepsThePinItsCounterAndTheIntent() throws {
        let kept: [KeychainEntryType] = [.securityPin, .pinFailedAttempts, .wipePending]
        snapshotAppDefaults(
            WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0),
            WalletViewModel.routingDataCleanupAttemptsKey(walletIndex: 0)
        )
        addTeardownBlock {
            for key in kept + [.bip39Mnemonic(index: 0)] {
                try? Keychain.delete(key: key)
            }
        }
        for key in kept {
            try Keychain.upsert(key: key, data: Data("kept".utf8))
        }
        try Keychain.upsert(key: .bip39Mnemonic(index: 0), data: Data("seed".utf8))

        try AppReset.wipeKeychain()

        for key in kept {
            XCTAssertEqual(try Keychain.loadString(key: key), "kept", "\(key.storageKey) must outlive the keychain step")
        }
        XCTAssertNil(try Keychain.loadString(key: .bip39Mnemonic(index: 0)))
    }
}

/// Deletes the USDT files of a real wallet in the two steps that do, and records all steps.
@MainActor
private final class UsdtWipeExecutor: WipeStepExecutor {
    private let recording: RecordingWipeExecutor
    private let usdtWallet: UsdtWalletManager

    init(recording: RecordingWipeExecutor, usdtWallet: UsdtWalletManager) {
        self.recording = recording
        self.usdtWallet = usdtWallet
    }

    func withWipeScope(_ steps: () async throws -> Void) async throws {
        try await recording.withWipeScope(steps)
    }

    func withLocalStateWipeScope(_ steps: () async throws -> Void) async throws {
        try await recording.withLocalStateWipeScope(steps)
    }

    func run(_ step: WipeStep) async throws {
        try await recording.run(step)
        switch step {
        case .resetLocalServices: try? await usdtWallet.wipe()
        case .wipeUsdtFiles: try await usdtWallet.wipe()
        default: break
        }
    }

    func finish(reason: WipeReason?) {
        recording.finish(reason: reason)
    }
}
