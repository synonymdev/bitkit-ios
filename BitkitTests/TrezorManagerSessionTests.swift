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
        manager.disconnectsInFlight = 1
        let wait = Task { try await manager.waitForDisconnects() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(wait.isCancelled)

        manager.disconnectsInFlight = 0

        try await wait.value
    }

    func testTheWaitForAStaleDisconnectEndsWhenTheCallerIsCancelled() async {
        let manager = TrezorManager()
        manager.disconnectsInFlight = 1
        let wait = Task { try await manager.waitForDisconnects() }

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
        XCTAssertEqual(manager.disconnectsInFlight, 1)
        let connect = Task { try await manager.connectService(path: "path", selection: .standard) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(calls, ["disconnect begins"], "the connect waits for the disconnect")

        disconnecting.continuation.yield()
        await disconnect.value
        _ = try? await connect.value

        XCTAssertEqual(calls, ["disconnect begins", "disconnect ends", "connect"])
        XCTAssertEqual(manager.disconnectsInFlight, 0)
    }

    func testAConnectThatWaitsForADisconnectThatHangsGoesAheadAfterWhatIsLeftOfTheLimit() async throws {
        let manager = TrezorManager()
        let hanging = hangingDisconnect(of: manager, limit: .milliseconds(400))
        manager.connectedDevice = makeDeviceInfo()
        var connects = 0
        var clearedWhenTheConnectBegan: Bool?
        manager.serviceConnect = { _, _ in
            connects += 1
            clearedWhenTheConnectBegan = manager.connectedDevice == nil
            throw CancellationError()
        }
        manager.scheduleStaleSessionDisconnect(deviceId: "device")
        try await Task.sleep(for: .milliseconds(300))

        let clock = ContinuousClock()
        let start = clock.now
        _ = try? await manager.connectService(path: "path", selection: .standard)

        XCTAssertEqual(connects, 1)
        XCTAssertEqual(clearedWhenTheConnectBegan, true, "the disconnect closed and cleared before the connect began")
        XCTAssertLessThan(clock.now - start, .milliseconds(350), "the limit is not waited for again in full")
        XCTAssertEqual(manager.disconnectsInFlight, 0)
        // The late return of the disconnect changes nothing
        manager.connectedDevice = makeDeviceInfo()
        hanging.yield()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(manager.disconnectsInFlight, 0)
        XCTAssertNotNil(manager.connectedDevice)
    }

    func testCloseAndClearOfADisconnectAreDoneBeforeAWaitingConnectBegins() async {
        for _ in 0 ..< 20 {
            let manager = TrezorManager()
            manager.connectedDevice = makeDeviceInfo()
            var clearedWhenTheConnectBegan: Bool?
            manager.serviceDisconnect = { try? await Task.sleep(for: .milliseconds(Int.random(in: 5 ... 30))) }
            manager.serviceConnect = { _, _ in
                clearedWhenTheConnectBegan = manager.connectedDevice == nil
                throw CancellationError()
            }

            manager.scheduleStaleSessionDisconnect(deviceId: "device")
            _ = try? await manager.connectService(path: "path", selection: .standard)

            XCTAssertEqual(clearedWhenTheConnectBegan, true)
        }
    }

    func testADisconnectThatHangsEndsAfterTheLimitAndTheNextConnectGoesAhead() async {
        let manager = TrezorManager()
        let hanging = hangingDisconnect(of: manager)
        manager.connectedDevice = makeDeviceInfo()

        let finished = await finishes { await manager.disconnect() }

        XCTAssertTrue(finished, "the disconnect waits for bitkit-core without a limit")
        XCTAssertNil(manager.connectedDevice)
        XCTAssertNotNil(manager.error)
        XCTAssertEqual(manager.disconnectsInFlight, 0)
        var connects = 0
        manager.serviceConnect = { _, _ in
            connects += 1
            throw CancellationError()
        }
        _ = try? await manager.connectService(path: "path", selection: .standard)
        XCTAssertEqual(connects, 1)
        hanging.yield()
    }

    func testADisconnectStillFinishesWhenItsCallerIsCancelled() async {
        let manager = TrezorManager()
        var ended = false
        manager.serviceDisconnect = {
            try? await Task.sleep(for: .milliseconds(50))
            ended = true
        }
        manager.connectedDevice = makeDeviceInfo()

        let disconnect = Task { await manager.disconnect() }
        disconnect.cancel()
        await disconnect.value

        XCTAssertTrue(ended)
        XCTAssertNil(manager.connectedDevice)
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.disconnectsInFlight, 0)
    }

    func testAReconnectOverAStaleSessionFailsWhenItsDisconnectHangs() async {
        let manager = TrezorManager()
        let hanging = hangingDisconnect(of: manager)
        var connects = 0
        manager.serviceConnect = { _, _ in
            connects += 1
            throw TrezorError.Timeout
        }

        // The first connect fails on the stale session, which is then reset before the second one
        let finished = await finishes { await manager.connect(device: self.makeDeviceInfo()) }

        XCTAssertTrue(finished, "the reconnect waits for bitkit-core without a limit")
        XCTAssertEqual(connects, 1, "no connect began beside the disconnect that hangs")
        XCTAssertNotNil(manager.error)
        XCTAssertNil(manager.connectedDevice)
        // The connection operation is free again for whatever comes next
        let next = await finishes { await manager.connect(device: self.makeDeviceInfo()) }
        XCTAssertTrue(next)
        hanging.yield()
    }

    func testForgettingTheConnectedDeviceEndsWhenItsDisconnectHangs() async {
        let manager = TrezorManager()
        let hanging = hangingDisconnect(of: manager)
        let device = makeDeviceInfo()
        manager.connectedDevice = device

        let finished = await finishes { await manager.forgetDevice(id: device.id) }

        XCTAssertTrue(finished, "forgetting waits for bitkit-core without a limit")
        XCTAssertNil(manager.connectedDevice)
        XCTAssertEqual(manager.disconnectsInFlight, 0)
        hanging.yield()
    }

    func testAScheduledDisconnectThatHangsEndsAfterTheLimit() async {
        let manager = TrezorManager()
        let hanging = hangingDisconnect(of: manager)
        manager.connectedDevice = makeDeviceInfo()

        let disconnect = manager.scheduleStaleSessionDisconnect(deviceId: "device")
        let finished = await finishes { await disconnect.value }

        XCTAssertTrue(finished)
        XCTAssertNil(manager.connectedDevice)
        XCTAssertEqual(manager.disconnectsInFlight, 0)
        hanging.yield()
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

    /// A disconnect of bitkit-core that does not return until the continuation yields, and a short limit for it.
    private func hangingDisconnect(of manager: TrezorManager, limit: Duration = .milliseconds(100)) -> AsyncStream<Void>.Continuation {
        let hanging = AsyncStream<Void>.makeStream()
        manager.serviceDisconnect = {
            for await _ in hanging.stream {
                break
            }
        }
        manager.disconnectLimit = limit
        return hanging.continuation
    }

    /// False when `operation` has not ended after `limit`.
    private func finishes(within limit: Duration = .seconds(5), _ operation: @escaping @MainActor () async -> Void) async -> Bool {
        var finished = false
        Task {
            await operation()
            finished = true
        }
        let deadline = ContinuousClock.now + limit
        while !finished, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return finished
    }

    /// Not a bluetooth path, so closing it does not reach the radio.
    private func makeDeviceInfo() -> TrezorDeviceInfo {
        TrezorDeviceInfo(id: "device", transportType: .usb, name: "Trezor", path: "test:device", label: nil, model: nil, isBootloader: false)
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
