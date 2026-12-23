import Foundation
import Paykit

/// What this device keeps about each subscription the user pays, in a file next to the Paykit store so it goes with the store.
struct PaykitSubscriptionStates: Sendable {
    struct State: Codable, Equatable {
        /// The starts of the due Billing Periods the user dismissed, in milliseconds.
        var dismissedPeriods: Set<UInt64> = []
    }

    let url: URL

    static var live: PaykitSubscriptionStates {
        PaykitSubscriptionStates(url: Env.paykitStorage.appendingPathComponent("subscriptions.json"))
    }

    /// The states by `RequestId.key`; none when no file was written yet.
    func load() throws -> [String: State] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: State].self, from: Data(contentsOf: url))
    }

    func save(_ states: [String: State]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(states).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
