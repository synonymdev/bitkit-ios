import Foundation

/// How the app tells whether two on-chain addresses are the same one.
enum OnchainAddress {
    static func isSame(_ first: String, _ second: String) -> Bool {
        comparable(first) == comparable(second)
    }

    /// The form to compare addresses in. Case says nothing in a SegWit address, but tells apart two of the older types.
    static func comparable(_ address: String) -> String {
        let lowercased = address.lowercased()
        return ["bc1", "tb1", "bcrt1"].contains(where: lowercased.hasPrefix) ? lowercased : address
    }
}
