import SwiftUI

/// How each vendor's devices are shown and named across the hardware wallet screens.
extension HwWalletVendor {
    /// The device illustration shown when pairing and viewing a hardware wallet.
    var deviceImageName: String {
        switch self {
        case .trezor: "trezor-device"
        case .blockstream: "jade-device"
        }
    }

    /// The illustration shown while the device signs a transaction.
    var signImageName: String {
        switch self {
        case .trezor: "trezor-card"
        case .blockstream: "jade-card"
        }
    }

    /// The angled device on the transfer to spending sign screen, partly behind its button.
    var transferSignImageName: String {
        switch self {
        case .trezor: "trezor-angled"
        case .blockstream: "jade-card"
        }
    }

    /// Tilt of the device on the Found step, as each vendor's Found frame draws it (the Jade lies at -45°).
    var foundImageRotation: Angle {
        switch self {
        case .trezor: .zero
        case .blockstream: .degrees(-45)
        }
    }

    var modelName: String {
        switch self {
        case .trezor: t("hardware__device_model_trezor")
        case .blockstream: t("hardware__device_model_jade")
        }
    }

    var foundHeader: String {
        switch self {
        case .trezor: t("hardware__found_header")
        case .blockstream: t("hardware__found_header_jade")
        }
    }

    var pairedHeader: String {
        switch self {
        case .trezor: t("hardware__paired_header")
        case .blockstream: t("hardware__paired_header_jade")
        }
    }

    var sendSignButtonTitle: String {
        switch self {
        case .trezor: t("hardware__send_open_connect")
        case .blockstream: t("hardware__send_open_connect_jade")
        }
    }

    /// Passphrase (hidden) wallets are a Trezor feature; a Jade holds one wallet per device.
    var supportsPassphraseWallets: Bool {
        switch self {
        case .trezor: true
        case .blockstream: false
        }
    }
}
