import Foundation

// The calls with which an app reads a signer app's approval, as Paykit's Swift bindings declare them. The pinned package
// doesn't have them yet, so they answer that the relay can't be reached. Delete this file with the package that does.

struct DispatchApproval: Equatable, Hashable {
    var claim: Data
    var receipt: DispatchApprovalReceipt
}

struct DispatchApprovalReceipt: Equatable, Hashable {
    var progress: Data
    var retryAtMs: UInt64?
}

enum DispatchAcknowledgment: Equatable, Hashable {
    case complete
    case incomplete(receipt: DispatchApprovalReceipt, error: DispatchApprovalError)
}

enum DispatchApprovalError: Error, Equatable, Hashable {
    case InvalidLink
    case InvalidRequest
    case InvalidOrigin
    case InvalidInbox
    case InvalidReceipt
    case InvalidMessage
    case Unavailable
    case Server(status: UInt16, retryAfterMs: UInt64?)
}

func dispatchAuthUrl(grantUrl _: String, signedRequest _: Data, dispatchOrigin _: String?) throws -> String {
    throw DispatchApprovalError.Unavailable
}

func dispatchAwaitApproval(authUrl _: String, timeoutSecs _: UInt32) async throws -> DispatchApproval? {
    throw DispatchApprovalError.Unavailable
}

func dispatchAckApproval(authUrl _: String, receipt _: DispatchApprovalReceipt) async throws -> DispatchAcknowledgment {
    throw DispatchApprovalError.Unavailable
}
