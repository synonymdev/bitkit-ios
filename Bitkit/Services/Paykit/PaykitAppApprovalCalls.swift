import Foundation
import Paykit

// Paykit's calls that approve another app's sign-in link, with the names and types of the release that adds them. Until this
// app uses that release they only throw. This file goes with it.

enum AppScope: Equatable, Hashable {
    case pay
    case request
    case requestLabel(label: String)
    case settlements
    case recovery
    case allowance
    case allowanceExecute
    case contacts
    case manageContacts
    case `extension`(prefix: String)
    case swap
    case swapProvide
    case other(name: String)
}

struct AppRequestView {
    var appId: Data
    var clientId: String
    var scopes: [AppScope]
    var expectedSigner: Data?
    /// 32 bytes that name this one request, for the statements signed with it.
    var requestHash: Data
}

enum AppApprovalOutcome: Equatable, Hashable {
    case completed
    case pending
    case unconfirmed
    case dropped
}

struct ResumedAppApproval {
    var appId: Data
    var outcome: AppApprovalOutcome
}

struct ResumedAppApprovals {
    var approvals: [ResumedAppApproval]
    var periodicWorkError: WalletError?
}

enum GrantError: Error, Equatable, Hashable {
    case NotSent
    case Unknown
}

protocol GrantApprover: AnyObject, Sendable {
    func approveGrant(link: String, clientId: String, capabilities: String) async throws
}

private let unavailable = WalletError.InvalidInput(field: "app approval")

func readAppRequest(link: String) throws -> AppRequestView {
    throw unavailable
}

class ReviewedApp: @unchecked Sendable {
    struct NoPointer {}

    init(noPointer: NoPointer) {}

    func approve(identitySecret: Data, grants: GrantApprover) async throws -> AppApprovalOutcome {
        throw unavailable
    }
}

extension WalletHost {
    func reviewApp(identitySecret: Data, link: String) async throws -> ReviewedApp {
        throw unavailable
    }

    func resumeAppApprovals(identitySecret: Data, grants: GrantApprover) async throws -> ResumedAppApprovals {
        throw unavailable
    }
}

extension WalletError {
    /// An enum case in the release; matched below, as an extension can't add one.
    static let NotSigner = WalletError.InvalidInput(field: "not signer")

    static func ~= (pattern: WalletError, error: Error) -> Bool {
        guard case let .InvalidInput(expected) = pattern, case let .InvalidInput(field) = error as? WalletError else { return false }
        return field == expected
    }
}
