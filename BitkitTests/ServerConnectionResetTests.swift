@testable import Bitkit
import BitkitCore
import Combine
import XCTest

@MainActor
final class ServerConnectionResetTests: XCTestCase {
    private let settings = SettingsViewModel.shared

    override func setUp() {
        super.setUp()
        snapshotAppDefaultsDomain()
        settings.resetToDefaults()
        // The record is in the keychain, which the tests leave alone
        let forget = settings.forgetRecoveryServer
        settings.forgetRecoveryServer = {}
        addTeardownBlock { @MainActor in
            self.settings.forgetRecoveryServer = forget
            self.settings.endServerSettingsWipe()
            self.settings.resetToDefaults()
        }
    }

    /// A change that only asks `move`.
    private func moving(_ move: @escaping @MainActor (String) async throws -> Void) -> OnchainServerChange {
        OnchainServerChange(move: move, follow: {}, whileChoosing: { change in await change() })
    }

    func testAMoveThatSucceedsAfterAResetCannotSave() async {
        await verifyLateMove(fails: false)
    }

    func testAMoveThatFailsAfterAResetCannotOverwriteTheNewForm() async {
        await verifyLateMove(fails: true)
    }

    private func verifyLateMove(fails: Bool) async {
        settings.forgetRecoveryServer = { XCTFail("The late answer changed the recovery record of the new wallet") }
        let move = ConnectionGate<Void>()
        setOldElectrumForm()
        let connection = Task {
            await settings.connectToElectrumServer(onchain: moving { _ in
                await move.wait()
                if fails {
                    throw TestError.moveFailed
                }
            })
        }
        await move.assertReached(by: connection)
        clearServerPreferencesAndReset()
        settings.electrumHost = "new.example.com"
        settings.electrumIsLoading = true
        move.resume(())

        let result = await connection.value
        XCTAssertNil(result)
        XCTAssertNil(settings.electrumConfigService.getStoredServer())
        XCTAssertEqual(settings.electrumHost, "new.example.com")
        XCTAssertFalse(settings.electrumIsConnected)
        XCTAssertTrue(settings.electrumIsLoading)
    }

    func testAWipeWaitsForTheMoveBlocksNewAttemptsAndAllowsConnectionsAfterward() async {
        var forgotTheRecord = false
        settings.forgetRecoveryServer = { forgotTheRecord = true }
        let move = ConnectionGate<Void>()
        let oldGeneration = settings.serverConnectionGeneration
        setOldElectrumForm()
        let connection = Task {
            await settings.connectToElectrumServer(onchain: moving { _ in await move.wait() })
        }
        await move.assertReached(by: connection)

        let invalidated = expectation(description: "Wipe invalidates the pending connection")
        let observation = settings.$electrumIsLoading.dropFirst().filter { !$0 }.first().sink { _ in invalidated.fulfill() }
        defer { observation.cancel() }
        var wipeFinished = false
        let wipe = Task {
            await settings.beginServerSettingsWipe()
            wipeFinished = true
        }
        await fulfillment(of: [invalidated], timeout: 3)
        XCTAssertFalse(wipeFinished, "The wallet must not be wiped while it moves to another server")
        XCTAssertFalse(settings.isCurrentServerConnection(oldGeneration))

        let blockedConnection = await settings.connectToElectrumServer(onchain: moving { _ in
            XCTFail("No move should start during a wipe")
        })
        XCTAssertNil(blockedConnection)

        move.resume(())
        await wipe.value
        let staleResult = await connection.value
        XCTAssertTrue(wipeFinished)
        XCTAssertNil(staleResult)
        XCTAssertNil(settings.electrumConfigService.getStoredServer(), "The late answer saved the server for the new wallet")
        XCTAssertFalse(forgotTheRecord, "The late answer changed the recovery record of the new wallet")
        clearServerPreferencesAndReset()
        settings.endServerSettingsWipe()

        setOldElectrumForm()
        let electrumResult = await settings.connectToElectrumServer(onchain: moving { _ in })
        XCTAssertEqual(electrumResult?.success, true)
        XCTAssertTrue(forgotTheRecord)
        XCTAssertEqual(settings.electrumConfigService.getStoredServer()?.host, "old.example.com")
        XCTAssertTrue(settings.electrumIsConnected)
        XCTAssertFalse(settings.electrumIsLoading)
    }

    func testConnectingToTheServerInUseReportsNoUpdate() async {
        setOldElectrumForm()
        let changed = await settings.connectToElectrumServer(onchain: moving { _ in })
        XCTAssertEqual(changed?.wasInUse, false)

        setOldElectrumForm()
        let again = await settings.connectToElectrumServer(onchain: moving { _ in })
        XCTAssertEqual(again?.success, true)
        XCTAssertEqual(again?.wasInUse, true)
        XCTAssertTrue(settings.electrumIsConnected)

        // A failure is told whatever the server
        setOldElectrumForm()
        let failed = await settings.connectToElectrumServer(onchain: moving { _ in throw TestError.moveFailed })
        XCTAssertEqual(failed?.success, false)
    }

    // MARK: - Closed Savings

    private struct ClosedSavingsChange {
        let result: ElectrumConnectionResult?
        let wallet: FakeOnchainWallet?
        let forgotTheRecord: Bool
        let oldServer: String
    }

    /// A change to "old.example.com" while Savings are closed. `opens` prepares the wallet they open with, nil when they
    /// cannot open.
    private func changeWhileClosed(opens prepare: ((FakeOnchainWallet) -> Void)?) async throws -> ClosedSavingsChange {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("server-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let log = CallLog()
        let core = FakeOnchainCore(log: log)
        let environment = FakeSettings(directory: directory, log: log)
        try environment.markCreated()
        let service = OnchainWalletService(
            core: core.seam, environment: environment.seam,
            floorStore: OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors.json") }),
            createdMark: environment.createdMark
        )
        var wallet: FakeOnchainWallet?
        if let prepare {
            let opened = core.willOpen()
            prepare(opened)
            wallet = opened
        } else {
            core.willFail(.Internal(reason: "closed"))
        }
        var forgot = false
        settings.forgetRecoveryServer = { forgot = true }
        setOldElectrumForm()
        let result = await settings.connectToElectrumServer(onchain: moving { url in
            try await OnchainServerChange.move(to: url, wallet: service) { _ = try? await service.open(walletIndex: 0) }
        })
        return ClosedSavingsChange(result: result, wallet: wallet, forgotTheRecord: forgot, oldServer: environment.electrumUrl)
    }

    private func assertNothingChanged(_ change: ClosedSavingsChange, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(change.result?.success, false, file: file, line: line)
        XCTAssertNil(settings.electrumConfigService.getStoredServer(), file: file, line: line)
        XCTAssertFalse(change.forgotTheRecord, file: file, line: line)
        XCTAssertFalse(settings.electrumIsConnected, file: file, line: line)
    }

    func testClosedSavingsOpenAndAskTheServerBeforeItIsSaved() async throws {
        let change = try await changeWhileClosed { _ in }
        XCTAssertEqual(change.result?.success, true)
        XCTAssertEqual(change.wallet?.calls.contains("sync"), true)
        XCTAssertEqual(change.wallet?.electrumUrl, settings.electrumConfigService.getStoredServer()?.fullUrl)
        XCTAssertTrue(change.forgotTheRecord)
        XCTAssertTrue(settings.electrumIsConnected)
    }

    func testClosedSavingsThatCannotOpenRefuseTheServer() async throws {
        let change = try await changeWhileClosed(opens: nil)
        assertNothingChanged(change)
        XCTAssertEqual(change.result?.errorMessage, t("wallet__onchain_unavailable"))
    }

    func testAnUnreachableServerIsNotSavedWhenSavingsWereClosed() async throws {
        let change = try await changeWhileClosed { $0.syncError = OnchainWalletError.Connection(reason: "down") }
        assertNothingChanged(change)
        XCTAssertEqual(change.wallet?.electrumUrl, change.oldServer)
    }

    func testAServerOfAnotherNetworkIsNotSavedWhenSavingsWereClosed() async throws {
        let change = try await changeWhileClosed { $0.syncError = OnchainWalletError.ServerNetworkMismatch }
        assertNothingChanged(change)
        XCTAssertEqual(change.wallet?.electrumUrl, change.oldServer)
    }

    // MARK: - Savings and the server

    /// Steps of a change to "old.example.com", each with the server that is saved then.
    private func change(moveFails: Bool = false) async -> (steps: [String], success: Bool?) {
        var steps: [String] = []
        let note: (String) -> Void = {
            steps.append("\($0), \(self.settings.electrumConfigService.getStoredServer()?.host ?? "default")")
        }
        settings.forgetRecoveryServer = { note("forget") }
        setOldElectrumForm()
        let result = await settings.connectToElectrumServer(onchain: OnchainServerChange(
            move: { _ in
                note("move")
                if moveFails {
                    throw TestError.moveFailed
                }
            },
            follow: { note("follow") },
            whileChoosing: { change in
                note("begin")
                let result = await change()
                note("end")
                return result
            }
        ))
        return (steps, result?.success)
    }

    func testTheServerIsSavedOnceSavingsReachedIt() async {
        let changed = await change()
        XCTAssertEqual(changed.success, true)
        XCTAssertEqual(changed.steps, [
            "begin, default", "move, default", "forget, old.example.com", "end, old.example.com", "follow, old.example.com",
        ])
        XCTAssertTrue(settings.electrumConfigService.hasReachedCurrentServer)

        let again = await change()
        XCTAssertEqual(again.success, true)
        XCTAssertEqual(
            again.steps.map { $0.components(separatedBy: ",")[0] }, ["begin", "move", "forget", "end", "follow"],
            "Savings are asked for the server in use too"
        )
    }

    func testAServerSavingsCannotUseIsNotSaved() async {
        let failed = await change(moveFails: true)
        XCTAssertEqual(failed.success, false)
        XCTAssertEqual(failed.steps, ["begin, default", "move, default", "end, default", "follow, default"])
        XCTAssertFalse(settings.electrumIsLoading)
    }

    func testInvalidSettingsStillReturnFailureInsteadOfCancellation() async {
        settings.electrumHost = ""
        let electrum = await settings.connectToElectrumServer(onchain: moving { _ in XCTFail("Invalid host should not move the wallet") })
        XCTAssertEqual(electrum?.success, false)
        XCTAssertFalse(settings.electrumIsLoading)
    }

    func testCallerCancellationStopsConnectionAndClearsLoadingWithoutReset() async {
        let move = ConnectionGate<Void>()
        setOldElectrumForm()
        let connection = Task {
            await settings.connectToElectrumServer(onchain: moving { _ in await move.wait() })
        }
        await move.assertReached(by: connection)
        connection.cancel()
        move.resume(())

        let result = await connection.value
        XCTAssertNil(result)
        XCTAssertNil(settings.electrumConfigService.getStoredServer())
        XCTAssertFalse(settings.electrumIsLoading)
    }

    private func clearServerPreferencesAndReset() {
        UserDefaults.standard.removeObject(forKey: "electrumServer")
        settings.resetToDefaults()
    }

    private func setOldElectrumForm() {
        settings.electrumHost = "old.example.com"
        settings.electrumPort = "50001"
        settings.electrumSelectedProtocol = .tcp
    }

    private enum TestError: Error {
        case moveFailed
    }
}

/// Holds a connection at one of its suspension points. Waiting for it to get there has no time limit: on a slow runner it
/// can take seconds, and a connection that returns without getting there fails the test at once.
@MainActor
private final class ConnectionGate<Value> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var hasStarted = false
    private var reachedWaiter: CheckedContinuation<Bool, Never>?

    func wait() async -> Value {
        await withCheckedContinuation {
            continuation = $0
            hasStarted = true
            reachedWaiter?.resume(returning: true)
            reachedWaiter = nil
        }
    }

    func resume(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }

    func assertReached(by connection: Task<some Sendable, Never>, file: StaticString = #filePath, line: UInt = #line) async {
        let reached = await reached(by: connection)
        XCTAssertTrue(reached, "The connection returned before reaching the gate", file: file, line: line)
    }

    private func reached(by connection: Task<some Sendable, Never>) async -> Bool {
        guard !hasStarted else { return true }
        Task {
            _ = await connection.value
            reachedWaiter?.resume(returning: hasStarted)
            reachedWaiter = nil
        }
        return await withCheckedContinuation { reachedWaiter = $0 }
    }
}
