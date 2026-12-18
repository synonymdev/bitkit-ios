import Combine
import CryptoKit
import Foundation
import Paykit

/// Keeps this device's APNs token registered with the Paykit push relay, so a new payment request reaches the
/// notification extension (`PaykitWakeNotifier`). It registers in the background when the wallet opens and when APNs
/// hands out a new token, never on a path the user waits on, as the push calls can block receive and pay for several
/// network timeouts.
///
/// It never calls `unregisterPush`: installs sharing one App ID, such as a restored backup's source device that kept
/// running, share one registration, and unregistering on one silently stops pushes to all (pubky/paykit-rs#840). A
/// restore keeps no push setting, so after one `reregisterPush` finds none and the device registers anew.
@MainActor
final class PaykitPushRegistration: ObservableObject {
    static let shared = PaykitPushRegistration()

    private nonisolated static let context = "PaykitPushRegistration"
    private nonisolated static let tokenKey = "paykitPushRegisteredToken"
    private nonisolated static let hookPath = "/v1/hook"
    private nonisolated static let clientNotNow = "client_not_now"
    private nonisolated static let relayRefused = "push_relay_refused"
    private nonisolated static let relayQuotaExceeded = "push_relay_quota_exceeded"
    private nonisolated static let relayUnavailable = "push_relay_unavailable"
    /// How often an unavailable relay is asked again before the next open or token waits for it.
    private nonisolated static let relayRetries = 3
    /// The wait before asking an unavailable relay again when it names none.
    nonisolated static let relayRetryDefault: Duration = .seconds(30)
    /// The longest wait a relay may ask for, as the bindings cap it.
    nonisolated static let relayRetryMax: Duration = .seconds(3600)
    /// How long a refused call waits for the wallet's feed read before it is tried once more.
    private nonisolated static let feedReadTimeout: Duration = .seconds(20)

    /// Push setup was refused in a way the app can't fix by itself, so new payment requests show only once the app is
    /// open. Cleared by the next registration that passes, when the wallet next opens or APNs hands out a new token.
    @Published private(set) var needsAttention = false

    private var subscriptions = Set<AnyCancellable>()
    private var syncTask: Task<Void, Never>?

    private init() {}

    /// Registers each time the wallet opens and each time APNs hands out a token, for the whole process.
    func start() {
        guard Env.paykitPushRelayOrigin != nil, subscriptions.isEmpty else { return }
        PaykitWalletService.walletOpenedPublisher
            .sink { [weak self] in self?.launchSync() }
            .store(in: &subscriptions)
        PushNotificationManager.shared.$deviceToken
            .compactMap { $0 }
            .removeDuplicates()
            .sink { [weak self] _ in self?.launchSync() }
            .store(in: &subscriptions)
    }

    nonisolated static func relayRetryDelay(retryAfterMs: UInt64?) -> Duration {
        guard let retryAfterMs else { return relayRetryDefault }
        return min(.milliseconds(Int64(clamping: retryAfterMs)), relayRetryMax)
    }

    private func launchSync() {
        syncTask?.cancel()
        syncTask = Task.detached { [weak self] in
            await BackgroundTime.during("PaykitPushRegistration") {
                await self?.sync()
            }
        }
    }

    private nonisolated func sync() async {
        guard let origin = Env.paykitPushRelayOrigin,
              let wallet = await PaykitWalletService.shared.nativeWallet,
              let token = await MainActor.run(body: { PushNotificationManager.shared.deviceToken })
        else { return }
        let relay = WalletPushRelay(origin: origin, platform: .apns(env: Env.isDebug ? .sandbox : .production))
        let relayUrl = origin + Self.hookPath
        let isNewToken = Self.fingerprint(token) != UserDefaults.standard.string(forKey: Self.tokenKey)
        do {
            let registration: WalletPushRegistration
            do {
                let renewed = isNewToken ? nil : try await wallet.reregisterPush(relay: relay)
                if let renewed {
                    registration = renewed
                } else {
                    registration = try await wallet.registerPush(relay: relay, relayUrl: relayUrl, deviceToken: token)
                }
            } catch {
                registration = try await Self.recover(error, wallet: wallet, relay: relay, relayUrl: relayUrl, token: token)
            }
            UserDefaults.standard.set(Self.fingerprint(token), forKey: Self.tokenKey)
            await MainActor.run { needsAttention = false }
            Logger.info("Registered Paykit push with '\(registration.handles)' handles", context: Self.context)
        } catch {
            await onFailed(error)
        }
    }

    private nonisolated static func recover(
        _ error: Error, wallet: NativeWallet, relay: WalletPushRelay, relayUrl: String, token: String
    ) async throws -> WalletPushRegistration {
        switch error as? WalletError {
        case let .NeedsUser(failure) where failure.code() == relayQuotaExceeded:
            return try await wallet.rotatePushKey(relay: relay)
        case let .NeedsUser(failure) where failure.code() == clientNotNow:
            // The Dispatch client's refusal for now: once the feed is read the same call may pass, so it is tried once.
            await awaitFeedRead()
            return try await wallet.registerPush(relay: relay, relayUrl: relayUrl, deviceToken: token)
        case let .RetryLater(failure) where failure.code() == relayUnavailable:
            return try await retryUnavailable(wallet: wallet, relay: relay, wait: relayRetryDelay(retryAfterMs: failure.retryAfterMs()))
        case .OutcomeUnknown:
            guard let registration = try await wallet.reregisterPush(relay: relay) else { throw error }
            return registration
        default:
            throw error
        }
    }

    private nonisolated static func retryUnavailable(
        wallet: NativeWallet, relay: WalletPushRelay, wait: Duration, retriesLeft: Int = relayRetries
    ) async throws -> WalletPushRegistration {
        try await Task.sleep(for: wait)
        do {
            guard let registration = try await wallet.reregisterPush(relay: relay) else { throw PaykitPushRegistrationError.noSavedSetting }
            return registration
        } catch let WalletError.RetryLater(failure) where retriesLeft > 1 {
            return try await retryUnavailable(
                wallet: wallet, relay: relay, wait: relayRetryDelay(retryAfterMs: failure.retryAfterMs()), retriesLeft: retriesLeft - 1
            )
        }
    }

    private nonisolated static func awaitFeedRead() async {
        let isRead = {
            PaykitWalletService.lastFeedReadIdentity != nil && PaykitWalletService.lastFeedReadIdentity == PaykitWalletService.openWalletIdentity
        }
        if isRead() {
            return
        }
        let reads = NotificationCenter.default.notifications(named: PaykitWalletService.feedReadNotification)
        _ = await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in reads where isRead() {
                    return
                }
            }
            group.addTask { try? await Task.sleep(for: feedReadTimeout) }
            await group.next()
            group.cancelAll()
        }
    }

    private func onFailed(_ error: Error) {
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
            if error is CancellationError {
                return
            }
            Logger.warn("Failed to register Paykit push '\(description)'", context: Self.context)
        }
    }

    private nonisolated static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum PaykitPushRegistrationError: Error {
    case noSavedSetting
}
