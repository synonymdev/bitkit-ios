import BitkitCore
import Foundation

/// The paired Jade entries and the pending wallet names, as `JadeManager` reads and writes them.
protocol JadeKnownDeviceStoring {
    /// Paired Jade entries, most recently connected first.
    func loadAll() -> [HwKnownDevice]
    /// Replaces the Jade entries, leaving every other vendor's alone. See `HwKnownDeviceStorage.saveAll`
    /// for `pendingName`.
    func saveAll(_ devices: [HwKnownDevice], pendingName: PendingHwWalletName?)
    func loadPendingNames() -> [String: String]
    func setPendingName(walletId: String, name: String?)
    /// Ids still carrying a wallet's name or tags with no entry left: a removed or restored wallet.
    func keptWalletIds() -> Set<String>
    /// Ids that tag rows and payment contacts are kept under, read on the Core queue.
    /// Nil when the read failed.
    func taggedWalletIds() async -> Set<String>?
    /// Moves the tags and payment contacts kept under `fromWalletId` onto `toWalletId`.
    func moveKeptTags(fromWalletId: String, toWalletId: String) async
    /// Ids that Paykit payments are kept under.
    func paymentWalletIds() async -> Set<String>
    /// Moves the Paykit payments of `fromWalletId` onto `toWalletId`.
    func movePayments(fromWalletId: String, toWalletId: String) async
    /// Wallets removed without keeping their data; see `HwKnownDeviceStorage.droppedJadeWalletIds`.
    func droppedWalletIds() -> Set<String>
    func markDataDropped(walletId: String)
    /// Forgets the mark of `walletId` once its wired connect dropped what was kept under its older ids.
    func clearDataDropped(walletId: String)
    /// Deletes the tags and payment contacts kept under `walletId`, returning whether that succeeded.
    func deleteKeptTags(walletId: String) async -> Bool
}

extension JadeKnownDeviceStoring {
    func keptWalletIds() -> Set<String> {
        Set(loadPendingNames().keys)
    }

    func taggedWalletIds() async -> Set<String>? {
        []
    }

    func moveKeptTags(fromWalletId _: String, toWalletId _: String) async {}

    func paymentWalletIds() async -> Set<String> {
        []
    }

    func movePayments(fromWalletId _: String, toWalletId _: String) async {}

    func droppedWalletIds() -> Set<String> {
        []
    }

    func markDataDropped(walletId _: String) {}

    func clearDataDropped(walletId _: String) {}

    func deleteKeptTags(walletId _: String) async -> Bool {
        true
    }
}

/// The Jade slice of `HwKnownDeviceStorage`.
struct JadeKnownDeviceStore: JadeKnownDeviceStoring {
    func loadAll() -> [HwKnownDevice] {
        HwKnownDeviceStorage.loadAll(vendor: .blockstream)
    }

    func saveAll(_ devices: [HwKnownDevice], pendingName: PendingHwWalletName?) {
        HwKnownDeviceStorage.saveAll(devices, vendor: .blockstream, pendingName: pendingName)
    }

    func loadPendingNames() -> [String: String] {
        HwKnownDeviceStorage.loadPendingNames()
    }

    func setPendingName(walletId: String, name: String?) {
        HwKnownDeviceStorage.setPendingName(walletId: walletId, name: name)
    }

    func keptWalletIds() -> Set<String> {
        let tagged = ((try? BitkitCore.getAllPreActivityMetadata()) ?? []).map(\.walletId).filter { !$0.isEmpty }
        return Set(loadPendingNames().keys).union(tagged).union(CoreService.shared.activity.keptContactWalletIds)
    }

    func taggedWalletIds() async -> Set<String>? {
        guard let rows = try? await CoreService.shared.activity.getAllPreActivityMetadata(),
              let contacts = try? await CoreService.shared.activity.hardwareContacts()
        else { return nil }
        let assigned = contacts.keys.compactMap { key in key.lastIndex(of: ":").map { String(key[..<$0]) } }
        return Set(rows.map(\.walletId).filter { !$0.isEmpty }).union(assigned)
    }

    func moveKeptTags(fromWalletId: String, toWalletId: String) async {
        do {
            try await CoreService.shared.activity.moveHardwareContacts(fromWalletId: fromWalletId, toWalletId: toWalletId)
            try await CoreService.shared.activity.movePreActivityMetadata(fromWalletId: fromWalletId, toWalletId: toWalletId)
        } catch {
            Logger.error("Failed to move kept tags to the Jade's wallet id: \(error)", context: "JadeKnownDeviceStore")
        }
    }

    func paymentWalletIds() async -> Set<String> {
        (try? PaykitMethodJournal.live.hardwareWalletIds()) ?? []
    }

    func movePayments(fromWalletId: String, toWalletId: String) async {
        do {
            try PaykitMethodJournal.live.moveHardwarePayments(fromWalletId: fromWalletId, toWalletId: toWalletId)
        } catch {
            Logger.error("Failed to move Paykit payments to the Jade's wallet id: \(error)", context: "JadeKnownDeviceStore")
        }
    }

    func droppedWalletIds() -> Set<String> {
        HwKnownDeviceStorage.droppedJadeWalletIds()
    }

    func markDataDropped(walletId: String) {
        HwKnownDeviceStorage.markJadeWalletDataDropped(walletId: walletId)
    }

    func clearDataDropped(walletId: String) {
        HwKnownDeviceStorage.clearJadeWalletDataDropped(walletId: walletId)
    }

    func deleteKeptTags(walletId: String) async -> Bool {
        do {
            try await CoreService.shared.activity.replaceHardwareContacts(ofWallet: walletId, with: [:])
            _ = try await CoreService.shared.activity.deleteByWalletId(walletId)
            return true
        } catch {
            Logger.error("Failed to drop tags kept under a Jade's older wallet id: \(error)", context: "JadeKnownDeviceStore")
            return false
        }
    }
}
