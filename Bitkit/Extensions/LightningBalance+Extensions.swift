import Foundation
import LDKNode

/// Extension to provide convenient access to common properties across all LightningBalance cases
extension LightningBalance {
    var channelIdString: String {
        switch self {
        case let .contentiousClaimable(channelId, _, _, _, _, _),
             let .maybePreimageClaimableHtlc(channelId, _, _, _, _),
             let .counterpartyRevokedOutputClaimable(channelId, _, _),
             let .claimableOnChannelClose(channelId, _, _, _, _, _, _, _),
             let .claimableAwaitingConfirmations(channelId, _, _, _, _),
             let .maybeTimeoutClaimableHtlc(channelId, _, _, _, _, _):
            return channelId
        }
    }

    /// Get the amount in satoshis for any LightningBalance case
    var amountSats: UInt64 {
        switch self {
        case let .claimableOnChannelClose(_, _, amount, _, _, _, _, _):
            return amount
        case let .claimableAwaitingConfirmations(_, _, amount, _, _):
            return amount
        case let .contentiousClaimable(_, _, amount, _, _, _):
            return amount
        case let .maybeTimeoutClaimableHtlc(_, _, amount, _, _, _):
            return amount
        case let .maybePreimageClaimableHtlc(_, _, amount, _, _):
            return amount
        case let .counterpartyRevokedOutputClaimable(_, _, amount):
            return amount
        }
    }

    /// Get the block height at which funds become claimable (for timelocked balances)
    var claimableAtHeight: UInt32? {
        switch self {
        case let .claimableAwaitingConfirmations(_, _, _, confirmationHeight, _):
            return confirmationHeight
        case let .contentiousClaimable(_, _, _, timeoutHeight, _, _):
            return timeoutHeight
        case let .maybeTimeoutClaimableHtlc(_, _, _, claimableHeight, _, _):
            return claimableHeight
        default:
            return nil
        }
    }

    /// Whether this balance is timelocked (force close scenario)
    var isTimelocked: Bool {
        switch self {
        case .contentiousClaimable, .claimableAwaitingConfirmations:
            return true
        default:
            return false
        }
    }
}
