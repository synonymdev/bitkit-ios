import Foundation

/// What the open app repeats for the signed-in pubky while it is online: its record stays published, and sellers the user
/// followed in the Shop become contacts without leaving the app.
@MainActor
struct PubkyForegroundUpkeep {
    nonisolated static let interval: Duration = .seconds(10)

    /// The signed-in pubky, nil while nothing may run for it.
    let publicKey: () -> String?
    /// Called every round; the republisher itself decides when a publication is due.
    var republish: (String) -> Void = { PubkyIdentityRepublisher.shared.startRepublish(publicKey: $0) }
    let importShopContacts: () -> Void

    func run(every interval: Duration = Self.interval) async {
        while !Task.isCancelled {
            if let publicKey = publicKey() {
                republish(publicKey)
                importShopContacts()
            }
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
        }
    }
}
