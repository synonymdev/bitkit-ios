import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// What each version of a payment pays and spends. A version is one transaction of it: the first one, or a retry.
extension OnchainSendAttempt {
    /// Whether a version may never pay less than asked. A transfer counts as fixed: what is claimed there for another
    /// amount is not known.
    var hasFixedAmount: Bool {
        (isAmountFixed ?? !isMaxAmount) || requestId != nil || orderId != nil || sparkFunding == true
    }

    /// An attempt made before the versions' amounts and inputs were kept. Every version pays the same then and spends
    /// all original coins.
    private var isWithoutVersionDetails: Bool {
        recoveryContext?.candidateAmounts == nil && recoveryContext?.candidateInputs == nil
    }

    /// What the version `txid` pays the address, nil when the journal cannot tell.
    func amount(of txid: String) -> UInt64? {
        let version = txid.lowercased()
        // Only a payment of everything has versions that pay less
        let paysAsked = (isWithoutVersionDetails || !isMaxAmount) && candidateTxids.contains(version)
        return recoveryContext?.candidateAmounts?[version] ?? (paysAsked ? amountSats : nil)
    }

    /// What the newest version pays: the user approved it last, so the next one never pays more. Nil when the journal
    /// cannot tell.
    var newestAmountSats: UInt64? {
        guard let newest = recoveryContext?.candidateTxids.last else { return amountSats }
        return amount(of: newest)
    }

    /// The coins the version `txid` spends, nil when neither the journal nor `stored`, the inputs the wallet keeps of it,
    /// can tell, or when the two differ.
    func inputs(of txid: String, stored: [OnchainOutpoint]? = nil) -> Set<OnchainOutpoint>? {
        let version = txid.lowercased()
        let kept = recoveryContext?.candidateInputs?[version].map(Self.coins)
        let told = stored.map(Self.coins).flatMap { $0.isEmpty ? nil : $0 }
        if let kept, let told, kept != told {
            return nil
        }
        return kept ?? told ?? (isWithoutVersionDetails && candidateTxids.contains(version) && !originalCoins.isEmpty ? originalCoins : nil)
    }

    /// The coins the first version spends.
    var originalCoins: Set<OnchainOutpoint> {
        Self.coins(recoveryContext?.inputs ?? [])
    }

    /// Whether a new version or a cancel that spends `inputs` shares a coin with every version, so that only one of them
    /// can confirm. `inputs` are those of the prepared transaction: a send of everything leaves out a coin that is not
    /// worth its fee. `versions` are the coins of each version, nil for one that is unknown. After a restore another phone
    /// can have made one that is not even listed. Each spends at least one original coin, so only a transaction that
    /// spends all of them is sure to conflict with those.
    func conflicts(_ inputs: [OnchainOutpoint], withEvery versions: [Set<OnchainOutpoint>?]) -> Bool {
        let spent = Self.coins(inputs)
        guard !spent.isDisjoint(with: originalCoins) else { return false }
        if restoredFromBackup == true || versions.contains(where: { $0 == nil }) {
            guard originalCoins.isSubset(of: spent) else { return false }
        }
        return versions.compactMap { $0 }.allSatisfy { !$0.isDisjoint(with: spent) }
    }

    /// Whether `prepared` may go out as this payment: a version again as it was, or a new one that shares a coin with every
    /// version. It never pays more than the newest one, which the user approved last, and pays less only when the amount
    /// is not fixed.
    func canRetry(with prepared: PreparedOnchainSend) -> Bool {
        let paid = prepared.recipientAmountSats
        // A version whose amount the journal does not know is approved as if it were the first
        func paysAsked() -> Bool {
            paid == amountSats || (!hasFixedAmount && paid < amountSats)
        }
        if containsCandidate(prepared.txid) {
            return amount(of: prepared.txid).map { $0 == paid } ?? paysAsked()
        }
        guard conflicts(prepared.inputs, withEvery: (recoveryContext?.candidateTxids ?? []).map { inputs(of: $0) }) else { return false }
        guard let newest = newestAmountSats else { return paysAsked() }
        if paid == newest {
            return true
        }
        // A fee bump may add a coin, a smaller amount pays its fee from the original ones
        return !hasFixedAmount && paid < newest && Self.coins(prepared.inputs).isSubset(of: originalCoins)
    }

    /// Adds what the new version `prepared` pays and spends, before it is listed. The first time this is kept in an older
    /// attempt, its versions get the one amount they all pay, and the first its coins; what a later one spends is read
    /// from the wallet.
    mutating func keepVersion(_ prepared: PreparedOnchainSend) {
        guard let recovery = recoveryContext else { return }
        var amounts = recovery.candidateAmounts ?? [:]
        var inputs = recovery.candidateInputs ?? [:]
        if isWithoutVersionDetails {
            amounts = Dictionary(uniqueKeysWithValues: candidateTxids.map { ($0, amountSats) })
            if let first = recovery.candidateTxids.first {
                inputs[first.lowercased()] = recovery.inputs
            }
        }
        amounts[prepared.txid.lowercased()] = prepared.recipientAmountSats
        inputs[prepared.txid.lowercased()] = prepared.inputs
        recoveryContext?.candidateAmounts = amounts
        recoveryContext?.candidateInputs = inputs
    }

    mutating func forgetVersionDetails() {
        isAmountFixed = nil
        recoveryContext?.candidateAmounts = nil
        recoveryContext?.candidateInputs = nil
    }

    static func coins(_ inputs: [OnchainOutpoint]) -> Set<OnchainOutpoint> {
        Set(inputs.map(\.lowercased))
    }
}
