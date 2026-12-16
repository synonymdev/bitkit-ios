import Foundation
import Paykit

/// The push calls of an open Paykit wallet.
protocol PaykitPushWallet: Sendable {
    func registerPush(relay: WalletPushRelay, relayUrl: String, deviceToken: String) async throws -> WalletPushRegistration
    func reregisterPush(relay: WalletPushRelay) async throws -> WalletPushRegistration?
    func rotatePushKey(relay: WalletPushRelay) async throws -> WalletPushRegistration
    func unregisterPush() async throws
}

extension NativeWallet: PaykitPushWallet {}

/// Registers this device with the Pubky Dispatch push relay, so a Dispatch event wakes the app (Dispatch spec 9). Every
/// call runs in the background: it can wait out several network timeouts (paykit-rs#840).
actor PaykitPush {
    static let shared = PaykitPush()

    static let registeredTokenKey = "paykitPushRegisteredToken"
    private static let context = "PaykitPush"
    private static let defaultRetryDelay: Duration = .seconds(60)

    /// What the app allows: a device token, while Bitkit's notifications are on and iOS authorizes them.
    struct Inputs: Hashable {
        var deviceToken: String?
        var isAllowed: Bool
    }

    private let relay: WalletPushRelay?
    private let defaults: UserDefaults
    private let openWallet: @Sendable () async -> PaykitPushWallet?
    private let sleep: @Sendable (Duration) async throws -> Void
    private var inputs: Inputs?
    private var retry: Task<Void, Never>?

    init(
        relayOrigin: String? = Env.paykitPushRelayOrigin,
        apnsEnv: ApnsEnv = WakeConfig.environment == .sandbox ? .sandbox : .production,
        defaults: UserDefaults = .standard,
        openWallet: @escaping @Sendable () async -> PaykitPushWallet? = { await PaykitWalletService.shared.nativeWallet },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        relay = relayOrigin.map { WalletPushRelay(origin: $0, platform: .apns(env: apnsEnv)) }
        self.defaults = defaults
        self.openWallet = openWallet
        self.sleep = sleep
    }

    /// The relay URL the Dispatch posts wakes to.
    static func relayUrl(_ relay: WalletPushRelay) -> String {
        relay.origin + "/v1/hook"
    }

    /// The app's inputs changed: registers, registers again or unregisters the open wallet to match.
    func update(_ inputs: Inputs) async {
        guard inputs != self.inputs else { return }
        self.inputs = inputs
        guard let wallet = await openWallet() else { return }
        await sync(wallet)
    }

    /// After the wallet opens, or a `PushRemoved` the app didn't ask for: matches the registration to the inputs.
    func sync(_ wallet: PaykitPushWallet) async {
        retry?.cancel()
        retry = nil
        guard let relay, let inputs else { return }
        guard inputs.isAllowed, let token = inputs.deviceToken, !token.isEmpty else {
            await unregister(wallet)
            return
        }
        await register(wallet, relay: relay, token: token, isRepeat: false)
    }

    /// Stops pushes to this device, when the user turned notifications off or signs out. Never at a restore: a backup
    /// restored on another phone shares the App ID, and unregistering there would stop this phone's pushes too
    /// (paykit-rs#840).
    func unregister(_ wallet: PaykitPushWallet) async {
        guard defaults.string(forKey: Self.registeredTokenKey) != nil else { return }
        do {
            try await wallet.unregisterPush()
            defaults.removeObject(forKey: Self.registeredTokenKey)
        } catch {
            Logger.warn("Paykit push not unregistered: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// The identity is gone with its store, and the next one registers afresh.
    func forget() {
        retry?.cancel()
        retry = nil
        defaults.removeObject(forKey: Self.registeredTokenKey)
    }

    private func register(_ wallet: PaykitPushWallet, relay: WalletPushRelay, token: String, isRepeat: Bool) async {
        do {
            // The saved setting resumes an interrupted registration; none is kept after a restore or a removal.
            if defaults.string(forKey: Self.registeredTokenKey) == token, try await wallet.reregisterPush(relay: relay) != nil {
                return
            }
            _ = try await wallet.registerPush(relay: relay, relayUrl: Self.relayUrl(relay), deviceToken: token)
            defaults.set(token, forKey: Self.registeredTokenKey)
        } catch let WalletError.InvalidInput(field) {
            Logger.error("Paykit push setup refused \(field)", context: Self.context)
        } catch let WalletError.NeedsUser(failure) {
            switch failure.code() {
            case "push_relay_quota_exceeded":
                do {
                    _ = try await wallet.rotatePushKey(relay: relay)
                } catch {
                    Logger.warn("Paykit push key not rotated: \(PaykitWalletService.describe(error))", context: Self.context)
                }
            case "push_relay_refused":
                // The saved setting holds the refused inputs, so the next try registers afresh.
                defaults.removeObject(forKey: Self.registeredTokenKey)
                Logger.warn("Paykit push relay refused the registration", context: Self.context)
            case "client_not_now" where !isRepeat:
                // The same call made again may pass; after that only the next trigger tries.
                await register(wallet, relay: relay, token: token, isRepeat: true)
            default:
                Logger.warn("Paykit push not registered: \(failure.code())", context: Self.context)
            }
        } catch let WalletError.RetryLater(failure) where failure.code() == "push_relay_unavailable" {
            let delay = failure.retryAfterMs().map { Duration.milliseconds(Int64($0)) } ?? Self.defaultRetryDelay
            retry = Task {
                guard await (try? sleep(delay)) != nil else { return }
                retry = nil
                await sync(wallet)
            }
        } catch WalletError.OutcomeUnknown where !isRepeat {
            // Each step resumes from the saved setting, so the same call is safe to repeat.
            await register(wallet, relay: relay, token: token, isRepeat: true)
        } catch {
            Logger.warn("Paykit push not registered: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }
}
