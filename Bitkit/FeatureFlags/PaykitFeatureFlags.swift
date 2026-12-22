import Foundation

/// Paykit is off in every build while it moves to v0.2: no Paykit screen, row, deep link or background job is reachable.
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
        false
    }

    static var isUIEnabled: Bool {
        false
    }

    /// Paying a contact without a request, which stays off until its review was tried on devices.
    static var canPayWithoutRequest: Bool {
        false
    }
}
