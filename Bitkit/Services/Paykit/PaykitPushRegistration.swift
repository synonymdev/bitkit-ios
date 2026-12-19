import Combine
import CryptoKit
import Foundation
import Paykit
import UserNotifications

/// Keeps this device's APNs token registered with the Paykit push relay, so a new payment request reaches the
/// notification extension (`PaykitWakeNotifier`). It registers in the background when the wallet opens and when APNs
/// hands out a token, never on a path the user waits on, as the push calls can block receive and pay for several network
/// timeouts. Like the wake gateway, it registers only while Bitkit's notifications are on and allowed.
///
/// It never calls `unregisterPush`: installs sharing one App ID, such as a restored backup's source device that kept
/// running, share one registration, and unregistering on one silently stops pushes to all (pubky/paykit-rs#840). A
/// restore keeps no push setting, so after one `reregisterPush` finds none and the device registers anew.
@Observable @MainActor
final class PaykitPushRegistration {
    static let shared = PaykitPushRegistration()

    private nonisolated static let context = "PaykitPushRegistration"
    private nonisolated static let tokenKey = "paykitPushRegisteredToken"
    private nonisolated static let hookPath = "/v1/hook"
    private nonisolated static let relayRefused = "push_relay_refused"

    /// Push setup was refused in a way the app can't fix by itself, so new payment requests show only once the app is
    /// open. Cleared by the next registration that passes, sign-out and the wipe.
    private(set) var needsAttention = false

    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    /// Bumped by each sync and reset: a sync that a later one or a reset replaced records nothing.
    @ObservationIgnored private var generation = 0

    private init() {}

    /// Registers each time the wallet opens, APNs hands out a token or notifications are allowed, for the whole process.
    func start() {
        guard Env.paykitPushRelayOrigin != nil, subscriptions.isEmpty else { return }
        PaykitWakeNotifier.recordIncludesUsdt(Env.isUsdtEnabled)
        PaykitWalletService.walletOpenedPublisher
            .sink { [weak self] in self?.launchSync() }
            .store(in: &subscriptions)
        PushNotificationManager.shared.$deviceToken
            .compactMap { $0 }
            .removeDuplicates()
            .sink { [weak self] _ in self?.launchSync() }
            .store(in: &subscriptions)
        PushNotificationManager.shared.$authorizationStatus
            .removeDuplicates()
            .filter { $0 == .authorized }
            .sink { [weak self] _ in self?.launchSync() }
            .store(in: &subscriptions)
    }

    /// Sign-out and the wipe: stops a registration under way and forgets the registered token and a refusal.
    func reset() {
        generation += 1
        syncTask?.cancel()
        syncTask = nil
        UserDefaults.standard.removeObject(forKey: Self.tokenKey)
        needsAttention = false
    }

    private func launchSync() {
        generation += 1
        let generation = generation
        syncTask?.cancel()
        syncTask = Task.detached { [weak self] in
            await BackgroundTime.during("PaykitPushRegistration") {
                await self?.sync(generation: generation)
            }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && !Task.isCancelled
    }

    private nonisolated func sync(generation: Int) async {
        let allowed = await MainActor.run {
            WakeRegistrationPolicy.allowsRegistration(
                authorizationStatus: PushNotificationManager.shared.authorizationStatus,
                notificationsEnabled: SettingsViewModel.shared.enableNotifications
            )
        }
        guard allowed, let origin = Env.paykitPushRelayOrigin,
              let wallet = await PaykitWalletService.shared.nativeWallet,
              let token = await MainActor.run(body: { PushNotificationManager.shared.deviceToken })
        else { return }
        let relay = WalletPushRelay(origin: origin, platform: .apns(env: Env.isDebug ? .sandbox : .production))
        let isNewToken = Self.fingerprint(token) != UserDefaults.standard.string(forKey: Self.tokenKey)
        // A new token is always registered, so a renewal never records it while the relay keeps the old one.
        let register: () async throws -> WalletPushRegistration = {
            if !isNewToken, let renewed = try await wallet.reregisterPush(relay: relay) {
                return renewed
            }
            return try await wallet.registerPush(relay: relay, relayUrl: origin + Self.hookPath, deviceToken: token)
        }
        let result: Result<WalletPushRegistration, Error>
        do {
            do {
                result = try await .success(register())
            } catch {
                result = try await .success(PaykitPushRecovery.recover(error, wallet: wallet, relay: relay, register: register))
            }
        } catch {
            result = .failure(error)
        }
        await MainActor.run { record(result, token: token, generation: generation) }
    }

    private func record(_ result: Result<WalletPushRegistration, Error>, token: String, generation: Int) {
        guard isCurrent(generation) else { return }
        switch result {
        case let .success(registration):
            UserDefaults.standard.set(Self.fingerprint(token), forKey: Self.tokenKey)
            needsAttention = false
            Logger.info("Registered Paykit push with '\(registration.handles)' handles", context: Self.context)
        case let .failure(error):
            onFailed(error)
        }
    }

    private func onFailed(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let description = PaykitWalletService.describe(error)
        switch error as? WalletError {
        case .InvalidInput:
            Logger.error("Refused Paykit push setup '\(description)'", context: Self.context)
        case let .NeedsUser(failure):
            // A refused registration may have replaced the working one: the next trigger registers anew.
            if failure.code() == Self.relayRefused {
                UserDefaults.standard.removeObject(forKey: Self.tokenKey)
            }
            needsAttention = true
            Logger.warn("Failed to register Paykit push '\(description)'", context: Self.context)
        case .Closed:
            break
        default:
            Logger.warn("Failed to register Paykit push '\(description)'", context: Self.context)
        }
    }

    private nonisolated static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Recovers a failed push registration as pubky/paykit-rs#848 maps the relay's answers: a full quota rotates the push key,
/// the Dispatch client's `client_not_now` waits for the feed read and tries once more, an unavailable relay is asked again
/// after its wait, and an unknown outcome registers again. Anything else, `InvalidInput` included, fails.
enum PaykitPushRecovery {
    static let clientNotNow = "client_not_now"
    static let relayQuotaExceeded = "push_relay_quota_exceeded"
    static let relayUnavailable = "push_relay_unavailable"
    /// How often an unavailable relay is asked again before the next open or token waits for it.
    static let relayRetries = 3
    /// The wait before asking an unavailable relay again when it names none.
    static let relayRetryDefault: Duration = .seconds(30)
    /// The longest wait a relay may ask for, as the bindings cap it.
    static let relayRetryMax: Duration = .seconds(3600)
    /// How long a refused call waits for the wallet's feed read before it is tried once more.
    static let feedReadTimeout: Duration = .seconds(20)

    static func relayRetryDelay(retryAfterMs: UInt64?) -> Duration {
        guard let retryAfterMs else { return relayRetryDefault }
        return min(.milliseconds(Int64(clamping: retryAfterMs)), relayRetryMax)
    }

    static func recover(
        _ error: Error,
        wallet: PaykitPushWallet,
        relay: WalletPushRelay,
        register: () async throws -> WalletPushRegistration,
        awaitFeedRead: () async throws -> Void = { try await PaykitPushRecovery.awaitFeedRead() },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> WalletPushRegistration {
        switch error as? WalletError {
        case let .NeedsUser(failure) where failure.code() == relayQuotaExceeded:
            return try await wallet.rotatePushKey(relay: relay)
        case let .NeedsUser(failure) where failure.code() == clientNotNow:
            try await awaitFeedRead()
            return try await register()
        case let .RetryLater(failure) where failure.code() == relayUnavailable:
            var wait = relayRetryDelay(retryAfterMs: failure.retryAfterMs())
            var lastError = error
            for _ in 0 ..< relayRetries {
                try await sleep(wait)
                do {
                    return try await register()
                } catch let WalletError.RetryLater(failure) {
                    lastError = WalletError.RetryLater(failure: failure)
                    wait = relayRetryDelay(retryAfterMs: failure.retryAfterMs())
                }
            }
            throw lastError
        case .OutcomeUnknown:
            return try await register()
        default:
            throw error
        }
    }

    /// Waits for the open wallet's next complete feed read, at most `feedReadTimeout`. It listens before it checks, so a
    /// read that ends in between is not missed.
    static func awaitFeedRead() async throws {
        let (reads, continuation) = AsyncStream<Void>.makeStream()
        let observer = NotificationCenter.default.addObserver(
            forName: PaykitWalletService.feedReadNotification, object: nil, queue: nil
        ) { _ in continuation.yield() }
        defer { NotificationCenter.default.removeObserver(observer) }
        let isRead = {
            PaykitWalletService.lastFeedReadIdentity != nil && PaykitWalletService.lastFeedReadIdentity == PaykitWalletService.openWalletIdentity
        }
        if isRead() {
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in reads where isRead() {
                    return
                }
            }
            group.addTask { try? await Task.sleep(for: feedReadTimeout) }
            await group.next()
            group.cancelAll()
        }
        try Task.checkCancellation()
    }
}

/// The wallet calls a push recovery makes, so a test can stand in for the wallet.
protocol PaykitPushWallet {
    func rotatePushKey(relay: WalletPushRelay) async throws -> WalletPushRegistration
}

extension NativeWallet: PaykitPushWallet {}
