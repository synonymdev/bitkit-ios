import Foundation
import Observation

/// Paykit is on in regtest builds only while it moves to v0.2: no other build reaches a Paykit screen, row, deep link or
/// background job.
enum PaykitFeatureFlags {
    /// Only the Dev Settings switch stores this key, and it counts only while dev mode is on.
    static let allowancesEnabledKey = "allowancesEnabled"
    static let allowancesEnabledByDefault = true

    /// Whether Allowances show and pay automatically.
    static var areAllowancesEnabled: Bool {
        let defaults = UserDefaults.standard
        return areAllowancesEnabled(
            isDevModeEnabled: defaults.object(forKey: "showDevSettings") as? Bool ?? Env.isDebug,
            override: defaults.object(forKey: allowancesEnabledKey) as? Bool
        )
    }

    /// A dev flag: the Dev Settings `override` counts only while dev mode is on.
    static func areAllowancesEnabled(
        isDevModeEnabled: Bool,
        override: Bool?,
        default defaultValue: Bool = allowancesEnabledByDefault
    ) -> Bool {
        isDevModeEnabled ? override ?? defaultValue : defaultValue
    }

    static var isUIAvailable: Bool {
        Env.network == .regtest
    }

    /// Off keeps payments, requests and contacts away; the profile stays. A view that reads it follows the switch.
    static var isUIEnabled: Bool {
        isUIAvailable && uiSwitch.isOn
    }

    /// The Dev Settings switch, on until the user turns it off.
    static let uiSwitch = PaykitUISwitch()

    /// Paying a contact without a request: on in regtest builds only, until its review was tried on devices.
    static var canPayWithoutRequest: Bool {
        Env.network == .regtest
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
