import Foundation

/// The recovery screen shows, and nothing starts the wallet until the next launch. A class, so that a stored closure reads
/// the current value.
@MainActor
final class RecoveryMode: ObservableObject {
    @Published private(set) var isShown = false

    private let stopSavings: @MainActor () async -> Void
    private let stopSpark: @MainActor () async -> Void

    init(
        stopSavings: @escaping @MainActor () async -> Void = { await OnchainWalletStarter.shared.stop() },
        stopSpark: @escaping @MainActor () async -> Void = { await SparkManager.shared.stopForRecovery() }
    ) {
        self.stopSavings = stopSavings
        self.stopSpark = stopSpark
    }

    /// The screen shows at once. Spark is stopped beside Savings, as it waits for a send that runs.
    @discardableResult
    func show() -> Task<Void, Never> {
        isShown = true
        return Task {
            async let savings: Void = stopSavings()
            async let spark: Void = stopSpark()
            _ = await (savings, spark)
        }
    }
}

/// Whether Spark may connect. `SparkManager` asks it at each start and again right before it connects.
@MainActor
struct SparkStartGate {
    let recovery: RecoveryMode
    let wipe: WipeCoordinator
    let profile: PubkyProfileManager
    var hasPendingRestore: () -> Bool = { BackupService.shared.hasPendingWalletRestore() }

    var isOpen: Bool {
        !wipe.isGateUp && !profile.removalRecovery.blocksWalletStartup && !recovery.isShown && !hasPendingRestore()
    }

    func connect(to spark: SparkManager) {
        spark.mayStart = { isOpen }
    }
}
