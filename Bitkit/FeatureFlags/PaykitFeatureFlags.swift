import Foundation

/// Paykit is off in every build while it moves to v0.2: no Paykit screen, row, deep link or background job is reachable.
enum PaykitFeatureFlags {
    static var isUIAvailable: Bool {
        false
    }

    static var isUIEnabled: Bool {
        false
    }

    /// Paying a contact without a request, which stays off until its review was tried on devices.
    static var canPayWithoutRequest: Bool {
        false
    }

    /// Paying a contact that shared no private details at its public ones, which stays off until the review says that the
    /// address is public.
    static var canPayPublicEndpoints: Bool {
        false
    }
}
