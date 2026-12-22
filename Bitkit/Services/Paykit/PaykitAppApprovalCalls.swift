import BitkitCore
import Foundation

// bitkit-core's calls that hand a shop its account and end an app's grants, with the names and types of the release that adds
// them. Until this app uses that release they only throw. This file goes with it.

func pubkyDeliverCompanionMessage(authUrl: String, queryParameter: String, claimType: String, message: Data) async throws {
    throw PubkyCompanionClaimError.InvalidClaim(reason: "unavailable")
}

func pubkyRevokeGrantsForPath(secretKeyHex: String, path: String) async throws -> UInt32 {
    throw PubkyError.InvalidInput(reason: "unavailable")
}
