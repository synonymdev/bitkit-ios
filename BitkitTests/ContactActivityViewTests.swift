@testable import Bitkit
import BitkitCore
import Combine
import XCTest

final class ContactActivityViewTests: XCTestCase {
    private let rawKey = "3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"

    func testUnnamedContactActivityNameStripsThePubkyPrefix() {
        let publicKey = "pubky\(rawKey)"
        let contact = ContactActivityView.contactForActivity(publicKey: publicKey, savedName: "")

        XCTAssertEqual(contact.displayName, "3rsd...w5xg")
        XCTAssertEqual(contact.displayName, PubkyPublicKeyFormat.displayTruncated(publicKey))
        XCTAssertEqual(contact.displayName, ContactActivityView.contactForActivity(publicKey: rawKey, savedName: "").displayName)
        XCTAssertFalse(contact.displayName.hasPrefix("pubky"))
        XCTAssertTrue(publicKey.ellipsis(maxLength: 18).hasPrefix("pubky"))
        XCTAssertNotEqual(contact.displayName, publicKey.ellipsis(maxLength: 18))
    }

    func testUsdtActivityRequiresTheDisplayedOwnersLinkToThisContact() throws {
        let suite = "ContactActivityViewTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let links = PaykitUsdtContacts(defaults: defaults)
        let owner = "pubkytkrq8zmwb8a3m9k15csu3q17qmfgqnp9dskbrg9uq1rydpyxp7qy"
        let other = "pubkyorhzqdiexwmi6iidktucgud63ufa5nwtsuzdxe176a8izd6jsqky"
        let contact = "pubky\(rawKey)"
        let ownerID = try PaykitWalletContacts.peer(owner).hex
        let otherID = try PaykitWalletContacts.peer(other).hex

        func transfer(_ id: String, incoming: Bool = false) -> UsdtTransfer {
            UsdtTransfer(
                sender: nil, id: id, txHash: "tx", userOperationHash: nil, bridgeGuid: nil, orchestra: nil,
                recipient: "recipient", destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, fee: nil,
                isIncoming: incoming, status: .confirmed, timestamp: incoming ? 2 : 1
            )
        }

        let sent = transfer("sent")
        let received = transfer("received", incoming: true)
        let unrelated = transfer("unrelated")
        let all = [sent, received, unrelated, transfer("SENT"), transfer("unlinked")]
        XCTAssertTrue(links.transfers(all, with: contact, of: owner).isEmpty)

        links.restore([
            ownerID: [sent.id: rawKey, received.id: contact, unrelated.id: other],
            otherID: [sent.id: owner, unrelated.id: contact],
        ])
        let linked = links.transfers(all, with: contact, of: owner)
        XCTAssertEqual(WalletActivity.merged([], linked), [.usdt(received), .usdt(sent)])
        XCTAssertEqual(links.transfers(all, with: contact, of: other), [unrelated])
        XCTAssertTrue(links.transfers(all, with: contact, of: nil).isEmpty)
        XCTAssertTrue(links.transfers(all, with: contact, of: "invalid").isEmpty)
    }

    func testNamedContactActivityKeepsTheSavedName() {
        let publicKey = "pubky\(rawKey)"
        let contact = ContactActivityView.contactForActivity(publicKey: publicKey, savedName: "Satoshi")

        XCTAssertEqual(contact.displayName, "Satoshi")
    }

    @MainActor
    func testTheNameComesFromTheContactsListSentNotTheOneStillStored() {
        let publicKey = "pubky\(rawKey)"
        let manager = ContactsManager(isPaykitUIEnabled: { false })
        var names: [String] = []
        let subscription = manager.$contacts.dropFirst().sink {
            names.append(ContactActivityView.savedName(of: publicKey, in: $0))
        }
        defer { subscription.cancel() }

        manager.contacts = [PubkyContact(publicKey: rawKey, profile: .forDisplay(publicKey: rawKey, name: "Satoshi", imageUrl: nil))]

        XCTAssertEqual(names, ["Satoshi"], "The renamed contact shows at once, not one update late")
    }

    @MainActor
    func testABoostFeeRowIsNoPaymentWithTheContact() {
        let contact = PubkyContact(publicKey: rawKey, profile: .forDisplay(publicKey: rawKey, name: "Satoshi", imageUrl: nil))
        let payment = OnchainActivity(
            walletId: WalletScope.default, id: "tx", txType: .sent, txId: "tx", value: 1000, fee: 100, feeRate: 1, address: "",
            confirmed: true, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true,
            confirmTimestamp: 1, channelId: nil, transferTxId: nil, contact: rawKey, createdAt: 1, updatedAt: 1, seenAt: nil
        )

        for (isCpfpChild, title, avatar) in [(true, t("wallet__activity_boost_fee"), nil), (false, "Sent to Satoshi", rawKey)] {
            let row = ActivityRowOnchain(
                item: payment, feeEstimates: nil, contact: contact, titleOverride: "Sent to Satoshi", isCpfpChild: isCpfpChild
            )

            XCTAssertEqual(row.status, title)
            XCTAssertEqual(row.contact?.publicKey, avatar)
        }
    }
}
