import Foundation
import os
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
    private static let maxRetryAfterMs: UInt64 = 3_600_000

    /// What the app allows: a device token, while Bitkit's notifications are on and iOS authorizes them. Nil while it is
    /// not known yet, as on a cold launch before iOS and APNs answer, which changes nothing.
    struct Inputs: Hashable {
        var deviceToken: String?
        var isAllowed: Bool?
    }

    private let relay: WalletPushRelay?
    private let defaults: UserDefaults
    private let openWallet: @Sendable () async -> PaykitPushWallet?
    private let sleep: @Sendable (Duration) async throws -> Void
    /// The newest inputs, taken in call order, so updates that reach the actor out of order apply the last.
    private let latest = OSAllocatedUnfairLock<Inputs?>(initialState: nil)
    /// The inputs the registration last matched.
    private var inputs: Inputs?
    private var retry: Task<Void, Never>?
    /// The wallet answered `client_not_now`: the registration is tried again after the feed's next receive.
    private var isDueAfterReceive = false
    private var isAfterReceive = false
    /// Counts the identities forgotten, so a call that outlasts a sign-out or wipe keeps nothing and owes nothing.
    private var forgets = 0
    /// The calls run one at a time, so none resumes on state a later one changed. Ends when the last call ends, or
    /// when its caller stops waiting.
    private var tail: AsyncStream<Void>?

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

    /// The app's inputs changed: taken at once, then the open wallet registers, registers again or unregisters to match
    /// in the background.
    @discardableResult
    nonisolated func update(_ inputs: Inputs) -> Task<Void, Never> {
        latest.withLock { $0 = inputs }
        return Task.detached { await self.applyLatest() }
    }

    /// After the wallet opens, or a `PushRemoved` the app didn't ask for: matches the registration to the inputs.
    func sync(_ wallet: PaykitPushWallet) async {
        await serially { await self.syncNow(wallet) }
    }

    /// After each receive of the feed: a registration put off by `client_not_now` runs again.
    func afterReceive(_ wallet: PaykitPushWallet) async {
        await serially { await self.afterReceiveNow(wallet) }
    }

    /// Stops pushes to this device, when the user turned notifications off or signs out. Never at a restore: a backup
    /// restored on another phone shares the App ID, and unregistering there would stop this phone's pushes too
    /// (paykit-rs#840).
    func unregister(_ wallet: PaykitPushWallet) async {
        await serially { await self.unregisterNow(wallet) }
    }

    /// The identity is gone with its store, and the next one registers afresh. It acts at once: a call still running or
    /// waiting keeps nothing.
    func forget() {
        forgets += 1
        retry?.cancel()
        retry = nil
        isDueAfterReceive = false
        defaults.removeObject(forKey: Self.registeredTokenKey)
    }

    /// A caller that stops waiting, such as a teardown past its deadline, cancels its call and returns at once. Paykit
    /// calls ignore cancellation, so the next call still waits until a call that started really returns: two never overlap.
    private func serially(_ operation: @escaping @Sendable () async -> Void) async {
        let previous = tail
        let forgetsAtCall = forgets
        let (end, ended) = AsyncStream<Void>.makeStream()
        let (done, finished) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer {
                ended.finish()
                finished.finish()
            }
            if let previous {
                // In a task of its own, so a cancelled middle call still waits for the one before it to return.
                await Task { for await _ in previous {} }.value
            }
            guard forgets == forgetsAtCall, !Task.isCancelled else { return }
            await operation()
        }
        tail = end
        await withTaskCancellationHandler {
            for await _ in done {}
        } onCancel: {
            task.cancel()
            finished.finish()
        }
    }

    private func applyLatest() async {
        await serially {
            guard let wallet = await self.takeLatest() else { return }
            await self.syncNow(wallet)
        }
    }

    /// The open wallet when the newest inputs differ from those the registration matched.
    private func takeLatest() async -> PaykitPushWallet? {
        guard latest.withLock({ $0 }) != inputs else { return nil }
        return await openWallet()
    }

    private func afterReceiveNow(_ wallet: PaykitPushWallet) async {
        guard isDueAfterReceive else { return }
        isAfterReceive = true
        defer { isAfterReceive = false }
        await syncNow(wallet)
    }

    private func syncNow(_ wallet: PaykitPushWallet) async {
        retry?.cancel()
        retry = nil
        isDueAfterReceive = false
        let inputs = latest.withLock { $0 }
        self.inputs = inputs
        guard let relay, let inputs, let isAllowed = inputs.isAllowed else { return }
        guard isAllowed else {
            await unregisterNow(wallet)
            return
        }
        guard let token = inputs.deviceToken, !token.isEmpty else { return }
        await register(wallet, relay: relay, token: token)
    }

    private func unregisterNow(_ wallet: PaykitPushWallet) async {
        guard defaults.string(forKey: Self.registeredTokenKey) != nil else { return }
        let started = forgets
        do {
            try await wallet.unregisterPush()
            guard forgets == started else { return }
            defaults.removeObject(forKey: Self.registeredTokenKey)
        } catch {
            Logger.warn("Paykit push not unregistered: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    private func register(_ wallet: PaykitPushWallet, relay: WalletPushRelay, token: String, isRepeat: Bool = false) async {
        let started = forgets
        do {
            // The saved setting resumes an interrupted registration; none is kept after a restore or a removal.
            if defaults.string(forKey: Self.registeredTokenKey) == token {
                let resumed = try await wallet.reregisterPush(relay: relay)
                guard forgets == started, resumed == nil else { return }
            }
            _ = try await wallet.registerPush(relay: relay, relayUrl: Self.relayUrl(relay), deviceToken: token)
            guard forgets == started else { return }
            defaults.set(token, forKey: Self.registeredTokenKey)
        } catch _ where forgets != started {
            return
        } catch let WalletError.InvalidInput(field) {
            Logger.error("Paykit push setup refused \(field)", context: Self.context)
        } catch let WalletError.NeedsUser(failure) {
            switch failure.code() {
            case "push_relay_quota_exceeded":
                do {
                    _ = try await wallet.rotatePushKey(relay: relay)
                    // Registered under the new key, so a later change unregisters or resumes it.
                    if forgets == started {
                        defaults.set(token, forKey: Self.registeredTokenKey)
                    }
                } catch {
                    Logger.warn("Paykit push key not rotated: \(PaykitWalletService.describe(error))", context: Self.context)
                }
            case "push_relay_refused":
                // The saved setting holds the refused inputs, so the next try registers afresh.
                defaults.removeObject(forKey: Self.registeredTokenKey)
                Logger.warn("Paykit push relay refused the registration", context: Self.context)
            case "client_not_now":
                // Put off again after that, it waits for the next trigger.
                isDueAfterReceive = !isAfterReceive
            default:
                Logger.warn("Paykit push not registered: \(failure.code())", context: Self.context)
            }
        } catch let WalletError.RetryLater(failure) where failure.code() == "push_relay_unavailable" {
            let delay = failure.retryAfterMs().map { Duration.milliseconds(Int64(min($0, Self.maxRetryAfterMs))) } ?? Self.defaultRetryDelay
            retry = Task {
                guard await (try? sleep(delay)) != nil, !Task.isCancelled else { return }
                // The wallet open when it fires, not the one that asked to wait. A forget or a newer sync while it opens
                // cancels this retry, so it is still `retry` until then.
                guard let wallet = await openWallet(), !Task.isCancelled, forgets == started else { return }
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
