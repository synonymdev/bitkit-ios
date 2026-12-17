import BitkitCore
import Foundation

/// Rebroadcasts the wallet's Pubky identity record, at most once a minute after a miss and every 30 minutes after a
/// publication, one publication at a time. Callers wait at most `timeout` for it.
actor PubkyIdentityRepublisher {
    typealias Publication = @Sendable (String) async throws -> Bool

    static let shared = PubkyIdentityRepublisher()

    private let publish: Publication
    private let currentIdentity: @Sendable () async -> String?
    private var isRepublishing = false
    private var waiters: [AsyncStream<Void>.Continuation] = []
    private var lastIdentity: String?
    private var lastRepublishAt = Date.distantPast
    private var nextRepublishAt = Date.distantPast

    init(
        publish: @escaping Publication = {
            try await PubkyService.configureClient()
            return try await BitkitCore.pubkyRepublishIdentity(publicKey: BitkitCore.rawPubkyPublicKey(value: $0))
        },
        currentIdentity: (@Sendable () async -> String?)? = nil
    ) {
        self.publish = publish
        self.currentIdentity = currentIdentity ?? { await Self.signedInIdentity() }
    }

    private static func signedInIdentity() async -> String? {
        if let publicKey = await PubkySessionService.shared.publicKey {
            return publicKey
        }
        return PubkyProfileManager.activeSecretKeyHex().flatMap { try? PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: $0) }
    }

    /// Republishes without making the caller wait on the DHT.
    nonisolated func startRepublish(publicKey: String? = nil) {
        Task { await republishIfNeeded(publicKey: publicKey) }
    }

    /// Returns false when a publication was already running, so this call published nothing.
    @discardableResult
    func republishIfNeeded(publicKey: String? = nil, now: Date = Date(), timeout: Duration = .seconds(5)) async -> Bool {
        guard !Task.isCancelled else { return true }
        guard !isRepublishing else { return false }
        // Claimed here, before the task starts, so no other caller can slip in between. FFI calls may ignore
        // cancellation; the claim holds until the publication actually finishes.
        isRepublishing = true
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let publication = Task {
            await republish(publicKey: publicKey, now: now)
            continuation.finish()
        }
        defer { publication.cancel() }
        await waitForRepublish(stream, finishedBy: continuation, timeout: timeout)
        return true
    }

    /// For auth approvals. Background triggers skip a publication that is already running, but an approval must still
    /// follow its signing identity's publication, such as the one sign-in starts without waiting: it waits for any running
    /// publication, then publishes its own identity unless that one just went out, all under the one cap.
    func republishBeforeApproval(publicKey: String, timeout: Duration = .seconds(5)) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            let remaining = deadline - clock.now
            guard !Task.isCancelled, remaining > .zero else { return }
            if await republishIfNeeded(publicKey: publicKey, timeout: remaining) {
                return
            }
            guard isRepublishing else { continue }
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            waiters.append(continuation)
            await waitForRepublish(stream, finishedBy: continuation, timeout: deadline - clock.now)
        }
    }

    private func waitForRepublish(
        _ stream: AsyncStream<Void>,
        finishedBy continuation: AsyncStream<Void>.Continuation,
        timeout: Duration
    ) async {
        let deadline = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            Logger.warn("Stopped waiting for Pubky identity republishing", context: "PubkyIdentityRepublisher")
            continuation.finish()
        }
        defer {
            deadline.cancel()
            continuation.finish()
        }
        for await _ in stream {}
    }

    private func republish(publicKey: String?, now: Date) async {
        defer {
            isRepublishing = false
            waiters.forEach { $0.finish() }
            waiters.removeAll()
        }
        guard !Task.isCancelled else { return }

        var resolvedKey = publicKey
        if resolvedKey == nil {
            resolvedKey = await currentIdentity()
        }
        // A clock set back since the last publication retries at once rather than waiting out the old interval.
        guard let identity = resolvedKey.flatMap(PubkyPublicKeyFormat.normalized),
              identity != lastIdentity || now < lastRepublishAt || now >= nextRepublishAt
        else { return }

        lastIdentity = identity
        lastRepublishAt = now
        nextRepublishAt = now.addingTimeInterval(60)
        do {
            if try await publish(identity) {
                nextRepublishAt = now.addingTimeInterval(30 * 60)
                Logger.debug("Republished Pubky identity", context: "PubkyIdentityRepublisher")
            } else {
                Logger.debug("Found no Pubky identity record to republish", context: "PubkyIdentityRepublisher")
            }
        } catch is CancellationError {
        } catch {
            Logger.warn("Failed to republish Pubky identity: \(error)", context: "PubkyIdentityRepublisher")
        }
    }
}
