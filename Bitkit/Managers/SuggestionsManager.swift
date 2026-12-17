import Combine
import SwiftUI

@MainActor
final class SuggestionsManager: ObservableObject {
    @Published private(set) var dismissedIds: Set<String> = []

    private let userDefaultsKey = "dismissedSuggestions"
    private var mergedSubscription: AnyCancellable?

    /// Sent when another device's dismissals were merged into the stored ones, so the next dismiss keeps them.
    static let dismissedMerged = PassthroughSubject<Void, Never>()

    init() {
        reloadDismissed()
        mergedSubscription = Self.dismissedMerged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.reloadDismissed() }
    }

    func dismiss(_ suggestionId: String) {
        dismissedIds.insert(suggestionId)
        saveDismissed()
    }

    func resetDismissed() {
        dismissedIds.removeAll()
        saveDismissed()
    }

    func isDismissed(_ suggestionId: String) -> Bool {
        dismissedIds.contains(suggestionId)
    }

    func reloadDismissed() {
        let dismissedArray = UserDefaults.standard.stringArray(forKey: userDefaultsKey) ?? []
        dismissedIds = Set(dismissedArray)
    }

    private func saveDismissed() {
        let dismissedArray = Array(dismissedIds)
        UserDefaults.standard.set(dismissedArray, forKey: userDefaultsKey)
    }
}
