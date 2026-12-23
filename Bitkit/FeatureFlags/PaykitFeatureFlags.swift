import Foundation

/// Paykit is off in every build while it moves to v0.2: no Paykit screen, row, deep link or background job is reachable.
enum PaykitFeatureFlags {
    static var isUIAvailable: Bool {
        false
    }

    static var isUIEnabled: Bool {
        false
    }

    /// Paying a contact without a request needs `NativeWallet.payWithoutRequest` and `payeePublicEndpoints`
    /// (pubky/paykit-rs#956), which no Paykit release carries yet.
    static var canPayWithoutRequest: Bool {
        false
    }
}
