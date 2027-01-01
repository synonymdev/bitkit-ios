import BitkitCore
import Foundation
import VssRustClientFfi

/// What ldk-node of an earlier version may have left behind, for support. It is never shown and counts nowhere.
struct NodeRemovalRecord: Codable, Equatable {
    /// The Spending that version saved as one number for its node and Spark, and what Spark said first after it.
    struct SavedSpending: Codable, Equatable {
        let totalSats: UInt64
        let foundAt: Date
        /// Spark's part of the total. Only test builds between the two versions saved it.
        var savedSparkSats: UInt64?
        var sparkSats: UInt64?
        var sparkReadAt: Date?
        var sparkReading: SparkReading?

        /// Exact when Spark's part was saved. Else too low after a payment came in on Spark meanwhile, too high after
        /// Spark was spent, or the node's money claimed, on another phone. None from a reading during a force transfer,
        /// whose money is missing in it.
        var estimatedNodeSats: UInt64? {
            (savedSparkSats ?? (sparkReading == .balance ? sparkSats : nil)).map { totalSats > $0 ? totalSats - $0 : 0 }
        }
    }

    enum SparkReading: String, Codable {
        case balance
        /// A force transfer ran: the balance is what it leaves in Spending.
        case duringExit
        /// This build has no Spark, so nothing was read.
        case unsupported
    }

    struct Channels: Codable, Equatable {
        /// The channel entries in the node's backup.
        let entries: Int
        /// Those of them the app has no record of a close for.
        let open: Int
        /// The open ones that no Blocktank order paid for.
        let notBlocktank: Int
        /// The open ones whose name does not tell their funding.
        let unknownOrigin: Int
    }

    var spending: SavedSpending?
    /// Set at the first look. A number that shows later is one of this version.
    var didLookForSpending: Bool?
    var channels: Channels?
    /// Paid by their last stored state or by an open transfer, with no channel known for them.
    var paidOrdersWithoutChannel: [String]?

    var supportText: String {
        var lines: [String] = []
        if let spending {
            lines.append("Spending saved by the version with a node: \(spending.totalSats) sats, found \(Self.text(spending.foundAt))")
            if let savedSparkSats = spending.savedSparkSats {
                lines.append("Spark's part of it, as saved: \(savedSparkSats) sats")
            }
            if let sparkSats = spending.sparkSats {
                let exit = spending.sparkReading == .duringExit ? ", during a force transfer" : ""
                lines.append("First balance of Spark: \(sparkSats) sats, read \(spending.sparkReadAt.map(Self.text) ?? "-")\(exit)")
            } else {
                lines.append("First balance of Spark: \(spending.sparkReading == .unsupported ? "Spark is not supported" : "not read")")
            }
            if let estimate = spending.estimatedNodeSats {
                lines.append("Estimate of the node's part: \(estimate) sats (above 1000: \(estimate > 1000 ? "yes" : "no"))")
            }
        } else {
            lines.append("Spending saved by the version with a node: none")
        }
        if let channels {
            lines.append("Channels at the node's last run: \(channels.open) open of \(channels.entries) stored")
            lines.append("Open, not from Blocktank: \(channels.notBlocktank), origin unknown: \(channels.unknownOrigin)")
        } else {
            lines.append("Channels at the node's last run: not read")
        }
        if let orders = paidOrdersWithoutChannel {
            lines.append("Paid orders without a channel, state as last stored: \(orders.count) \(orders.joined(separator: ", "))")
        } else {
            lines.append("Paid orders without a channel: not read")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func text(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

/// Writes the `NodeRemovalRecord`. Each part is written once and stays until the wallet is wiped. The backup of the node
/// is only listed, never changed.
final class NodeRemovalRecorder: @unchecked Sendable {
    static let shared = NodeRemovalRecorder()

    struct Sources {
        var channelEntryNames: () async throws -> [String] = {
            try await VssBackupClient.shared.listAllKeysTaggedLdk().compactMap { namespace, entry in
                guard case .monitors = namespace else { return nil }
                return entry.key
            }
        }

        var closedChannels: () async throws -> [ClosedChannelDetails] = { try await CoreService.shared.activity.closedChannels() }
        var orders: () async throws -> [IBtOrder] = { try await CoreService.shared.blocktank.orders() }
        var cjitEntries: () async throws -> [IcJitEntry] = { try await CoreService.shared.blocktank.cjitEntries() }
    }

    private static let key = "nodeRemovalRecord"
    /// Guards the stored record and `wipes`, which every instance shares.
    private static let lock = NSLock()
    private nonisolated(unsafe) static var wipes = 0

    private let defaults: UserDefaults
    private let sources: Sources
    private let now: () -> Date

    init(defaults: UserDefaults = .standard, sources: Sources = Sources(), now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.sources = sources
        self.now = now
    }

    var record: NodeRemovalRecord? {
        Self.lock.withLock { stored() }
    }

    func clear() {
        Self.lock.withLock {
            Self.wipes += 1
            defaults.removeObject(forKey: Self.key)
        }
    }

    /// Called before the number of the earlier version is replaced for the first time, with Spark's part if it was saved.
    /// Nothing is kept of a wallet that this version made or restored: it starts at 0.
    func keepSavedTotal(_ sats: UInt64, savedSparkSats: UInt64? = nil) {
        write { [now] in
            guard $0.spending == nil, $0.didLookForSpending != true else { return }
            $0.didLookForSpending = true
            guard sats > 0 || savedSparkSats != nil else { return }
            $0.spending = .init(totalSats: sats, foundAt: now(), savedSparkSats: savedSparkSats)
        }
    }

    /// Only the first answer after the saved total counts, also when it comes at a later start.
    func sparkAnswered(sats: UInt64, isExiting: Bool = false) {
        write { [now] in
            guard $0.spending != nil, $0.spending?.sparkSats == nil else { return }
            $0.spending?.sparkSats = sats
            $0.spending?.sparkReadAt = now()
            $0.spending?.sparkReading = isExiting ? .duringExit : .balance
        }
    }

    /// A later build with Spark still writes its first answer.
    func sparkIsUnsupported() {
        write {
            guard $0.spending != nil, $0.spending?.sparkReading == nil else { return }
            $0.spending?.sparkReading = .unsupported
        }
    }

    /// Called before `openTransfers` are settled. The backup of another phone with an earlier version can bring transfers and
    /// orders at any time, so each call adds what is new.
    func recordOrders(openTransfers: [Transfer]) async throws {
        let transferred = openTransfers.filter { $0.channelId == nil }.compactMap(\.lspOrderId)
        let wipes = Self.lock.withLock { Self.wipes }
        let orders = try await sources.orders()
        let withChannel = Set(orders.filter { $0.channel != nil }.map(\.id))
        let paid = orders.filter { $0.state2 == .paid }.map(\.id)
        let withoutChannel = (paid + transferred).filter { !withChannel.contains($0) }
        write(unlessWipedSince: wipes) {
            var seen = Set<String>()
            $0.paidOrdersWithoutChannel = (($0.paidOrdersWithoutChannel ?? []) + withoutChannel).filter { seen.insert($0).inserted }
        }
    }

    /// Reads the channels from the node's backup. While the backup server does not answer, the next start asks again.
    func readWhatIsMissing() async {
        guard record?.channels == nil else { return }
        let wipes = Self.lock.withLock { Self.wipes }
        do {
            let names = try await sources.channelEntryNames()
            let closed = try await sources.closedChannels()
            let orderFundings = try await sources.orders().compactMap { $0.channel?.fundingTx.id }
            let cjitFundings = try await sources.cjitEntries().compactMap { $0.channel?.fundingTx.id }
            let channels = Self.channels(names: names, closed: closed, blocktankFundingTxids: orderFundings + cjitFundings)
            write(unlessWipedSince: wipes) {
                guard $0.channels == nil else { return }
                $0.channels = channels
            }
        } catch {
            Logger.warn("Failed to record the node's channels: \(error)", context: "NodeRemovalRecorder")
        }
    }

    static func channels(names: [String], closed: [ClosedChannelDetails], blocktankFundingTxids: [String]) -> NodeRemovalRecord.Channels {
        let closedFundings = Set(closed.map { Funding(txid: $0.fundingTxoTxid.lowercased(), index: $0.fundingTxoIndex) })
        let blocktank = Set(blocktankFundingTxids.map { $0.lowercased() })
        let open = names.map(funding).filter { $0.map { !closedFundings.contains($0) } ?? true }
        return .init(
            entries: names.count,
            open: open.count,
            notBlocktank: open.compactMap { $0 }.filter { !blocktank.contains($0.txid) }.count,
            unknownOrigin: open.filter { $0 == nil }.count
        )
    }

    private struct Funding: Hashable {
        let txid: String
        let index: UInt32
    }

    /// The funding output in the name of a channel's entry, `<txid>_<output index>`. Nil for any other name, such as that
    /// of a channel opened with LDK's second format.
    private static func funding(name: String) -> Funding? {
        let parts = name.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 64, parts[0].allSatisfy(\.isHexDigit), let index = UInt32(parts[1]) else { return nil }
        return Funding(txid: parts[0].lowercased(), index: index)
    }

    private func write(unlessWipedSince wipes: Int? = nil, _ change: (inout NodeRemovalRecord) -> Void) {
        Self.lock.withLock {
            // What was read for a wallet that is gone never gets into the record of the next
            guard wipes == nil || wipes == Self.wipes else { return }
            let old = stored()
            var record = old ?? NodeRemovalRecord()
            change(&record)
            guard record != old, let data = try? JSONEncoder().encode(record) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    private func stored() -> NodeRemovalRecord? {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(NodeRemovalRecord.self, from: $0) }
    }
}
