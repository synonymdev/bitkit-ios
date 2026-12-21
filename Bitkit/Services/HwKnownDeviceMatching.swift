import Foundation

/// Decides which stored entry a fresh connect refreshes, and which entries it supersedes.
///
/// A passphrase wallet is a separate identity on the same physical device, so the transport id
/// alone no longer identifies an entry: matching by it would overwrite another identity or blend
/// two identities' xpubs into one record. Shared key material is the identity.
enum HwKnownDeviceMatching {
    /// The entry this connect refreshed: among the entries of this transport, the one whose xpubs
    /// overlap the freshly read set. Only an entry stored before any xpub was captured has no
    /// identity to conflict with and can be adopted instead. Anything else is a new identity.
    static func previous(
        in devices: [HwKnownDevice],
        deviceId: String,
        fetchedXpubs: [String: String]
    ) -> HwKnownDevice? {
        let candidates = devices.filter { $0.id == deviceId }
        let fetched = Set(fetchedXpubs.values)
        if let overlapping = candidates.first(where: { !Set($0.xpubs.values).isDisjoint(with: fetched) }) {
            return overlapping
        }
        guard candidates.count == 1, let only = candidates.first, only.xpubs.isEmpty else { return nil }
        return only
    }

    /// The entry a new record inherits its Bitkit-side label from. Labels are set for the wallet,
    /// not for the transport it happens to be reached over, so a wallet showing up on a new path
    /// keeps the name the user gave it instead of falling back to the device's own.
    static func named(
        in devices: [HwKnownDevice],
        previous: HwKnownDevice?,
        walletKey: String
    ) -> HwKnownDevice? {
        previous ?? devices.first { $0.walletKey == walletKey }
    }

    /// The wallet id of a stored entry of `vendor` holding the wallet of `xpubs`. A QR export carries one
    /// account and a Bluetooth connect reads them all, so the same device adds one entry with a subset
    /// of the other's keys.
    static func walletIdSharingAccount(
        in devices: [HwKnownDevice],
        xpubs: [String: String],
        vendor: HwWalletVendor
    ) -> String? {
        devices.lazy
            .filter { $0.vendor == vendor && isSameWallet($0, as: xpubs) }
            .compactMap(\.resolvedWalletId)
            .filter { !$0.isEmpty }
            .first
    }

    /// Whether `device` holds the wallet of `xpubs`. A Jade is matched on its native segwit account
    /// alone: a QR export can list other accounts, and one key shared there must not join two wallets.
    static func isSameWallet(_ device: HwKnownDevice, as xpubs: [String: String]) -> Bool {
        switch device.vendor {
        case .blockstream:
            guard let funding = xpubs[fundingKey] else { return false }
            return device.xpubs[fundingKey] == funding
        case .trezor:
            return device.sharesAccount(with: xpubs)
        }
    }

    /// A stored Jade wallet that a QR export's `xpubs` disagree with. An entry is checked when it shares a key
    /// with the export or holds its native segwit account; it must then hold each key under the same address type
    /// and no other key for a type both carry, and come from the same seed when both name its `masterFingerprint`,
    /// which signing takes from the newest entry. A genuine export of a paired Jade always agrees, and one from
    /// firmware without taproot only leaves that type out.
    static func conflictingJade(in devices: [HwKnownDevice], xpubs: [String: String], masterFingerprint: String) -> HwKnownDevice? {
        let keys = Set(xpubs.values)
        return devices.first { device in
            guard device.vendor == .blockstream,
                  !keys.isDisjoint(with: device.xpubs.values) || isSameWallet(device, as: xpubs)
            else { return false }
            if let stored = device.masterFingerprint, stored.caseInsensitiveCompare(masterFingerprint) != .orderedSame {
                return true
            }
            return xpubs.contains { type, xpub in
                device.xpubs[type].map { $0 != xpub } ?? device.xpubs.values.contains(xpub)
            }
        }
    }

    /// The id for a wallet no stored entry holds. `keptWalletIds` still carry a removed or restored
    /// wallet's name or tags; a candidate among them wins, so that data comes back.
    ///
    /// A Jade's identity is its native segwit account: a QR export holds only that account while a
    /// Bluetooth connect reads them all, so both must reach the same id. Before that, a Jade's id came
    /// from all its accounts; that id stays a candidate so data kept under it is found again.
    static func derivedWalletId(
        xpubs: [String: String],
        vendor: HwWalletVendor,
        keptWalletIds: Set<String>,
        derive: ([String: String], HwWalletVendor) -> String? = { try? HwWalletId.derive(xpubs: $0, vendor: $1) }
    ) -> String? {
        let fromAll = xpubs.isEmpty ? nil : derive(xpubs, vendor)
        let fromFunding = jadeFundingWalletId(xpubs: xpubs, vendor: vendor, derive: derive)
        var candidates: [String] = []
        for id in [fromFunding, fromAll].compactMap({ $0 }) where !id.isEmpty && !candidates.contains(id) {
            candidates.append(id)
        }
        return candidates.first(where: keptWalletIds.contains) ?? candidates.first
    }

    /// The all-accounts ids of a Jade with `xpubs` that still have data kept under them (`keptWalletIds`, or all when nil) while
    /// the wallet now has another `walletId`. A Jade first added by QR code gets its native segwit id, so a name or
    /// tags an older version kept under the all-accounts id can be moved over only once a wired connect reads
    /// every account. A Jade paired on firmware without taproot kept its data under the id of its other accounts,
    /// so that id is tried too.
    static func legacyJadeWalletIds(
        xpubs: [String: String],
        walletId: String?,
        keptWalletIds: Set<String>?,
        derive: ([String: String], HwWalletVendor) -> String? = { try? HwWalletId.derive(xpubs: $0, vendor: $1) }
    ) -> [String] {
        var withoutTaproot = xpubs
        withoutTaproot[AddressScriptType.taproot.stringValue] = nil
        var ids: [String] = []
        for accounts in [xpubs, withoutTaproot] where !accounts.isEmpty {
            if let id = derive(accounts, .blockstream), !id.isEmpty, id != walletId, keptWalletIds?.contains(id) ?? true, !ids.contains(id) {
                ids.append(id)
            }
        }
        return ids
    }

    /// The id a Jade of `xpubs` is added under today, from its native segwit account alone; nil for
    /// other vendors or without that account. Kept data is stored under it so either way of adding
    /// finds it.
    static func jadeFundingWalletId(
        xpubs: [String: String],
        vendor: HwWalletVendor,
        derive: ([String: String], HwWalletVendor) -> String? = { try? HwWalletId.derive(xpubs: $0, vendor: $1) }
    ) -> String? {
        guard vendor == .blockstream, let funding = xpubs[fundingKey], let id = derive([fundingKey: funding], vendor), !id.isEmpty else { return nil }
        return id
    }

    private static var fundingKey: String {
        hwFundingDefaultAddressType.stringValue
    }

    /// The stored list after `known` supersedes what it replaces.
    static func merged(
        _ devices: [HwKnownDevice],
        with known: HwKnownDevice,
        refreshed: HwKnownDevice?
    ) -> [HwKnownDevice] {
        devices.filter { !isReplaced($0, by: known, refreshed: refreshed) } + [known]
    }

    /// Whether a stored entry gives way to the one just read. That covers the identity it holds and
    /// the entry this connect refreshed, since reading a previously rejected address type changes
    /// the wallet key and matching on the new key alone would leave the old entry behind as a
    /// duplicate. Wallets of a seed the device no longer carries go too: nothing would ever
    /// supersede them by key material. An unknown device id proves nothing, so those are left alone,
    /// and so is every entry of another vendor, even one holding the same seed.
    private static func isReplaced(
        _ entry: HwKnownDevice,
        by known: HwKnownDevice,
        refreshed: HwKnownDevice?
    ) -> Bool {
        guard entry.vendor == known.vendor, entry.id == known.id else { return false }
        if entry.walletKey == known.walletKey {
            return true
        }
        if let refreshed, entry.walletKey == refreshed.walletKey {
            return true
        }
        guard let knownHardwareId = known.hardwareId, let entryHardwareId = entry.hardwareId else { return false }
        return entryHardwareId != knownHardwareId
    }
}
