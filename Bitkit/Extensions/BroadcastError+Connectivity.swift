import BitkitCore
import Foundation

/// What the network answered to a broadcast Core reports as refused, in lowercase and without the servers' envelopes; nil
/// when `details` aren't one that can be read.
private func broadcastRefusalReason(_ details: String) -> String? {
    let prefix = "broadcast failed: "
    let details = details.lowercased()
    guard details.hasPrefix(prefix) else { return nil }
    var reason = String(details.dropFirst(prefix.count))
    for envelope in ["electrum server error: ", "sendrawtransaction rpc error: "] where reason.hasPrefix(envelope) {
        guard let data = String(reason.dropFirst(envelope.count)).data(using: .utf8),
              let response = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        else { return nil }
        if let message = response as? String {
            reason = message
        } else if let response = response as? [String: Any], let message = response["message"] as? String {
            reason = message
        } else {
            return nil
        }
    }
    for prefix in ["sendrawtransaction rpc error -25: ", "sendrawtransaction rpc error -26: "] where reason.hasPrefix(prefix) {
        reason = String(reason.dropFirst(prefix.count))
    }
    return reason
}

private func isBroadcastRefusal(_ reason: String, for codes: [String]) -> Bool {
    var reason = reason
    let rejectionPrefix = "the transaction was rejected by network rules.\n\n"
    if reason.hasPrefix(rejectionPrefix) {
        reason = String(reason.dropFirst(rejectionPrefix.count).split(separator: "\n", maxSplits: 1).first ?? "")
    }
    return codes.contains { reason == $0 || reason.hasPrefix($0 + ", ") }
}

private func hasElectrumConnectFailurePrefix(_ details: String) -> Bool {
    details.lowercased().hasPrefix("failed to connect to electrum:")
}

extension BroadcastError {
    /// Whether this broadcast failure is likely transient connectivity (retry without re-signing).
    /// Core 0.4.1 maps both Electrum connect failures and node rejections to `ElectrumError`; rejections
    /// must not be treated as connectivity until core splits the variant (see bitkit-core).
    var isConnectivityFailure: Bool {
        switch self {
        case .InvalidHex, .InvalidTransaction:
            return false
        case .TaskError:
            return true
        case let .ElectrumError(errorDetails):
            return Self.isElectrumConnectivityDetails(errorDetails)
        }
    }

    private static func isElectrumConnectivityDetails(_ details: String) -> Bool {
        let lower = details.lowercased()
        if lower.hasPrefix("broadcast failed:") {
            return false
        }
        if hasElectrumConnectFailurePrefix(details) {
            return true
        }
        if lower.contains("offline")
            || lower.contains("timeout")
            || lower.contains("connection refused")
            || lower.contains("dns")
            || lower.contains("network")
        {
            return true
        }
        return false
    }
}

extension Error {
    func isDefiniteHardwarePreBroadcastFailure() -> Bool {
        if let error = self as? BroadcastError {
            switch error {
            case .InvalidHex, .InvalidTransaction:
                return true
            default:
                return false
            }
        }
        if let error = self as? AppError, let underlyingError = error.underlyingError {
            return underlyingError.isDefiniteHardwarePreBroadcastFailure()
        }
        return false
    }

    func isHardwareBroadcastRefusal() -> Bool {
        if isDefiniteHardwarePreBroadcastFailure() {
            return true
        }
        if let error = self as? BroadcastError, case let .ElectrumError(details) = error {
            guard let reason = broadcastRefusalReason(details) else { return false }
            // This exact Bitcoin Core replacement refusal only releases navigation, never the receipt.
            let replacementRefusal = "\\Ainsufficient fee, rejecting replacement [0-9a-f]{64}; new feerate [0-9]+\\.[0-9]{8} btc/kvb <= old feerate [0-9]+\\.[0-9]{8} btc/kvb\\z"
            if reason.range(of: replacementRefusal, options: .regularExpression) != nil {
                return true
            }
            return isBroadcastRefusal(reason, for: [
                "min relay fee not met",
                "mempool min fee not met",
                "bad-txns-inputs-missingorspent",
                "txn-mempool-conflict",
                "non-final",
            ])
        }
        if let error = self as? AppError, let underlyingError = error.underlyingError {
            return underlyingError.isHardwareBroadcastRefusal()
        }
        return false
    }

    /// Whether a server took the transaction and refused it for its fee or its time, which proves that it isn't out, unless a
    /// server had it before: core hands it over once per call, and this prefix is that one server's answer. Every other reason
    /// can come from a copy, or an earlier version of the payment, that is out.
    func isRefusalOfTheOnlyBroadcast() -> Bool {
        guard case let .ElectrumError(details) = unwrappedBroadcastError,
              details.lowercased().hasPrefix("broadcast failed: electrum server error: "), let reason = broadcastRefusalReason(details)
        else { return false }
        return isBroadcastRefusal(reason, for: ["min relay fee not met", "mempool min fee not met", "non-final"])
    }

    /// Whether core gave up connecting to Electrum, which it reports before sending any transaction bytes.
    func isDefiniteElectrumConnectFailure() -> Bool {
        guard case let .ElectrumError(details) = unwrappedBroadcastError else { return false }
        return hasElectrumConnectFailurePrefix(details)
    }

    func isBroadcastConnectivityFailure() -> Bool {
        if let broadcastError = self as? BroadcastError {
            return broadcastError.isConnectivityFailure
        }

        if let appError = self as? AppError, let underlyingError = appError.underlyingError {
            return underlyingError.isBroadcastConnectivityFailure()
        }

        return false
    }

    private var unwrappedBroadcastError: BroadcastError? {
        (self as? BroadcastError) ?? (self as? AppError)?.underlyingError?.unwrappedBroadcastError
    }
}
