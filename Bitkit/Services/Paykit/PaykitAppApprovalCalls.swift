import BitkitCore
import Foundation
import os
import Paykit

// Paykit's and bitkit-core's calls that approve another app's sign-in link, with the names and types of the releases that add
// them. Until this app uses those releases they only throw. This file goes with them.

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

    private let isApproved = OSAllocatedUnfairLock(initialState: false)

    init(noPointer: NoPointer) {}

    /// Works once for each review.
    func approve(identitySecret: Data, grants: GrantApprover) async throws -> AppApprovalOutcome {
        let isFirst = isApproved.withLock { isApproved in
            defer { isApproved = true }
            return !isApproved
        }
        throw isFirst ? unavailable : WalletError.InvalidInput(field: "reviewed app")
    }
}

extension WalletHost {
    func reviewApp(identitySecret: Data, link: String) async throws -> ReviewedApp {
        throw unavailable
    }

    func resumeAppApprovals(identitySecret: Data, grants: GrantApprover) async throws -> ResumedAppApprovals {
        throw unavailable
    }

    func apps(identitySecret: Data) async throws -> [AppSummaryView] {
        throw unavailable
    }

    func revokeApp(identitySecret: Data, appId: Data) async throws -> RevokedApp {
        throw unavailable
    }
}

enum AppStandingView: Equatable, Hashable {
    case listed
    case revoking(atDispatch: Bool)
    case removed
    case unknown
}

struct AppSummaryView {
    var appId: Data
    var standing: AppStandingView
    var scopes: [AppScope]?
    var expiresAtMs: UInt64?
    var appRecordPath: String
}

struct RevokedApp {
    var standing: AppStandingView
    var appRecordPath: String
}

func pubkyDeliverCompanionMessage(authUrl: String, queryParameter: String, claimType: String, message: Data) async throws {
    throw PubkyCompanionClaimError.InvalidClaim(reason: "unavailable")
}

func pubkyRevokeGrantsForPath(secretKeyHex: String, path: String) async throws -> UInt32 {
    throw PubkyError.InvalidInput(reason: "unavailable")
}
