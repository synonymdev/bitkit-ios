@testable import Bitkit
import Combine
import XCTest

@MainActor
final class ServerConnectionResetTests: XCTestCase {
    private let settings = SettingsViewModel.shared

    override func setUp() {
        super.setUp()
        snapshotAppDefaultsDomain()
        settings.resetToDefaults()
        addTeardownBlock { @MainActor in
            self.settings.endServerSettingsWipe()
            self.settings.resetToDefaults()
        }
    }

    func testElectrumRestartSuccessAfterResetCannotSave() async {
        await verifyLateElectrumRestart(fails: false)
    }

    func testElectrumRestartFailureAfterResetCannotOverwriteNewForm() async {
        await verifyLateElectrumRestart(fails: true)
    }

    private func verifyLateElectrumRestart(fails: Bool) async {
        let restart = ConnectionGate<Void>()
        setOldElectrumForm()
        var waitCount = 0
        let connection = Task {
            await settings.connectToElectrumServer(restartNode: { _, _ in
                await restart.wait()
                if fails {
                    throw TestError.restartFailed
                }
            }, waitForConnection: {
                waitCount += 1
            }, isNodeRunning: { true })
        }
        await restart.assertReached(by: connection)
        clearServerPreferencesAndReset()
        settings.electrumHost = "new.example.com"
        settings.electrumIsLoading = true
        restart.resume(())

        let result = await connection.value
        XCTAssertNil(result)
        XCTAssertEqual(waitCount, 0)
        XCTAssertNil(settings.electrumConfigService.getStoredServer())
        XCTAssertEqual(settings.electrumHost, "new.example.com")
        XCTAssertFalse(settings.electrumIsConnected)
        XCTAssertTrue(settings.electrumIsLoading)
    }

    func testElectrumConnectionWaitAfterResetCannotSave() async {
        let wait = ConnectionGate<Void>()
        setOldElectrumForm()
        let connection = Task {
            await settings.connectToElectrumServer(restartNode: { _, _ in }, waitForConnection: {
                await wait.wait()
            }, isNodeRunning: { true })
        }
        await wait.assertReached(by: connection)
        clearServerPreferencesAndReset()
        wait.resume(())

        let result = await connection.value
        XCTAssertNil(result)
        XCTAssertNil(settings.electrumConfigService.getStoredServer())
        XCTAssertEqual(settings.electrumCurrentServer, settings.electrumConfigService.getDefaultServer())
        XCTAssertFalse(settings.electrumIsConnected)
        XCTAssertFalse(settings.electrumIsLoading)
    }

    func testWipeDrainsRestartBlocksNewAttemptsAndAllowsConnectionsAfterward() async {
        let restart = ConnectionGate<Void>()
        let oldGeneration = settings.serverConnectionGeneration
        setOldElectrumForm()
        let connection = Task {
            await settings.connectToElectrumServer(restartNode: { _, _ in
                await restart.wait()
            }, waitForConnection: {}, isNodeRunning: { true })
        }
        await restart.assertReached(by: connection)

        let invalidated = expectation(description: "Wipe invalidates the pending connection")
        let observation = settings.$electrumIsLoading.dropFirst().filter { !$0 }.first().sink { _ in invalidated.fulfill() }
        defer { observation.cancel() }
        var wipeFinished = false
        let wipe = Task {
            await settings.beginServerSettingsWipe()
            wipeFinished = true
        }
        await fulfillment(of: [invalidated], timeout: 3)
        XCTAssertFalse(wipeFinished, "Node storage must not be wiped while a restart is still executing")
        XCTAssertFalse(settings.isCurrentServerConnection(oldGeneration))

        let blockedConnection = await settings.connectToElectrumServer(restartNode: { _, _ in
            XCTFail("No Electrum restart should start during wipe")
        }, waitForConnection: {}, isNodeRunning: { true })
        XCTAssertNil(blockedConnection)

        restart.resume(())
        await wipe.value
        let staleResult = await connection.value
        XCTAssertTrue(wipeFinished)
        XCTAssertNil(staleResult)
        clearServerPreferencesAndReset()
        settings.endServerSettingsWipe()

        setOldElectrumForm()
        let electrumResult = await settings.connectToElectrumServer(
            restartNode: { _, _ in }, waitForConnection: {}, isNodeRunning: { true }
        )
        XCTAssertEqual(electrumResult?.success, true)
        XCTAssertEqual(settings.electrumConfigService.getStoredServer()?.host, "old.example.com")
        XCTAssertTrue(settings.electrumIsConnected)
        XCTAssertFalse(settings.electrumIsLoading)
    }

    func testConnectingToTheServerInUseReportsNoUpdate() async {
        setOldElectrumForm()
        let changed = await settings.connectToElectrumServer(restartNode: { _, _ in }, waitForConnection: {}, isNodeRunning: { true })
        XCTAssertEqual(changed?.wasInUse, false)

        setOldElectrumForm()
        let again = await settings.connectToElectrumServer(restartNode: { _, _ in }, waitForConnection: {}, isNodeRunning: { true })
        XCTAssertEqual(again?.success, true)
        XCTAssertEqual(again?.wasInUse, true)
        XCTAssertTrue(settings.electrumIsConnected)

        // A failure is told whatever the server
        setOldElectrumForm()
        let failed = await settings.connectToElectrumServer(restartNode: { _, _ in }, waitForConnection: {}, isNodeRunning: { false })
        XCTAssertEqual(failed?.success, false)
        XCTAssertNotNil(failed?.errorMessage)
    }

    // MARK: - Savings and the server

    /// Steps of a change to "old.example.com", each with the server that is saved then.
    private func change(moveFails: Bool = false, restartFails: Bool = false, isRunning: Bool = true) async -> (steps: [String], success: Bool?) {
        var steps: [String] = []
        let note: (String) -> Void = {
            steps.append("\($0), \(self.settings.electrumConfigService.getStoredServer()?.host ?? "default")")
        }
        setOldElectrumForm()
        let result = await settings.connectToElectrumServer(
            restartNode: { _, _ in
                note("node")
                if restartFails {
                    throw TestError.restartFailed
                }
            },
            waitForConnection: {}, isNodeRunning: { isRunning },
            onchain: OnchainServerChange(
                move: { _ in
                    note("move")
                    if moveFails {
                        throw TestError.restartFailed
                    }
                },
                follow: { note("follow") },
                whileChoosing: { change in
                    note("begin")
                    let result = await change()
                    note("end")
                    return result
                }
            )
        )
        return (steps, result?.success)
    }

    func testSavingsMoveBeforeTheNodeAndTheServerIsSavedLast() async {
        let changed = await change()
        XCTAssertEqual(changed.success, true)
        XCTAssertEqual(changed.steps, ["begin, default", "move, default", "node, default", "end, old.example.com", "follow, old.example.com"])

        let again = await change()
        XCTAssertEqual(again.success, true)
        XCTAssertEqual(again.steps.map { $0.components(separatedBy: ",")[0] }, ["begin", "node", "end", "follow"], "Savings use it already")
    }

    func testAServerSavingsCannotUseLeavesTheNodeAlone() async {
        let failed = await change(moveFails: true)
        XCTAssertEqual(failed.success, false)
        XCTAssertEqual(failed.steps, ["begin, default", "move, default", "end, default", "follow, default"])
    }

    func testAFailedNodeTakesSavingsBack() async {
        for (restartFails, isRunning) in [(true, true), (false, false)] {
            let failed = await change(restartFails: restartFails, isRunning: isRunning)
            XCTAssertEqual(failed.success, false)
            XCTAssertEqual(failed.steps, ["begin, default", "move, default", "node, default", "end, default", "follow, default"])
        }
    }

    func testInvalidSettingsStillReturnFailureInsteadOfCancellation() async {
        settings.electrumHost = ""
        let electrum = await settings.connectToElectrumServer(restartNode: { _, _ in
            XCTFail("Invalid host should not restart the node")
        }, waitForConnection: {}, isNodeRunning: { true })
        XCTAssertEqual(electrum?.success, false)
        XCTAssertFalse(settings.electrumIsLoading)
    }

    func testConnectionFailuresStillReturnResultsAndClearLoading() async {
        setOldElectrumForm()
        let electrumFailure = await settings.connectToElectrumServer(restartNode: { _, _ in
            throw TestError.restartFailed
        }, waitForConnection: {}, isNodeRunning: { true })
        XCTAssertEqual(electrumFailure?.success, false)
        XCTAssertFalse(settings.electrumIsLoading)

        setOldElectrumForm()
        let stoppedNode = await settings.connectToElectrumServer(
            restartNode: { _, _ in }, waitForConnection: {}, isNodeRunning: { false }
        )
        XCTAssertEqual(stoppedNode?.success, false)
        XCTAssertFalse(settings.electrumIsLoading)
    }

    func testCallerCancellationStopsConnectionAndClearsLoadingWithoutReset() async {
        let restart = ConnectionGate<Void>()
        setOldElectrumForm()
        let connection = Task {
            await settings.connectToElectrumServer(restartNode: { _, _ in
                await restart.wait()
            }, waitForConnection: {
                XCTFail("Cancelled request must not wait for the connection")
            }, isNodeRunning: { true })
        }
        await restart.assertReached(by: connection)
        connection.cancel()
        restart.resume(())

        let result = await connection.value
        XCTAssertNil(result)
        XCTAssertNil(settings.electrumConfigService.getStoredServer())
        XCTAssertFalse(settings.electrumIsLoading)
    }

    private func clearServerPreferencesAndReset() {
        UserDefaults.standard.removeObject(forKey: "electrumServer")
        UserDefaults.standard.removeObject(forKey: "rapidGossipSyncUrl")
        settings.resetToDefaults()
    }

    private func setOldElectrumForm() {
        settings.electrumHost = "old.example.com"
        settings.electrumPort = "50001"
        settings.electrumSelectedProtocol = .tcp
    }

    private enum TestError: Error {
        case restartFailed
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
