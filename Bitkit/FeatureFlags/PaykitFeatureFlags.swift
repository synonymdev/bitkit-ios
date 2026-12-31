import Foundation
import Observation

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
        isUIAvailable(dispatchOrigin: Env.paykitDispatchOrigin)
    }

    /// The Paykit wallet everything needs opens only with a Dispatch, which mainnet has none of.
    static func isUIAvailable(dispatchOrigin: String?) -> Bool {
        #if FEATURE_PAYKIT_UI_DISABLED
            false
        #else
            dispatchOrigin != nil
        #endif
    }

    /// Off keeps payments, requests and contacts away; the profile stays. A view that reads it follows the switch.
    static var isUIEnabled: Bool {
        isUIAvailable && uiSwitch.isOn
    }

    /// The Dev Settings switch, on until the user turns it off.
    static let uiSwitch = PaykitUISwitch()

    /// Whether a contact can be paid without a request.
    static var canPayWithoutRequest: Bool {
        canPayWithoutRequest(dispatchOrigin: Env.paykitDispatchOrigin, isSwitchOn: uiSwitch.isOn)
    }

    static func canPayWithoutRequest(dispatchOrigin: String?, isSwitchOn: Bool) -> Bool {
        isUIAvailable(dispatchOrigin: dispatchOrigin) && isSwitchOn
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
