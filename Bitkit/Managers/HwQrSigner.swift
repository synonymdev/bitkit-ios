import BitkitCore
import Foundation
import Observation

/// What the QR overlay shows for a hardware wallet added by QR code.
enum HwQrRequest: Equatable {
    /// Show the unsigned PSBT as `frames`, then scan the signed one.
    case signPsbt(frames: [String])
    /// Show `address` for the device to scan and confirm on its own screen.
    case verifyAddress(String)
}

/// Device steps for a hardware wallet added by QR code. Nothing connects: the app shows a QR code for the
/// device to scan and, for signing, scans the device's answer back. `request` is what the overlay shows,
/// and the overlay ends it with `complete(_:requestId:)` or `cancel()`. One request at a time.
@Observable
@MainActor
final class HwQrSigner {
    static let shared = HwQrSigner()

    /// Small frames, which the Jade's camera reads quickly: about a version 6 QR code each.
    static let psbtFragmentLength: UInt32 = 80

    private(set) var request: HwQrRequest?

    /// Identifies the open request. The overlay passes it back on completion, so a scan that finishes
    /// after its screen closed cannot complete a newer request.
    var requestId: UInt64 {
        pendingId
    }

    @ObservationIgnored private var pending: CheckedContinuation<String, Error>?
    @ObservationIgnored private var pendingId: UInt64 = 0
    @ObservationIgnored private var isBusy = false
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Error>] = []

    /// Shows `psbt` as an animated QR code and returns the signed PSBT the device shows back.
    func signPsbt(_ psbt: String) async throws -> String {
        let frames = try urEncodeCryptoPsbt(psbt: psbt, maxFragmentLength: Self.psbtFragmentLength)
        return try await present(.signPsbt(frames: frames))
    }

    /// Shows `address` for the device to check, and returns once the user is done.
    func showAddress(_ address: String) async throws {
        _ = try await present(.verifyAddress(address))
    }

    func complete(_ result: String = "", requestId: UInt64) {
        finish(.success(result), id: requestId)
    }

    /// Ends the open request, and any waiting behind it, the way declining on the device does, so callers
    /// treat it as a decline.
    func cancel() {
        let queued = waiters
        waiters = []
        queued.forEach { $0.resume(throwing: JadeError.UserCancelled) }
        finish(.failure(JadeError.UserCancelled))
    }

    private func present(_ request: HwQrRequest) async throws -> String {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        pendingId &+= 1
        let id = pendingId
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                self.request = request
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(.failure(CancellationError()), id: id)
            }
        }
    }

    /// Nils `pending` before resuming: the camera keeps reading after a payload, and a second resume
    /// would crash.
    private func finish(_ result: Result<String, Error>, id: UInt64? = nil) {
        guard let pending, id == nil || id == pendingId else { return }
        self.pending = nil
        request = nil
        pending.resume(with: result)
    }

    private func acquire() async throws {
        guard isBusy else {
            isBusy = true
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        guard !waiters.isEmpty else {
            isBusy = false
            return
        }
        waiters.removeFirst().resume()
    }
}
