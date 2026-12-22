import Foundation
import Observation

/// The Jade's QR PIN unlock inside the QR overlay. A Jade that powered off asks to unlock again before it
/// can sign or check an address: scan its unlock QR code, show the PIN server's reply, then go back to the
/// step it was opened from. `state` belongs to one overlay request, and a reply that lands after that
/// request ended is dropped.
@Observable
@MainActor
final class HwQrUnlockViewModel {
    struct State: Equatable {
        let requestId: UInt64
        var reply: [String]?
        var isFetching = false
        var showsError = false
    }

    private(set) var state: State?

    @ObservationIgnored private let signer: HwQrSigner
    @ObservationIgnored private let fetchPinReply: (Data) async throws -> [String]
    @ObservationIgnored private var fetchTask: Task<Void, Never>?

    init(
        signer: HwQrSigner,
        fetchPinReply: @escaping (Data) async throws -> [String] = HwConnectService.fetchQrPinReply(request:)
    ) {
        self.signer = signer
        self.fetchPinReply = fetchPinReply
    }

    func onUnlockTapped(requestId: UInt64) {
        guard signer.isOpen(requestId) else { return }
        fetchTask?.cancel()
        state = State(requestId: requestId)
    }

    /// Answers the Jade's unlock QR code with the PIN server's reply, kept only while `requestId` is open.
    /// `fromUnlockStep` marks a scan from the unlock step's own scanner, which counts only while that step shows.
    func onPinRequestScanned(_ cbor: Data, requestId: UInt64, fromUnlockStep: Bool = false) {
        // The camera or photo picker can answer after its step ended: a photo decoded after Back must not
        // open the unlock again.
        guard signer.isOpen(requestId), !fromUnlockStep || state?.requestId == requestId else { return }
        if let state, state.requestId == requestId, state.isFetching || state.reply != nil {
            return
        }
        fetchTask?.cancel()
        state = State(requestId: requestId, isFetching: true)
        fetchTask = Task { [weak self, fetchPinReply] in
            let result: Result<[String], Error>
            do {
                result = try await .success(fetchPinReply(cbor))
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled, isOpen(requestId) else { return }
            switch result {
            case let .success(reply):
                state = State(requestId: requestId, reply: reply)
            case let .failure(error):
                Logger.warn("Jade QR unlock failed: \(error)", context: "HwQrUnlockViewModel")
                state = State(requestId: requestId, showsError: true)
            }
        }
    }

    /// Back to the step the unlock was opened from: the Jade took the reply, or the user went back.
    func onUnlockDone() {
        fetchTask?.cancel()
        state = nil
    }

    private func isOpen(_ requestId: UInt64) -> Bool {
        state?.requestId == requestId && signer.isOpen(requestId)
    }
}
