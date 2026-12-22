import Combine
import Foundation

/// One wallet identity a paired hardware wallet holds. A Trezor with passphrase protection carries
/// its standard wallet plus one entry per passphrase (hidden) wallet, so `id` (the transport-level
/// device id) is shared by several entries and no longer identifies one on its own.
struct HwKnownDevice: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let path: String
    let transportType: String
    var label: String?
    var model: String?
    var lastConnectedAt: Date
    /// Account-level extended public keys keyed by `AddressScriptType.stringValue`.
    /// Persisted so watch-only balances/activity stay available while disconnected.
    var xpubs: [String: String]
    /// User-set name applied while managing the wallet in Bitkit; nil until renamed. Takes priority
    /// over the device's own `label`/`model` when resolving the display name.
    var customLabel: String?
    /// bitkit-core wallet id of this identity. Absent on entries stored before hidden wallets
    /// existed, where `resolvedWalletId` derives it from `xpubs` instead.
    var walletId: String?
    /// Whether this entry is a passphrase (hidden) wallet. Nothing else in the record can tell one
    /// apart from the standard wallet: the xpubs are opaque and the selected mode only lives in
    /// memory, so reconnects would silently fall back to the standard wallet without this. The
    /// passphrase itself is never persisted.
    var passphraseProtected: Bool
    /// The Trezor's own device id, which it regenerates when wiped. Entries of the same transport
    /// reporting a different one belong to a seed the device can no longer sign for.
    var trezorDeviceId: String?
    /// The maker of the device. Entries stored before other vendors existed carry none: they are
    /// Trezor ones, unless their ids sit in the Jade namespace.
    let vendor: HwWalletVendor
    /// The Jade's own device id (its efuse MAC), which outlives a change of Bluetooth identifier.
    var jadeDeviceId: String?
    /// Root fingerprint read from the device's QR export. A QR wallet never connects, so composing its
    /// PSBTs takes the key origins from here instead of asking the device.
    var masterFingerprint: String?
    /// The stored vendor of an entry a newer build wrote for a vendor this one does not know. Such an
    /// entry belongs to no vendor's slice and is written back with its vendor unchanged, so rolling
    /// back never drops a wallet paired on the newer build.
    private(set) var unknownVendor: String?

    init(
        id: String,
        name: String,
        path: String,
        transportType: String,
        label: String? = nil,
        model: String? = nil,
        lastConnectedAt: Date,
        xpubs: [String: String] = [:],
        customLabel: String? = nil,
        walletId: String? = nil,
        passphraseProtected: Bool = false,
        trezorDeviceId: String? = nil,
        vendor: HwWalletVendor = .trezor,
        jadeDeviceId: String? = nil,
        masterFingerprint: String? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.transportType = transportType
        self.label = label
        self.model = model
        self.lastConnectedAt = lastConnectedAt
        self.xpubs = xpubs
        self.customLabel = customLabel
        self.walletId = walletId
        self.passphraseProtected = passphraseProtected
        self.trezorDeviceId = trezorDeviceId
        self.vendor = vendor
        self.jadeDeviceId = jadeDeviceId
        self.masterFingerprint = masterFingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case path
        case transportType
        case label
        case model
        case lastConnectedAt
        case xpubs
        case customLabel
        case walletId
        case passphraseProtected
        case trezorDeviceId
        case vendor
        case jadeDeviceId
        case masterFingerprint
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        path = try container.decode(String.self, forKey: .path)
        transportType = try container.decode(String.self, forKey: .transportType)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        lastConnectedAt = try container.decode(Date.self, forKey: .lastConnectedAt)
        xpubs = try container.decodeIfPresent([String: String].self, forKey: .xpubs) ?? [:]
        customLabel = try container.decodeIfPresent(String.self, forKey: .customLabel)
        walletId = try container.decodeIfPresent(String.self, forKey: .walletId)
        passphraseProtected = try container.decodeIfPresent(Bool.self, forKey: .passphraseProtected) ?? false
        trezorDeviceId = try container.decodeIfPresent(String.self, forKey: .trezorDeviceId)
        jadeDeviceId = try container.decodeIfPresent(String.self, forKey: .jadeDeviceId)
        masterFingerprint = try container.decodeIfPresent(String.self, forKey: .masterFingerprint)

        // Decoded as a string, not as the enum: an unknown value would otherwise fail the whole
        // device list, and the next write would then drop every paired wallet.
        let storedVendor = try? container.decodeIfPresent(String.self, forKey: .vendor)
        vendor = storedVendor.flatMap(HwWalletVendor.init(rawValue:)) ?? Self.inferredVendor(id: id, walletId: walletId)
        unknownVendor = storedVendor.flatMap { HwWalletVendor(rawValue: $0) == nil ? $0 : nil }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(path, forKey: .path)
        try container.encode(transportType, forKey: .transportType)
        try container.encodeIfPresent(label, forKey: .label)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encode(lastConnectedAt, forKey: .lastConnectedAt)
        try container.encode(xpubs, forKey: .xpubs)
        try container.encodeIfPresent(customLabel, forKey: .customLabel)
        try container.encodeIfPresent(walletId, forKey: .walletId)
        try container.encode(passphraseProtected, forKey: .passphraseProtected)
        try container.encodeIfPresent(trezorDeviceId, forKey: .trezorDeviceId)
        try container.encode(unknownVendor ?? vendor.rawValue, forKey: .vendor)
        try container.encodeIfPresent(jadeDeviceId, forKey: .jadeDeviceId)
        try container.encodeIfPresent(masterFingerprint, forKey: .masterFingerprint)
    }

    private static func inferredVendor(id: String, walletId: String?) -> HwWalletVendor {
        let jadeNamespace = "\(HwWalletVendor.blockstream.deviceType):"
        return id.hasPrefix(jadeNamespace) || walletId?.hasPrefix(jadeNamespace) == true ? .blockstream : .trezor
    }
}

extension HwKnownDevice {
    /// Transport of a wallet added by scanning the device's QR code; it signs by QR codes too.
    static let qrTransport = "qr"

    /// Whether this entry was added by QR code and has no link to connect over.
    var isQr: Bool {
        transportType == Self.qrTransport
    }

    /// Whether this entry holds the same key as `xpubs` for an address type both of them carry.
    func sharesAccount(with xpubs: [String: String]) -> Bool {
        xpubs.contains { self.xpubs[$0.key] == $0.value }
    }

    /// Identity of the key material this entry holds: entries sharing it are the same wallet, on
    /// this device or on another transport. An entry read before any xpub was captured has no key
    /// material to compare, so it falls back to its transport id.
    var walletKey: String {
        HwKnownDevice.walletKey(for: xpubs, fallback: id)
    }

    static func walletKey(for xpubs: [String: String], fallback: String) -> String {
        xpubs.isEmpty ? fallback : xpubs.values.sorted().joined(separator: "\u{1f}")
    }

    /// Wallet id of this identity: the stored one, or derived from the xpubs in the vendor's namespace
    /// for entries written before it was persisted. The derivation is unchanged, so those keep the id
    /// they always had.
    var resolvedWalletId: String? {
        if let walletId, !walletId.isEmpty {
            return walletId
        }
        return try? HwWalletId.derive(xpubs: xpubs, vendor: vendor)
    }

    /// Stable key for lists and diffing, since `id` is shared by every identity of one device.
    var entryId: String {
        "\(id)\u{1f}\(walletKey)"
    }

    /// The vendor's own stable device id, when the device reported one.
    var hardwareId: String? {
        switch vendor {
        case .trezor: trezorDeviceId
        case .blockstream: jadeDeviceId
        }
    }

    /// Whether this entry is part of `vendor`'s slice of the store.
    func belongs(to vendor: HwWalletVendor) -> Bool {
        unknownVendor == nil && self.vendor == vendor
    }

    /// This entry as last reached over `path` at `date`, keeping everything else it holds.
    func refreshed(path: String, at date: Date) -> HwKnownDevice {
        var refreshed = HwKnownDevice(
            id: id,
            name: name,
            path: path,
            transportType: transportType,
            label: label,
            model: model,
            lastConnectedAt: date,
            xpubs: xpubs,
            customLabel: customLabel,
            walletId: walletId,
            passphraseProtected: passphraseProtected,
            trezorDeviceId: trezorDeviceId,
            vendor: vendor,
            jadeDeviceId: jadeDeviceId,
            masterFingerprint: masterFingerprint
        )
        refreshed.unknownVendor = unknownVendor
        return refreshed
    }
}

/// A pending-name change to apply together with a device-list write; a nil `name` drops the entry.
struct PendingHwWalletName: Equatable {
    let walletId: String
    let name: String?
}

/// A hardware wallet name with the time it was set, in milliseconds, as the backup's `hwWalletRenames` carries it.
struct HwWalletRename: Codable, Equatable {
    let name: String
    let updatedAt: Int64
}

/// Persists paired hardware wallet entries of every vendor in UserDefaults. Each vendor's manager
/// reads and writes only its own slice; the wallet names and their backup span every vendor.
/// THP credentials remain in Keychain via TrezorCredentialStorage.
enum HwKnownDeviceStorage {
    /// Fires when the set of hardware wallet names, or of Jade wallets whose data was dropped, changes, so the
    /// metadata backup can be marked stale. Every connect rewrites the device list to refresh `lastConnectedAt`, and
    /// reconnect traffic must not re-upload the whole envelope, so this only fires on a real change.
    static let namesChangedPublisher = namesChangedSubject.eraseToAnyPublisher()

    // Named before other vendors existed; renaming them would unpair every stored wallet.
    private static let key = "trezor.knownDevices"
    private static let pendingNamesKey = "trezor.pendingWalletNames"
    private static let droppedJadeWalletIdsKey = "jade.droppedWalletIds"
    private static let pairedDroppedJadeWalletIdsKey = "jade.pairedDroppedWalletIds"
    private static let nameEditsKey = "hw.walletNameEdits"
    private static let namesChangedSubject = PassthroughSubject<Void, Never>()
    private static let renamesAppliedSubject = PassthroughSubject<Void, Never>()
    /// Fires after `applyRenames` named a paired wallet, so the vendor managers take the name into the entries they hold.
    static let renamesAppliedPublisher = renamesAppliedSubject.eraseToAnyPublisher()

    /// Load the known devices of `vendor`, or of every vendor when nil, most recently connected first.
    /// Entries of a vendor this build does not know are never returned.
    static func loadAll(vendor: HwWalletVendor? = nil) -> [HwKnownDevice] {
        storedDevices()
            .filter { $0.unknownVendor == nil && (vendor == nil || $0.vendor == vendor) }
            .sorted { $0.lastConnectedAt > $1.lastConnectedAt }
    }

    /// Save or update one wallet identity within its vendor's slice. Scoped to the identity rather
    /// than to the transport it was reached over, so a passphrase wallet is stored next to the
    /// device's standard wallet instead of replacing it.
    static func save(_ device: HwKnownDevice) {
        var devices = loadAll(vendor: device.vendor)
        devices.removeAll { $0.id == device.id && $0.walletKey == device.walletKey }
        devices.insert(device, at: 0)
        saveAll(devices, vendor: device.vendor)
    }

    /// Replace `vendor`'s slice with `devices` as-is, keeping every other vendor's entries. Used for
    /// bulk updates (e.g. renaming every entry of a device shared across transports) without
    /// per-device reordering.
    ///
    /// - Parameter vendor: the slice being replaced. Required, so a vendor's manager can never write
    /// away the entries of another vendor.
    /// - Parameter pendingName: a pending-name change to apply in the same call, or nil to leave the
    /// pending names alone. It is written *first*: crashing between the two writes then leaves a name
    /// recorded for a wallet that is still paired, which the next pairing masks away, rather than a
    /// forgotten wallet whose name was recorded nowhere.
    static func saveAll(_ devices: [HwKnownDevice], vendor: HwWalletVendor, pendingName: PendingHwWalletName? = nil) {
        let slice = devices.filter { $0.belongs(to: vendor) }
        assert(slice.count == devices.count, "Only \(vendor) entries belong in the \(vendor) slice")
        let previousNames = backupSnapshot()
        if let pendingName {
            writePendingName(pendingName)
        }
        writeDevices(loadAll().filter { !$0.belongs(to: vendor) } + slice)
        notifyIfNamesChanged(from: previousNames)
    }

    /// Entries tracking one wallet identity.
    static func loadAll(walletId: String) -> [HwKnownDevice] {
        loadAll().filter { $0.resolvedWalletId == walletId }
    }

    /// Forget every identity of one of `vendor`'s devices, whichever wallets it holds.
    static func remove(id: String, vendor: HwWalletVendor) {
        let devices = loadAll()
        let isTarget = { (device: HwKnownDevice) in device.id == id && device.belongs(to: vendor) }
        forget(devices.filter(isTarget), keeping: devices.filter { !isTarget($0) })
    }

    /// Forget a single wallet identity, leaving the device's other wallets paired.
    static func remove(walletId: String) {
        let devices = loadAll()
        forget(
            devices.filter { $0.resolvedWalletId == walletId },
            keeping: devices.filter { $0.resolvedWalletId != walletId }
        )
    }

    /// Remove every remembered hardware wallet, whatever its vendor.
    static func removeAll() {
        let previousNames = backupSnapshot()
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: pendingNamesKey)
        UserDefaults.standard.removeObject(forKey: nameEditsKey)
        droppedMarksLock.lock()
        UserDefaults.standard.removeObject(forKey: droppedJadeWalletIdsKey)
        UserDefaults.standard.removeObject(forKey: pairedDroppedJadeWalletIdsKey)
        droppedMarksLock.unlock()
        notifyIfNamesChanged(from: previousNames)
    }

    // MARK: - Jade data the user dropped

    /// Native segwit ids of Jade wallets removed without keeping their data at least once. An older version may have kept
    /// that data under the Jade's all-accounts id, which a QR export cannot name: the next wired connect,
    /// which can, drops it instead of adopting it.
    static func droppedJadeWalletIds() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: droppedJadeWalletIdsKey) ?? [])
    }

    /// Kept until a wired connect has dropped the older data (`clearJadeWalletDataDropped`): one that failed tries
    /// again on the next.
    static func markJadeWalletDataDropped(walletId: String) {
        add(Set([walletId]), toKey: droppedJadeWalletIdsKey, notify: true)
    }

    /// Forgets the mark of `walletId` once its wired connect dropped what was kept under its older ids.
    /// Its held copy goes too, so backups stop carrying it.
    static func clearJadeWalletDataDropped(walletId: String) {
        var cleared = false
        droppedMarksLock.lock()
        for key in [droppedJadeWalletIdsKey, pairedDroppedJadeWalletIdsKey] {
            let ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
            guard ids.contains(walletId) else { continue }
            UserDefaults.standard.set(ids.subtracting([walletId]).sorted(), forKey: key)
            cleared = true
        }
        droppedMarksLock.unlock()
        if cleared {
            namesChangedSubject.send()
        }
    }

    /// Every dropped-Jade mark a backup carries: the ones applied here and the ones held for a wallet paired here.
    static func backedUpDroppedJadeWalletIds() -> Set<String> {
        droppedJadeWalletIds().union(UserDefaults.standard.stringArray(forKey: pairedDroppedJadeWalletIdsKey) ?? [])
    }

    /// Adds marks from a backup to this install's, so a restore on a fresh install honours a removal made before it.
    /// Backed up with the names: the data it drops is in the same backup. A mark for a wallet paired here, under either
    /// of its ids, is held for the next backup instead of applied: another device's removal must not drop what this
    /// pairing still holds, and must still survive this install's next upload.
    /// - Parameter notify: false when the caller uploads the merged envelope itself, as a merge of a stored copy does.
    /// - Returns: whether a mark was added.
    @discardableResult
    static func restoreDroppedJadeWalletIds(_ walletIds: [String], notify: Bool = true) -> Bool {
        let paired = Set(loadAll().flatMap { device in
            [device.resolvedWalletId, HwKnownDeviceMatching.jadeFundingWalletId(xpubs: device.xpubs, vendor: device.vendor)]
                .compactMap { $0 }
        })
        let added = Set(walletIds.filter { !$0.isEmpty })
        // A mark already applied here needs no held copy: the backup carries it either way.
        let held = add(added.intersection(paired).subtracting(droppedJadeWalletIds()), toKey: pairedDroppedJadeWalletIdsKey, notify: false)
        let applied = add(added.subtracting(paired), toKey: droppedJadeWalletIdsKey, notify: false)
        guard held || applied else { return false }
        if notify {
            namesChangedSubject.send()
        }
        return true
    }

    /// Held across each read and write of a dropped-mark list, so a mark a backup restore adds is never lost to a
    /// clear of another Jade's mark running at the same time.
    private static let droppedMarksLock = NSLock()

    @discardableResult
    private static func add(_ walletIds: Set<String>, toKey key: String, notify: Bool) -> Bool {
        droppedMarksLock.lock()
        let ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        let merged = ids.union(walletIds.filter { !$0.isEmpty })
        guard merged != ids else {
            droppedMarksLock.unlock()
            return false
        }
        UserDefaults.standard.set(merged.sorted(), forKey: key)
        droppedMarksLock.unlock()
        if notify {
            namesChangedSubject.send()
        }
        return true
    }

    /// Whether a device is known, among `vendor`'s entries or among every vendor's when nil.
    static func isKnown(id: String, vendor: HwWalletVendor? = nil) -> Bool {
        loadAll(vendor: vendor).contains { $0.id == id }
    }

    // MARK: - Hardware wallet names

    /// Names of wallets that no device entry carries: restored from a backup before the device was
    /// paired again, or kept when the wallet was removed.
    ///
    /// A wallet the device list already names is masked out rather than pruned, so pairing consumes
    /// a pending name by simply adopting it, with no second write that could be lost on its own.
    static func loadPendingNames() -> [String: String] {
        let paired = pairedNames()
        return storedPendingNames().filter { paired[$0.key] == nil }
    }

    /// Stores the name of a wallet with no device entry, or drops it when `name` is nil or blank.
    static func setPendingName(walletId: String, name: String?) {
        let previousNames = backupSnapshot()
        writePendingName(PendingHwWalletName(walletId: walletId, name: name))
        notifyIfNamesChanged(from: previousNames)
    }

    /// Every hardware wallet name this wallet knows, keyed by wallet id: the pending ones overlaid
    /// with the name of each paired wallet. A paired name wins because it is what the user currently
    /// sees. Entries without a wallet id are skipped: only a device stored before any account key
    /// was captured has none, and such an entry is filtered out of the wallet list anyway, so it can
    /// never have been named.
    static func backupSnapshot() -> [String: String] {
        storedPendingNames().merging(pairedNames()) { _, paired in paired }
    }

    /// Merges backed up names into the pending ones, so each is adopted the next time its wallet is
    /// paired. Names already held locally win: they were set on this device after the backup was
    /// written. Never clears: an envelope without names predates the field and must not drop what is
    /// stored.
    static func restoreNames(_ names: [String: String], notify: Bool = true) {
        guard !names.isEmpty else { return }
        let previousNames = backupSnapshot()
        // A wallet with an edit here takes its name from the dated renames instead: a name cleared here stays cleared.
        let edited = storedNameEdits()
        writePendingNames(names.filter { edited[$0.key] == nil }.merging(storedPendingNames()) { _, local in local })
        if notify {
            notifyIfNamesChanged(from: previousNames)
        }
    }

    // MARK: - Dated renames

    /// Dates the rename of `walletId` from `previousName` to its current name, after any edit of that wallet seen before,
    /// so another device's merge can tell the newest name. A cleared name keeps that date as an empty name, so an older
    /// name from a merge stays out. An unchanged name, such as a pairing's prefill, dates nothing and keeps the other
    /// device's newer rename able to apply; a wallet's first name here is dated earliest.
    static func recordRename(walletId: String, from previousName: String?, at date: Date = Date()) {
        let name = backupSnapshot()[walletId]
        guard !walletId.isEmpty, name != previousName else { return }
        var edits = storedNameEdits()
        let now = Int64(date.timeIntervalSince1970 * 1000)
        let after = edits[walletId].map { $0.updatedAt == .max ? .max : $0.updatedAt + 1 } ?? 0
        // A wallet's first name here, often the pairing's default, yields to any rename the other device dated.
        let updatedAt = previousName == nil && edits[walletId] == nil ? 0 : max(now, after)
        edits[walletId] = HwWalletRename(name: name ?? "", updatedAt: updatedAt)
        writeNameEdits(edits)
        // The names changed before the edit was written: the backup this marks due carries both.
        namesChangedSubject.send()
    }

    /// The dated edits of the names a backup carries: only those still naming their wallet. An edit a later change
    /// overtook (a removal, a name adopted at pairing) would otherwise bring its older name back on another device's merge.
    static func backupRenames() -> [String: HwWalletRename] {
        let names = backupSnapshot()
        return storedNameEdits().filter { names[$0.key] == $0.value.name }
    }

    /// Applies each edit newer than this device's edit of that wallet: the paired wallet takes the name, an unpaired one
    /// keeps it as pending. Edits from a merge or a restore, so a rename made on another device replaces an older one.
    /// Returns whether any name changed.
    @MainActor
    @discardableResult
    static func applyRenames(_ edits: [String: HwWalletRename], notify: Bool = true) -> Bool {
        var stored = storedNameEdits()
        let names = backupSnapshot()
        let newer = edits.filter { id, edit in
            // A name held here with no date, set before renames were dated, yields only to a dated rename.
            let floor = stored[id]?.updatedAt ?? (names[id] == nil ? -1 : 0)
            return !id.isEmpty && !edit.name.isEmpty && edit.updatedAt > floor
        }
        guard !newer.isEmpty else { return false }
        let previousNames = backupSnapshot()
        let devices = loadAll()
        let paired = Set(devices.compactMap(\.resolvedWalletId))
        var pending = storedPendingNames()
        // A paired wallet's name moves to its entry: a pending one left behind would come back once the label is cleared.
        for (id, edit) in newer {
            pending[id] = paired.contains(id) ? nil : edit.name
        }
        writePendingNames(pending)
        writeDevices(devices.map { device in
            guard let id = device.resolvedWalletId, let edit = newer[id] else { return device }
            var renamed = device
            renamed.customLabel = edit.name
            return renamed
        })
        stored.merge(newer) { _, new in new }
        writeNameEdits(stored)
        if newer.keys.contains(where: paired.contains) {
            renamesAppliedSubject.send()
        }
        let changed = backupSnapshot() != previousNames
        if notify, changed {
            namesChangedSubject.send()
        }
        return changed
    }

    private static func storedNameEdits() -> [String: HwWalletRename] {
        guard let data = UserDefaults.standard.data(forKey: nameEditsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: HwWalletRename].self, from: data)) ?? [:]
    }

    private static func writeNameEdits(_ edits: [String: HwWalletRename]) {
        guard !edits.isEmpty, let data = try? JSONEncoder().encode(edits) else {
            UserDefaults.standard.removeObject(forKey: nameEditsKey)
            return
        }
        UserDefaults.standard.set(data, forKey: nameEditsKey)
    }

    // MARK: - Storage

    /// Drop `forgotten` from the device list and with it any name kept for the wallets it held: a
    /// removal that wanted to keep a name writes it back through `saveAll(_:pendingName:)` instead.
    private static func forget(_ forgotten: [HwKnownDevice], keeping remaining: [HwKnownDevice]) {
        let previousNames = backupSnapshot()
        let remainingWalletIds = Set(remaining.compactMap(\.resolvedWalletId))
        var pending = storedPendingNames()
        for walletId in forgotten.compactMap(\.resolvedWalletId) where !remainingWalletIds.contains(walletId) {
            pending[walletId] = nil
        }
        writePendingNames(pending)
        writeDevices(remaining)
        notifyIfNamesChanged(from: previousNames)
    }

    private static func storedDevices() -> [HwKnownDevice] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([HwKnownDevice].self, from: data)) ?? []
    }

    /// Writes `devices` together with the entries of vendors this build does not know, which no
    /// read ever returns and so no caller could pass back.
    private static func writeDevices(_ devices: [HwKnownDevice]) {
        let unknownVendorEntries = storedDevices().filter { $0.unknownVendor != nil }
        let knownVendorEntries = devices.filter { $0.unknownVendor == nil }
        guard let data = try? JSONEncoder().encode(knownVendorEntries + unknownVendorEntries) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    private static func storedPendingNames() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: pendingNamesKey) as? [String: String] ?? [:]
    }

    private static func writePendingName(_ update: PendingHwWalletName) {
        guard !update.walletId.isEmpty else { return }
        var pending = storedPendingNames()
        pending[update.walletId] = update.name.flatMap { $0.isEmpty ? nil : $0 }
        writePendingNames(pending)
    }

    private static func writePendingNames(_ names: [String: String]) {
        if names.isEmpty {
            UserDefaults.standard.removeObject(forKey: pendingNamesKey)
        } else {
            UserDefaults.standard.set(names, forKey: pendingNamesKey)
        }
    }

    private static func pairedNames() -> [String: String] {
        var names: [String: String] = [:]
        for device in loadAll() {
            guard let walletId = device.resolvedWalletId, !walletId.isEmpty, let label = device.customLabel, !label.isEmpty else { continue }
            names[walletId] = label
        }
        return names
    }

    private static func notifyIfNamesChanged(from previousNames: [String: String]) {
        guard backupSnapshot() != previousNames else { return }
        namesChangedSubject.send()
    }
}
