import Foundation
import Paykit

// Paykit's calls that approve another app, with the names and types of the release that adds them. Until this app uses that
// release they only throw. This file goes with it.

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

extension ReviewedApp {
    func approve(identitySecret: Data, grants: GrantApprover) async throws -> AppApprovalOutcome {
        throw unavailable
    }
}

extension WalletHost {
    func resumeAppApprovals(identitySecret: Data, grants: GrantApprover) async throws -> ResumedAppApprovals {
        throw unavailable
    }
}
