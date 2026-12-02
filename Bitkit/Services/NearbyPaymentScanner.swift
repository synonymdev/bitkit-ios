import CoreBluetooth
import Foundation
import UIKit

/// Reads a payment request from the closest Bitkit phone showing its Receive screen over Bluetooth LE.
///
/// Scans for the nearby service while a payment scanner is open, collects each advertiser's RSSI for `selectionWindow`,
/// connects to the one with the strongest median at or above `NearbyProtocol.minRssi` (`closest`), reads meta and the
/// needed chunks, disconnects and delivers the request. While no peer qualifies yet and some peer has fewer than
/// `minReadings`, the window goes on in `selectionWindow` steps, up to `maxSelectionWindow`.
/// A peripheral is not retried for `retryInterval` after an attempt (`failureRetryInterval` after a dropped connection
/// or a failed read).
/// Scanning pauses while a request is handled, resumes when the handler did not take it, and otherwise waits for the
/// next `start`.
@MainActor
@Observable
final class NearbyPaymentScanner: NSObject {
    private(set) var authorization: CBManagerAuthorization = CBManager.authorization
    private(set) var isScanning = false

    nonisolated static let retryInterval: TimeInterval = 10
    /// A failed read is retried sooner: it often drops while the phones are being brought together.
    nonisolated static let failureRetryInterval: TimeInterval = 2
    /// A peer needs this many readings in the window, so one spike never wins.
    nonisolated static let minReadings = 3
    private static let selectionWindow: TimeInterval = 0.5
    private static let maxSelectionWindow: TimeInterval = 2
    private static let connectTimeout: TimeInterval = 8

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var onRequest: ((String, @escaping () -> Bool) async -> Bool)?
    @ObservationIgnored private var candidates: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var readings: [UUID: [Int]] = [:]
    @ObservationIgnored private var lastAttempts: [UUID: Date] = [:]
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var selectionStartedAt = Date()
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var connected: CBPeripheral?
    @ObservationIgnored private var expectedLength: Int?
    @ObservationIgnored private var chunks: [Data] = []
    /// The delivery in progress. `stop` clears it, so a request handed over before then can no longer act.
    @ObservationIgnored private var deliveryID: UUID?

    var isAuthorized: Bool {
        authorization == .allowedAlways
    }

    /// Starts scanning when Bluetooth is already authorized. It never prompts; see `requestAuthorization`.
    /// `onRequest` gets the request and a check that turns false once the scanner stops (for example when the app
    /// goes inactive), and returns whether the request was taken; scanning resumes when it was not.
    func start(onRequest: @escaping (String, @escaping () -> Bool) async -> Bool) {
        self.onRequest = onRequest
        authorization = CBManager.authorization
        guard isAuthorized else { return }
        startCentral()
    }

    func stop() {
        onRequest = nil
        deliveryID = nil
        selectionTask?.cancel()
        selectionTask = nil
        disconnect()
        if let central {
            if central.state == .poweredOn {
                central.stopScan()
            }
            central.delegate = nil
        }
        central = nil
        candidates = [:]
        readings = [:]
        isScanning = false
    }

    /// Asks for Bluetooth permission, or opens Settings when it was denied before.
    func requestAuthorization() {
        authorization = CBManager.authorization
        switch authorization {
        case .notDetermined:
            // Creating the manager shows the system prompt; scanning starts once it is allowed.
            startCentral()
        case .denied, .restricted:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        default:
            startCentral()
        }
    }

    private func startCentral() {
        if let central {
            scanIfReady(central)
        } else {
            central = CBCentralManager(
                delegate: self,
                queue: nil,
                options: [CBCentralManagerOptionShowPowerAlertKey: false]
            )
        }
    }

    private func scanIfReady(_ central: CBCentralManager) {
        guard central.state == .poweredOn, onRequest != nil, connected == nil, deliveryID == nil else {
            isScanning = false
            return
        }
        central.scanForPeripherals(
            withServices: [NearbyProtocol.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanning = true
    }

    private func handleStateUpdate(_ central: CBCentralManager) {
        guard central === self.central else { return }
        authorization = CBManager.authorization
        if central.state == .poweredOn {
            scanIfReady(central)
        } else {
            isScanning = false
        }
    }

    private func handleDiscovery(_ peripheral: CBPeripheral, rssi: Int) {
        // CoreBluetooth reports 127 when the RSSI is unavailable.
        guard connected == nil, rssi < 127,
              !Self.isDebounced(lastAttempts[peripheral.identifier], now: Date())
        else { return }
        if readings.isEmpty {
            selectionStartedAt = Date()
        }
        candidates[peripheral.identifier] = peripheral
        readings[peripheral.identifier, default: []].append(rssi)
        guard selectionTask == nil else { return }
        scheduleSelection()
    }

    private func scheduleSelection() {
        selectionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.selectionWindow * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.connectToStrongest()
        }
    }

    /// Whether a peer in `readings` has fewer than `minReadings` readings; the window goes on while none qualifies.
    nonisolated static func needsMoreReadings(_ readings: [some Hashable: [Int]]) -> Bool {
        readings.values.contains { $0.count < minReadings }
    }

    /// The peer to read among `readings` (each peer's RSSI over the window): the strongest median that is eligible,
    /// counting only peers with `minReadings` readings.
    nonisolated static func closest<ID: Hashable>(_ readings: [ID: [Int]]) -> ID? {
        readings.compactMap { id, values -> (id: ID, median: Int)? in
            guard values.count >= minReadings else { return nil }
            let median = values.sorted()[(values.count - 1) / 2]
            return isEligible(rssi: median) ? (id, median) : nil
        }
        .max { $0.median < $1.median }?.id
    }

    nonisolated static func isEligible(rssi: Int) -> Bool {
        // CoreBluetooth reports 127 when the RSSI is unavailable.
        rssi >= NearbyProtocol.minRssi && rssi < 127
    }

    /// The attempt time to record for a failed read, so `isDebounced` lets it retry after `failureRetryInterval`.
    nonisolated static func failedAttemptDate(now: Date) -> Date {
        now.addingTimeInterval(failureRetryInterval - retryInterval)
    }

    nonisolated static func isDebounced(_ lastAttempt: Date?, now: Date) -> Bool {
        guard let lastAttempt else { return false }
        return now.timeIntervalSince(lastAttempt) < retryInterval
    }

    private func connectToStrongest() {
        selectionTask = nil
        let bestID = Self.closest(readings)
        let isWindowOpen = Date().timeIntervalSince(selectionStartedAt) < Self.maxSelectionWindow
        if bestID == nil, central != nil, connected == nil, isWindowOpen, Self.needsMoreReadings(readings) {
            return scheduleSelection()
        }
        let best = bestID.flatMap { candidates[$0] }
        candidates = [:]
        readings = [:]
        guard let central, connected == nil, let peripheral = best else { return }
        lastAttempts[peripheral.identifier] = Date()
        connected = peripheral
        expectedLength = nil
        chunks = []
        central.stopScan()
        isScanning = false
        peripheral.delegate = self
        central.connect(peripheral)
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.connectTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.fail("timed out")
        }
    }

    /// `retrySoon` is false for protocol failures a retry can't fix, which keep the full `retryInterval`.
    private func fail(_ reason: String, retrySoon: Bool = true) {
        Logger.warn("Nearby read failed: \(reason)", context: "NearbyPaymentScanner")
        if let connected {
            lastAttempts[connected.identifier] = retrySoon ? Self.failedAttemptDate(now: Date()) : Date()
        }
        disconnect()
        if let central {
            scanIfReady(central)
        }
    }

    private func disconnect() {
        timeoutTask?.cancel()
        timeoutTask = nil
        if let connected {
            connected.delegate = nil
            central?.cancelPeripheralConnection(connected)
        }
        connected = nil
        expectedLength = nil
        chunks = []
    }

    private func characteristic(_ uuid: CBUUID, of peripheral: CBPeripheral) -> CBCharacteristic? {
        peripheral.services?
            .first { $0.uuid == NearbyProtocol.serviceUUID }?
            .characteristics?
            .first { $0.uuid == uuid }
    }

    private func readNext(_ peripheral: CBPeripheral) {
        guard let length = expectedLength else {
            guard let meta = characteristic(NearbyProtocol.metaUUID, of: peripheral) else {
                return fail("missing meta characteristic", retrySoon: false)
            }
            peripheral.readValue(for: meta)
            return
        }
        if chunks.count < NearbyProtocol.chunks(for: length) {
            guard let data = characteristic(NearbyProtocol.dataUUIDs[chunks.count], of: peripheral) else {
                return fail("missing data characteristic \(chunks.count)", retrySoon: false)
            }
            peripheral.readValue(for: data)
            return
        }
        guard let request = NearbyProtocol.decode(chunks: chunks, length: length) else {
            return fail("request does not match its announced length", retrySoon: false)
        }
        deliver(request)
    }

    private func deliver(_ request: String) {
        guard let onRequest else { return }
        disconnect()
        let id = UUID()
        deliveryID = id
        isScanning = false
        Task { [weak self] in
            // The scanner may have stopped before this task ran; the request then reaches no handler.
            guard self?.deliveryID == id else { return }
            let wasTaken = await onRequest(request) { [weak self] in self?.deliveryID == id }
            guard let self, deliveryID == id else { return }
            deliveryID = nil
            if wasTaken {
                // Wait for the scanner to be shown again (`start`) before reading another phone.
                self.onRequest = nil
            } else if let central {
                scanIfReady(central)
            }
        }
    }

    /// Test seam: hands `request` to the handler as a completed read would.
    func deliverForTesting(_ request: String) {
        deliver(request)
    }

    private func handleValue(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === connected else { return }
        if let error {
            return fail(error.localizedDescription)
        }
        let value = characteristic.value ?? Data()
        if characteristic.uuid == NearbyProtocol.metaUUID {
            guard let length = NearbyProtocol.requestLength(meta: value) else {
                return fail("unsupported meta", retrySoon: false)
            }
            expectedLength = length
        } else {
            chunks.append(value)
        }
        readNext(peripheral)
    }
}

/// The manager delivers callbacks on the main queue (queue: nil), so they run on the main actor.
extension NearbyPaymentScanner: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated { handleStateUpdate(central) }
    }

    nonisolated func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData _: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssi = RSSI.intValue
        MainActor.assumeIsolated { handleDiscovery(peripheral, rssi: rssi) }
    }

    nonisolated func centralManager(_: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard peripheral === connected else { return }
            peripheral.discoverServices([NearbyProtocol.serviceUUID])
        }
    }

    nonisolated func centralManager(_: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let reason = error?.localizedDescription ?? "connection failed"
        MainActor.assumeIsolated {
            guard peripheral === connected else { return }
            fail(reason)
        }
    }

    nonisolated func centralManager(_: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error _: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === connected else { return }
            fail("disconnected before the request was read")
        }
    }
}

extension NearbyPaymentScanner: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let reason = error?.localizedDescription
        MainActor.assumeIsolated {
            guard peripheral === connected else { return }
            if let reason {
                return fail(reason)
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == NearbyProtocol.serviceUUID }) else {
                return fail("service not found", retrySoon: false)
            }
            peripheral.discoverCharacteristics([NearbyProtocol.metaUUID] + NearbyProtocol.dataUUIDs, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor _: CBService, error: Error?) {
        let reason = error?.localizedDescription
        MainActor.assumeIsolated {
            guard peripheral === connected else { return }
            if let reason {
                return fail(reason)
            }
            readNext(peripheral)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { handleValue(peripheral, characteristic: characteristic, error: error) }
    }
}
