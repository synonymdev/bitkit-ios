import Foundation

/// The extension cannot read the app's settings or contacts. Only an enabled installation supplies this snapshot.
/// No session, APNs token, payment amount or note is stored here.
struct PaykitPushContext: Codable, Equatable, Sendable {
    static let requestKey = "bitkit_paykit_request"
    static let identityKey = "bitkit_paykit_identity"
    /// Distinct prefix and payload keys for strictly informational insufficient-balance alerts, so they never replace
    /// other alerts or route a tap to a manual payment prompt.
    static let insufficientBalanceIdPrefix = "allowance-insufficient-"
    static let insufficientBalanceAction = "paykit_allowance_insufficient_balance"
    static let insufficientBalanceRequestKey = "bitkit_paykit_insufficient_request"

    let identity: String
    let appId: Data
    let includesUsdt: Bool
    let names: [String: String]
    /// The alert's texts, by what it is about.
    let request: Text
    let subscription: Text
    /// Nil while Allowances are off, so that no alert names one.
    private(set) var allowance: Text?
    /// Pubky Ring keeps the identity's key, which the extension can't read.
    var isLinkedFromRing = false

    struct Text: Codable, Equatable, Sendable {
        let title: String
        /// With `{name}` in place of the contact's name.
        let body: String
    }

    func text(for subject: PaykitPushSubject) -> Text? {
        switch subject {
        case .request: request
        case .subscription: subscription
        case .allowance: allowance
        }
    }

    /// All that survives a failed withdrawal. Only that installation may retry it.
    struct Installation: Codable, Hashable, Sendable {
        let identity: String
        let appId: Data
    }

    var installation: Installation {
        Installation(identity: identity, appId: appId)
    }

    static var store: Store? {
        Env.paykitPushRelayOrigin == nil ? nil : .live
    }

    static func load() -> Self? {
        store?.load()
    }

    static func suspend(identity: String?) {
        guard let store, let active = store.load(), PubkyPublicKeyFormat.matches(active.identity, identity) else { return }
        try? store.suspend(active.installation)
    }

    func claimFirst(_ subjects: [PaykitPushSubject]) -> PaykitPushSubject? {
        Store.live.claimFirst(subjects, for: self)
    }

    /// Not a blocked contact's, which can wait again.
    static func settled(_ requests: [PaykitIncomingRequest]) -> Set<PaykitPushSubject> {
        let settled = requests.filter { $0.period == nil && [.paid, .cancelled, .declined, .expired].contains($0.status) }
        return Set(settled.map { .request($0.requestId) })
    }

    func forgetNotified(_ settled: Set<PaykitPushSubject>) {
        Store.live.forgetNotified(settled, for: self)
    }

    struct Store: Sendable {
        static let live = Store(directory: Env.paykitStorage)
        let directory: URL

        private struct Snapshot: Codable, Equatable {
            var context: PaykitPushContext?
            var notified = Set<String>()
            var withdrawals = Set<Installation>()

            init() {}

            /// A context that can't be read, as from a Bitkit that kept something else in it, still says which registration goes.
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                withdrawals = try container.decode(Set<Installation>.self, forKey: .withdrawals)
                do {
                    context = try container.decodeIfPresent(PaykitPushContext.self, forKey: .context)
                    // Without it a request is only named once more.
                    notified = (try? container.decode(Set<String>.self, forKey: .notified)) ?? []
                } catch {
                    context = nil
                    try withdrawals.insert(container.decode(Installation.self, forKey: .context))
                }
            }

            mutating func suspend() {
                guard let context else { return }
                withdrawals.insert(context.installation)
                self.context = nil
                notified.removeAll()
            }
        }

        private var url: URL {
            directory.appendingPathComponent("push.json")
        }

        private func read() throws -> Snapshot {
            guard FileManager.default.fileExists(atPath: url.path) else { return Snapshot() }
            return try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
        }

        func load() -> PaykitPushContext? {
            try? read().context
        }

        func owesWithdrawal(_ installation: Installation) -> Bool {
            (try? read().withdrawals.contains(installation)) == true
        }

        func mayBeRegistered(_ installation: Installation) -> Bool {
            guard let snapshot = try? read() else { return false }
            return snapshot.context?.installation == installation || snapshot.withdrawals.contains(installation)
        }

        /// Disable taps and extension wakes immediately, even when the wallet cannot reach Dispatch.
        func suspend(_ installation: Installation) throws {
            try update { snapshot in
                if snapshot.context?.installation == installation {
                    snapshot.suspend()
                }
            }
        }

        func withdrawn(_ installation: Installation) throws {
            try update { snapshot in
                _ = snapshot.withdrawals.remove(installation)
            }
        }

        func notified(_ subject: PaykitPushSubject, identity: String) -> PaykitPushContext? {
            guard let snapshot = try? read(), snapshot.context?.identity == identity, snapshot.notified.contains(subject.text)
            else { return nil }
            return snapshot.context
        }

        func save(_ context: PaykitPushContext) throws {
            try update { snapshot in
                guard !snapshot.withdrawals.contains(context.installation) else { throw CancellationError() }
                if snapshot.context?.installation != context.installation {
                    snapshot.suspend()
                }
                snapshot.context = context
            }
        }

        /// No alert names an Allowance until a context with their text is saved again.
        func leaveOutAllowances() throws {
            _ = try update { $0.context?.allowance = nil }
        }

        /// The wallet lock was released when the wake ended. Another wake or a sign-out could have won the race since.
        func claimFirst(_ subjects: [PaykitPushSubject], for context: PaykitPushContext) -> PaykitPushSubject? {
            try? update(wait: false) { snapshot in
                guard snapshot.context == context else { return nil }
                return subjects.first { snapshot.notified.insert($0.text).inserted }
            }
        }

        func forgetNotified(_ settled: Set<PaykitPushSubject>, for context: PaykitPushContext) {
            guard !settled.isEmpty else { return }
            try? update(wait: false) { snapshot in
                guard snapshot.context == context else { return }
                snapshot.notified.subtract(settled.map(\.text))
            }
        }

        private func update<T>(wait: Bool = true, _ body: (inout Snapshot) throws -> T) throws -> T {
            let time = BackgroundTime(name: "paykit push context")
            defer { time.end() }
            let path = directory.appendingPathComponent("push.lock").path
            let lock = open(path, O_CREAT | O_RDWR, 0o600)
            guard lock >= 0 else { throw POSIXError(.EIO) }
            defer { close(lock) }
            // Failure to set the lock file’s protection must not prevent an opt-out.
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
            guard flock(lock, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EIO) }
            defer { flock(lock, LOCK_UN) }

            let old = try read()
            var snapshot = old
            let result = try body(&snapshot)
            guard snapshot != old else { return result }
            if snapshot.context == nil, snapshot.withdrawals.isEmpty {
                try FileManager.default.removeItem(at: url)
            } else {
                try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            return result
        }
    }
}
