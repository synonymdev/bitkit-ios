import Foundation
import Observation

/// Paykit is off in every build while it moves to v0.2: no Paykit screen, row, deep link or background job is reachable.
enum PaykitFeatureFlags {
    static var isUIAvailable: Bool {
        false
    }

    /// Off keeps payments, requests and contacts away; the profile stays. A view that reads it follows the switch.
    static var isUIEnabled: Bool {
        isUIAvailable && uiSwitch.isOn
    }

    /// The Dev Settings switch, on until the user turns it off.
    static let uiSwitch = PaykitUISwitch()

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

/// Stored under the key Bitkit 3.2 used, so whoever turned Paykit off there keeps it off.
@Observable
final class PaykitUISwitch: @unchecked Sendable {
    static let key = "paykitUiEnabled"

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isOn: Bool {
        get {
            access(keyPath: \.isOn)
            return defaults.object(forKey: Self.key) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.isOn) { defaults.set(newValue, forKey: Self.key) }
        }
    }
}
