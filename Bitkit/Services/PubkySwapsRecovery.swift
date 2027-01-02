import BitkitCore
import Foundation

/// Recovers the swaps a wallet restored from its seed left in flight. A provider that didn't list all of its swaps is
/// asked again, while the swaps the others listed go on.
@MainActor
final class PubkySwapsRecovery {
    /// Asks `providers` for this wallet's swaps, and claims the ones it rebuilds to `payoutAddress` of this recovery.
    typealias Restore = (_ providers: [String], _ recovery: PubkySwapsRecovery) async throws -> PubkySwapRestoreReport

    /// The most providers bitkit-core asks in one restore; it reports the others incomplete.
    static let maxProvidersPerRestore = 30
    /// How often one run asks the providers not read in full. A contact that is no provider never lists anything, so it
    /// can't ask until all did.
    static let scans = 3
    private static let scanInterval: Duration = .seconds(60)
    private static let railWaits = 20
    private static let railInterval: Duration = .seconds(15)

    private let restore: Restore
    private let pause: (Duration) async -> Void
    private var readInFull: Set<String> = []
    private var recovered: Set<String> = []
    private var reservedAddress: String?

    /// Whether every provider listed all of its swaps, those among the saved contacts included.
    private(set) var isComplete = false

    init(
        restore: @escaping Restore = { try await PubkySwapsRouteService.restoreSwaps(providers: $0, payoutAddress: $1.payoutAddress) },
        pause: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.restore = restore
        self.pause = pause
    }

    /// One Savings address for the whole recovery, so asking again reveals no unused ones.
    func payoutAddress() async throws -> String {
        if let reservedAddress {
            return reservedAddress
        }
        let address = try await ReceiveAddressReservationStore.shared.nextSavingsAddress()
        reservedAddress = address
        return address
    }

    /// Hands each swap to `found` once, as soon as its provider listed it. `candidates` is read at each scan, as contacts
    /// that weren't loaded in time may be by the next. Those that load during the last one still get a scan, and before they
    /// have loaded the recovery isn't complete.
    func run(
        candidates: () -> [String],
        haveContactsLoaded: () -> Bool,
        isCurrent: () -> Bool,
        found: (_ restored: [String], _ known: [String]) -> Void
    ) async {
        var scans = 0
        var waits = 0
        var hadContacts = false
        while !isComplete, scans < Self.scans || (!hadContacts && haveContactsLoaded()) {
            do {
                hadContacts = haveContactsLoaded()
                let isEachReadInFull = try await scan(candidates(), isCurrent: isCurrent, found: found)
                isComplete = isEachReadInFull && hadContacts
                scans += 1
                if !isComplete, scans < Self.scans {
                    await pause(Self.scanInterval)
                }
            } catch is ChannelFreeRailUnavailable where waits < Self.railWaits {
                // Spark starts after the node and lists its sends only once synced; a swap paid over it needs them.
                waits += 1
                await pause(Self.railInterval)
            } catch {
                Logger.warn("Failed to restore Pubky Swaps routes: \(error)", context: "PubkySwapsRecovery")
                return
            }
            guard isCurrent() else { return }
        }
    }

    /// Whether each of `candidates` has now listed all of its swaps.
    private func scan(
        _ candidates: [String], isCurrent: () -> Bool, found: (_ restored: [String], _ known: [String]) -> Void
    ) async throws -> Bool {
        let remaining = candidates.filter { !readInFull.contains(Self.key($0)) }
        var isEachReadInFull = true
        for start in stride(from: 0, to: remaining.count, by: Self.maxProvidersPerRestore) {
            let asked = remaining[start ..< min(start + Self.maxProvidersPerRestore, remaining.count)]
            let report = try await restore(Array(asked), self)
            guard isCurrent() else { return false }
            let incomplete = Set(report.incompleteProviders.map(Self.key))
            readInFull.formUnion(asked.map(Self.key).filter { !incomplete.contains($0) })
            isEachReadInFull = isEachReadInFull && incomplete.isEmpty
            let restored = report.restored.filter { recovered.insert($0).inserted }
            let known = report.known.filter { recovered.insert($0).inserted }
            Logger.info("Restored \(restored.count) Pubky Swaps routes, \(known.count) known", context: "PubkySwapsRecovery")
            found(restored, known)
        }
        return isEachReadInFull
    }

    private static func key(_ provider: String) -> String {
        PubkyPublicKeyFormat.normalized(provider) ?? provider
    }
}
