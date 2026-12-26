@testable import Bitkit
import BitkitCore
import Combine
import XCTest

/// How a Trezor session makes way for another vendor: a foreground reconnect reads as active from the
/// moment it is started, and releasing the session or wiping the wallet cancels it before it runs.
@MainActor
final class TrezorManagerSessionTests: XCTestCase {
    func testAForegroundReconnectReadsAsActiveBeforeItFirstRuns() {
        let manager = TrezorManager()

        manager.startAutoReconnect()

        XCTAssertTrue(manager.isSessionActive)
    }

    func testAConnectWaitsForAStaleDisconnectInFlight() async throws {
        let manager = TrezorManager()
        manager.staleDisconnectsInFlight = 1
        let wait = Task { try await manager.waitForStaleDisconnects() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(wait.isCancelled)

        manager.staleDisconnectsInFlight = 0

        try await wait.value
    }

    func testAConnectFailsOnceWhenAStaleDisconnectDoesNotFinish() async throws {
        let manager = TrezorManager()
        manager.staleDisconnectsInFlight = 1

        do {
            try await manager.waitForStaleDisconnects(limit: .milliseconds(100))
            XCTFail("no error")
        } catch {
            XCTAssertEqual((error as? Bitkit.AppError)?.message, "Reconnect Hardware Device", "\(error)")
        }

        // The disconnect that hangs is no longer counted, so the next connect goes ahead
        XCTAssertEqual(manager.staleDisconnectsInFlight, 0)
        try await manager.waitForStaleDisconnects(limit: .milliseconds(100))
    }

    func testTheWaitForAStaleDisconnectEndsWhenTheCallerIsCancelled() async {
        let manager = TrezorManager()
        manager.staleDisconnectsInFlight = 1
        let wait = Task { try await manager.waitForStaleDisconnects(limit: .seconds(60)) }

        wait.cancel()

        do {
            try await wait.value
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAConnectIsNotCancelledByADisconnectScheduledBeforeIt() async throws {
        let manager = TrezorManager()
        let disconnecting = AsyncStream<Void>.makeStream()
        var calls: [String] = []
        manager.serviceDisconnect = {
            calls.append("disconnect begins")
            for await _ in disconnecting.stream {
                break
            }
            calls.append("disconnect ends")
        }
        manager.serviceConnect = { _, _ in
            calls.append("connect")
            throw CancellationError()
        }

        // As when the connect sheet closes: the disconnect is scheduled and its task has not run yet
        let disconnect = manager.scheduleStaleSessionDisconnect(deviceId: "device")
        XCTAssertEqual(manager.staleDisconnectsInFlight, 1)
        let connect = Task { try await manager.connectService(path: "path", selection: .standard) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(calls, ["disconnect begins"], "the connect waits for the disconnect")

        disconnecting.continuation.yield()
        await disconnect.value
        _ = try? await connect.value

        XCTAssertEqual(calls, ["disconnect begins", "disconnect ends", "connect"])
        XCTAssertEqual(manager.staleDisconnectsInFlight, 0)
    }

    func testAConnectFailsWithTheReconnectErrorWhenTheDisconnectHangs() async throws {
        let manager = TrezorManager()
        let hanging = AsyncStream<Void>.makeStream()
        var connects = 0
        manager.serviceDisconnect = {
            for await _ in hanging.stream {
                break
            }
        }
        manager.serviceConnect = { _, _ in
            connects += 1
            throw CancellationError()
        }
        manager.scheduleStaleSessionDisconnect(deviceId: "device")

        do {
            _ = try await manager.connectService(path: "path", selection: .standard, waitLimit: .milliseconds(100))
            XCTFail("no error")
        } catch {
            XCTAssertEqual((error as? Bitkit.AppError)?.message, "Reconnect Hardware Device", "\(error)")
        }
        XCTAssertEqual(connects, 0, "the connect did not start beside the disconnect")

        // The next attempt goes ahead, and the late return of the disconnect does not unbalance the count
        _ = try? await manager.connectService(path: "path", selection: .standard, waitLimit: .milliseconds(100))
        XCTAssertEqual(connects, 1)
        hanging.continuation.yield()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(manager.staleDisconnectsInFlight, 0)
    }

    func testReleasingCancelsAPendingForegroundReconnect() async {
        let manager = TrezorManager()
        manager.startAutoReconnect()

        await manager.releaseSession()

        XCTAssertFalse(manager.isSessionActive)
    }

    func testWipeCancelsAPendingForegroundReconnectAndDropsTheLoadedDevices() async {
        let manager = TrezorManager()
        manager.knownDevices = [makeTrezor()]
        manager.startAutoReconnect()

        await manager.resetForWipe()

        XCTAssertFalse(manager.isSessionActive)
        XCTAssertTrue(manager.knownDevices.isEmpty)
    }

    func testAWipeWithNoDeviceConnectedDropsAKeptPassphrase() async {
        let manager = TrezorManager()
        TrezorUiHandler.shared.setWalletMode(.passphraseHost, hostPassphrase: "hidden wallet")
        XCTAssertEqual(TrezorUiHandler.shared.currentSelection(), .hidden(passphrase: "hidden wallet"))

        await manager.resetForWipe()

        XCTAssertEqual(TrezorUiHandler.shared.currentSelection(), .standard)
        XCTAssertEqual(manager.walletMode, .standard)
    }

    func testWipeAnswersAPinRequestStillPending() async {
        let manager = TrezorManager()
        var pendingRequestId: Int?
        let subscription = TrezorUiHandler.shared.pinRequestIds.sink { pendingRequestId = $0 }
        defer { subscription.cancel() }
        let request = Task.detached { TrezorUiHandler.shared.onPinRequest() }
        await eventually("the request is pending") { pendingRequestId != nil }

        await manager.resetForWipe()

        let pin = await request.value
        XCTAssertEqual(pin, "")
    }

    func testPinRequestsAreShownAgainOnceAWipeHasDrained() async {
        let manager = TrezorManager()
        var pendingRequestId: Int?
        let subscription = TrezorUiHandler.shared.pinRequestIds.sink { pendingRequestId = $0 }
        defer { subscription.cancel() }
        await manager.resetForWipe()

        let request = Task.detached { TrezorUiHandler.shared.onPinRequest() }
        await eventually("the request is pending, not refused") { pendingRequestId != nil }
        if let pendingRequestId {
            TrezorUiHandler.shared.submitPin("1234", requestId: pendingRequestId)
        } else {
            TrezorUiHandler.shared.cancelPin(requestId: nil)
        }
        let pin = await request.value

        XCTAssertEqual(pin, "1234")
    }

    private func makeTrezor() -> HwKnownDevice {
        HwKnownDevice(
            id: "trezor-dev",
            name: "Trezor",
            path: "ble:trezor",
            transportType: "bluetooth",
            model: "Safe 7",
            lastConnectedAt: Date(timeIntervalSince1970: 0),
            xpubs: ["nativeSegwit": "zTrezor"],
            walletId: "trezor:standard"
        )
    }
}
