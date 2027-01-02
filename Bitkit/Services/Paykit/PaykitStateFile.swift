import Foundation

/// What this device keeps beside Paykit's own records; empty when nothing was saved yet.
protocol PaykitStoredState: Codable, Equatable {
    init()
}

/// A `PaykitStoredState` in a file next to the Paykit store, so it goes with the store.
struct PaykitStateFile<State: PaykitStoredState>: Sendable {
    let url: URL

    /// An empty state when no file was written yet. One that can't be read throws, so a save never replaces what it holds.
    func load() throws -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return State() }
        return try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
    }

    func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Writes only a state that `change` changed.
    func mutate(_ change: (inout State) -> Void) throws {
        let current = try load()
        var changed = current
        change(&changed)
        if changed != current {
            try save(changed)
        }
    }
}
