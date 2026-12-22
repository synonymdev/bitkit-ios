import BitkitCore
import Foundation

// bitkit-core's call that hands a shop its account, with the name and types of the release that adds it. Until this app uses that
// release it only throws. This file goes with it.

func pubkyDeliverCompanionMessage(authUrl: String, queryParameter: String, claimType: String, message: Data) async throws {
    throw PubkyCompanionClaimError.InvalidClaim(reason: "unavailable")
}
