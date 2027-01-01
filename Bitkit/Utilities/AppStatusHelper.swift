import SwiftUI

enum HealthStatus: String {
    case ready
    case pending
    case error

    var iconBackground: Color {
        switch self {
        case .ready: return .green16
        case .pending: return .yellow16
        case .error: return .red16
        }
    }

    var iconColor: Color {
        switch self {
        case .ready: return .greenAccent
        case .pending: return .yellowAccent
        case .error: return .redAccent
        }
    }
}

/// The step of a running force transfer, which picks its App Status subtitle: `settings__status__exit__funding` while it
/// asks for fee funding, `settings__status__spark__exit` otherwise.
enum ExitStatusStep: String {
    case funding
    case pending

    /// The Spark row's text while the force transfer runs, on App Status and Spark's connection screen.
    var descriptionKey: String {
        self == .funding ? "settings__status__exit__funding" : "settings__status__spark__exit"
    }
}

@MainActor
struct AppStatusHelper {
    /// Nil while no emergency exit runs. Asks for fee funding only while no payment covers it, as the progress screen does.
    nonisolated static func exitStep(record: SparkExitRecord?, fundingState: SparkExitFundingState? = nil) -> ExitStatusStep? {
        guard let record, record.isActive else { return nil }
        guard record.fundingShortfallSats != nil else { return .pending }
        switch fundingState ?? SparkExitMath.fundingState(record, utxos: nil) {
        case .paid, .seen: return .pending
        default: return .funding
        }
    }

    static func internetStatus(network: NetworkMonitor) -> HealthStatus {
        return network.isConnected ? .ready : .error
    }

    static func bitcoinNodeStatus(from wallet: WalletViewModel, network: NetworkMonitor) -> HealthStatus {
        bitcoinNodeStatus(
            isOnline: network.isConnected,
            hasReachedElectrum: wallet.hasReachedCurrentElectrumServer,
            savings: OnchainReadinessSource.shared.current
        )
    }

    /// Savings ask the server: the row is ready once a sync of this run ended and red when the last one failed or savings
    /// cannot be used. Until the first one ends it keeps the last result against this server instead of "Connecting...".
    nonisolated static func bitcoinNodeStatus(isOnline: Bool, hasReachedElectrum: Bool, savings: OnchainReadiness) -> HealthStatus {
        guard isOnline, !savings.lastSyncFailed, savings.unavailableText == nil else {
            return .error
        }
        return savings.lastSyncAt != nil || hasReachedElectrum ? .ready : .pending
    }

    /// Spark carries Lightning, except during a force transfer, which takes it off the Lightning rail.
    static func lightningStatus(network: NetworkMonitor) -> HealthStatus {
        lightningStatus(sparkStatus: sparkStatus(network: network), isExiting: SparkManager.shared.isExiting)
    }

    nonisolated static func lightningStatus(sparkStatus: HealthStatus?, isExiting: Bool) -> HealthStatus {
        isExiting ? .error : sparkStatus ?? .error
    }

    /// Spark can take payments only while the device is online, the same check that shows it "Offline...".
    static func isSparkReceiving(network: NetworkMonitor) -> Bool {
        network.isConnected && SparkManager.shared.isReceiving
    }

    /// Nil where Spark is unsupported.
    static func sparkStatus(network: NetworkMonitor) -> HealthStatus? {
        let spark = SparkManager.shared
        return sparkStatus(
            isOnline: network.isConnected,
            isSupported: spark.isSupported,
            isReady: spark.isReady,
            hasStartFailed: spark.hasStartFailed
        )
    }

    /// Spark's detail has no balance to show until Spark has read its state; once it has, the detail opens offline too.
    nonisolated static func opensSparkDetail(status: HealthStatus, isReady: Bool) -> Bool {
        status == .ready || isReady
    }

    nonisolated static func sparkStatus(isOnline: Bool, isSupported: Bool, isReady: Bool, hasStartFailed: Bool) -> HealthStatus? {
        guard isSupported else { return nil }
        guard isOnline else { return .error }
        if isReady {
            return .ready
        }
        return hasStartFailed ? .error : .pending
    }

    static func combinedAppStatus(from wallet: WalletViewModel, network: NetworkMonitor) -> HealthStatus {
        let internetState = internetStatus(network: network)
        let bitcoinNodeState = bitcoinNodeStatus(from: wallet, network: network)

        let exit = SparkExitManager.shared
        let sparkState: HealthStatus? = exitStep(record: exit.record, fundingState: exit.fundingState) != nil
            ? .pending
            : sparkStatus(network: network)

        return headerStatus(
            internet: internetState, savings: bitcoinNodeState, spark: sparkState, hasSynced: wallet.hasSyncedOnchainSinceStart
        )
    }

    /// The icon in the header and the drawer. Until savings synced once, it holds their error back, as a first try can fail
    /// and the next one succeed. The row of App Status shows it at once, and being offline always shows.
    nonisolated static func headerStatus(
        internet: HealthStatus, savings: HealthStatus, spark: HealthStatus?, hasSynced: Bool
    ) -> HealthStatus {
        let isHeldBack = savings == .error && internet != .error && !hasSynced
        return combinedStatus(of: [internet, isHeldBack ? .ready : savings, spark])
    }

    /// Red when any component errs, yellow when any is pending, green otherwise; a nil component (Spark where it is
    /// unsupported) does not count.
    nonisolated static func combinedStatus(of states: [HealthStatus?]) -> HealthStatus {
        let states = states.compactMap { $0 }
        if states.contains(.error) {
            return .error
        }
        if states.contains(.pending) {
            return .pending
        }
        return .ready
    }
}
