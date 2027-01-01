import Foundation

/// What the app shows of its money: Savings from the on-chain wallet, Spending from Spark, and what is on its way between
/// the two. Money ldk-node held or was moving counts nowhere.
class BalanceManager {
    private let onchainReader: any OnchainReader
    private let transferService: TransferService

    private let defaults: UserDefaults
    private static let savedInTransferKey = "inTransferToSavings"
    /// Written by test builds that ran the node beside the on-chain wallet. Nothing reads it.
    private static let savedNodeSpendingKey = "nodeSpending"
    private static let savedSparkSpendingKey = "sparkSpending"

    init(onchainReader: (any OnchainReader)? = nil, transferService: TransferService, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.onchainReader = onchainReader ?? OnchainWallets.reading
        self.transferService = transferService
    }

    /// What the Spark exits still bring to Savings, as they said it last. After a launch it shows until the running exit
    /// was read.
    struct InTransferToSavings: Codable, Equatable {
        struct Exit: Codable, Equatable {
            let transferId: String
            let sats: UInt64
        }

        var exits: [Exit] = []
    }

    /// Spending and In Transfer to Spending. Saved as Spark answered last, and shown until it answers in this launch.
    struct SpendingShare: Codable, Equatable {
        let sats: UInt64
        let toSpendingSats: UInt64
    }

    /// Nil until Spark answered once since the wallet was made, restored or updated.
    static func savedSparkSpending(defaults: UserDefaults = .standard) -> SpendingShare? {
        defaults.data(forKey: savedSparkSpendingKey).flatMap { try? JSONDecoder().decode(SpendingShare.self, from: $0) }
    }

    static func saveSparkSpending(_ share: SpendingShare, defaults: UserDefaults = .standard) {
        guard savedSparkSpending(defaults: defaults) != share, let data = try? JSONEncoder().encode(share) else { return }
        defaults.set(data, forKey: savedSparkSpendingKey)
    }

    /// Another wallet's transfers say nothing about this one.
    static func clearInTransfer(defaults: UserDefaults = .standard) {
        for key in [savedInTransferKey, savedNodeSpendingKey, savedSparkSpendingKey, "balanceInTransferToSavings", "balanceInTransferToSpending"] {
            defaults.removeObject(forKey: key)
        }
    }

    private var savedExits: [InTransferToSavings.Exit] {
        defaults.data(forKey: Self.savedInTransferKey)
            .flatMap { try? JSONDecoder().decode(InTransferToSavings.self, from: $0) }?.exits ?? []
    }

    /// The balance of the on-chain wallet. Nil when it cannot be read.
    func savings() async -> OnchainBalance? {
        await onchainReader.balance()
    }

    /// In Transfer to Savings: the Spark exits that have not ended. No other transfer counts, whatever its row says.
    /// - Parameter exitInTransfer: the running exit's transfer and what it still brings to Savings, counted in place of that
    ///   transfer's fixed amount. Nil until the exit was read.
    func inTransferToSavings(exitInTransfer: (transferId: String, sats: UInt64)? = nil) -> UInt64 {
        let saved = savedExits
        guard let activeTransfers = try? transferService.getActiveTransfers() else {
            return saved.reduce(0) { $0 + $1.sats }
        }
        let exits = activeTransfers.filter { $0.type == .sparkExit }.map { transfer in
            let isRunning = exitInTransfer?.transferId == transfer.id
            return InTransferToSavings.Exit(
                transferId: transfer.id,
                sats: isRunning
                    ? Self.sparkExitInTransferSats(transfer, exitInTransfer: exitInTransfer)
                    : saved.first { $0.transferId == transfer.id }?.sats ?? transfer.amountSats
            )
        }
        if exits != saved, let data = try? JSONEncoder().encode(InTransferToSavings(exits: exits)) {
            defaults.set(data, forKey: Self.savedInTransferKey)
        }
        return exits.reduce(0) { $0 + $1.sats }
    }

    /// The running exit's own transfer counts what it still brings to savings; any other exit transfer its amount.
    static func sparkExitInTransferSats(_ transfer: Transfer, exitInTransfer: (transferId: String, sats: UInt64)?) -> UInt64 {
        guard let exitInTransfer, exitInTransfer.transferId == transfer.id else { return transfer.amountSats }
        return exitInTransfer.sats
    }
}
