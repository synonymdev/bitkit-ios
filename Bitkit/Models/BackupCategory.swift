import Foundation

enum BackupCategory: String, CaseIterable {
    case lightningConnections = "LIGHTNING_CONNECTIONS"
    case activity = "ACTIVITY"
    case wallet = "WALLET"
    case usdt = "USDT_RECOVERY"
    case settings = "SETTINGS"
    case widgets = "WIDGETS"
    case metadata = "METADATA"
    case sparkExit = "SPARK_EXIT"
    /// Paykit's own store. It has no row in the settings: the wallet's row tells when it isn't backed up.
    case paykitStore = "paykit_store"
}

// MARK: - UI Extensions

extension BackupCategory {
    var uiIcon: String {
        switch self {
        case .lightningConnections:
            return "bolt-hollow"
        case .activity:
            return "transfer"
        case .wallet, .paykitStore:
            return "timer-alt"
        case .usdt:
            return "usdt-settings"
        case .settings:
            return "gear-six"
        case .widgets:
            return "stack"
        case .metadata:
            return "tag"
        case .sparkExit:
            return "bolt-hollow"
        }
    }

    var uiTitle: String {
        switch self {
        case .lightningConnections:
            return t("settings__backup__category_connections")
        case .activity:
            return t("settings__backup__category_transaction_log")
        case .wallet, .paykitStore:
            return t("settings__backup__category_wallet")
        case .usdt:
            return t("usdt__settings_title")
        case .settings:
            return t("settings__backup__category_settings")
        case .widgets:
            return t("settings__backup__category_widgets")
        case .metadata:
            return t("settings__backup__category_tags")
        case .sparkExit:
            return t("settings__backup__category_spark_exit")
        }
    }
}
