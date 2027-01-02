import Combine
import Foundation
import SwiftUI

/// ViewModel for backup status and operations
@MainActor
class BackupViewModel: ObservableObject {
    @Published var backupStatuses: [BackupCategory: BackupItemStatus] = [:]

    private let paykitStores: PaykitStoreBackups
    private var cancellables = Set<AnyCancellable>()

    init(paykitStores: PaykitStoreBackups = .shared) {
        self.paykitStores = paykitStores
        backupStatuses = BackupService.shared.getAllBackupStatuses()

        BackupService.shared.backupStatusesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] statuses in
                self?.backupStatuses = statuses
            }
            .store(in: &cancellables)
    }

    /// Gets the backup status for a specific category. The wallet counts as not backed up while Paykit's store, which has no
    /// row of its own, isn't.
    func getStatus(for category: BackupCategory) -> BackupItemStatus {
        let status = backupStatuses[category] ?? BackupItemStatus()
        guard category == .wallet, !status.running, isPaykitStoreBackupFailed else { return status }
        return BackupItemStatus(synced: status.synced, required: max(status.required, status.synced + 1), running: false)
    }

    private var isPaykitStoreBackupFailed: Bool {
        guard paykitStores.isReady, let store = backupStatuses[.paykitStore] else { return false }
        return store.isRequired && !store.running
    }

    func iconColor(for status: BackupItemStatus) -> Color {
        if status.running {
            return .yellowAccent
        } else if status.isRequired {
            return .redAccent
        } else {
            return .greenAccent
        }
    }

    func backgroundColor(for status: BackupItemStatus) -> Color {
        if status.running {
            return .yellow16
        } else if status.isRequired {
            return .red16
        } else {
            return .green16
        }
    }

    /// Formats the status text for display
    func formatStatusText(for category: BackupCategory) -> String {
        let status = getStatus(for: category)

        if status.running {
            return "Running"
        }

        if status.isRequired {
            return "Required"
        }

        if status.synced > 0 {
            let syncedDate = Date(timeIntervalSince1970: TimeInterval(status.synced))
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = Locale.current
            formatter.dateTimeStyle = .named
            formatter.unitsStyle = .full

            let relativeTime = formatter.localizedString(for: syncedDate, relativeTo: Date())
            return relativeTime.prefix(1).uppercased() + relativeTime.dropFirst()
        }

        return "Never"
    }

    /// Triggers a backup for the specified category
    func triggerBackup(for category: BackupCategory) {
        let retriesPaykitStore = category == .wallet && isPaykitStoreBackupFailed
        Task {
            await BackupService.shared.triggerBackup(category: category)
            if retriesPaykitStore {
                await BackupService.shared.triggerBackup(category: .paykitStore)
            }
        }
    }
}
