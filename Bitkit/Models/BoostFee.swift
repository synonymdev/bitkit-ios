import BitkitCore
import Foundation

/// The fee rate of the boost sheet: the recommended one, an edited one and the limits of the edit, in sat/vB.
struct BoostFee {
    let activity: OnchainActivity
    /// Nil until it is loaded, and when that failed.
    private(set) var recommended: UInt32?
    private(set) var edited: UInt32?

    private var isReceived: Bool {
        activity.txType == .received
    }

    // TODO: get real estimation
    private static let estimatedTxSize: UInt64 = 250

    /// The rate that is shown, that the shown total is for and that the swipe pays. 0 without one.
    var rate: UInt32 {
        edited ?? recommended ?? 0
    }

    var totalSats: UInt64 {
        UInt64(rate) * Self.estimatedTxSize
    }

    var minRate: UInt32 {
        // A replacement must pay more than the original
        isReceived ? 2 : UInt32(activity.feeRate) + 2
    }

    var canLower: Bool {
        rate > minRate && (!isReceived || totalSats > activity.fee)
    }

    /// The fee of a received payment's boost comes out of the payment: it is not raised above half of it, or 100 sat/vB.
    var canRaise: Bool {
        isReceived ? rate < 100 && totalSats < activity.value / 2 : rate < 500
    }

    mutating func recommend(_ rate: UInt32) {
        recommended = max(rate, minRate)
    }

    mutating func edit() {
        edited = rate
    }

    mutating func lower() {
        if canLower {
            edited = rate - 1
        }
    }

    mutating func raise() {
        if canRaise {
            edited = rate + 1
        }
    }

    mutating func useRecommended() {
        edited = nil
    }

    /// The rate to recommend. For a sent payment the app's fast rate. For a received one the rate of the child that brings
    /// it and its parent to the server's fast rate, or to the app's when the server has none. When the fee of the parent is not
    /// known, the app's rate for the child alone.
    static func recommendation(for activity: OnchainActivity, fastRate: UInt32?, wallet: any OnchainBackend) async throws -> UInt32 {
        guard activity.txType == .received else { return fastRate ?? 10 }
        return try await UInt32(clamping: wallet.cpfpFeeRate(parentTxid: activity.txId, ownSatsPerVByte: fastRate.map(UInt64.init)))
    }
}
