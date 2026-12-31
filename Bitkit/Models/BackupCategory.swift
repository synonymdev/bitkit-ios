import Foundation

enum BackupCategory: String, CaseIterable {
    /// ldk-node kept this one itself. Only its key stays readable, for the statuses an earlier version saved.
    case lightningConnections = "LIGHTNING_CONNECTIONS"
    case activity = "ACTIVITY"
    case wallet = "WALLET"
    case usdt = "USDT_RECOVERY"
    case settings = "SETTINGS"
    case widgets = "WIDGETS"
    case metadata = "METADATA"
    case sparkExit = "SPARK_EXIT"

    /// The categories the app backs up and lists. A new one belongs here too.
    static let allCases: [BackupCategory] = [.activity, .wallet, .usdt, .settings, .widgets, .metadata, .sparkExit]
}

// MARK: - UI Extensions

extension BackupCategory {
    var uiIcon: String {
        switch self {
        case .activity:
            return "transfer"
        case .wallet:
            return "timer-alt"
        case .usdt:
            return "usdt-settings"
        case .settings:
            return "gear-six"
        case .widgets:
            return "stack"
        case .metadata:
            return "tag"
        case .sparkExit, .lightningConnections:
            return "bolt-hollow"
        }
    }

    var uiTitle: String {
        switch self {
        case .lightningConnections:
            return ""
        case .activity:
            return t("settings__backup__category_transaction_log")
        case .wallet:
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
