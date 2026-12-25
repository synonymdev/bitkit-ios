@testable import Bitkit
import BitkitCore
import XCTest

final class OnchainAddressTests: XCTestCase {
    func testTheCaseOfASegwitAddressSaysNothing() {
        for address in ["bc1qtest", "tb1ptest", "bcrt1qtest"] {
            XCTAssertTrue(Bitkit.OnchainAddress.isSame(address, address.uppercased()), address)
            XCTAssertFalse(Bitkit.OnchainAddress.isSame(address, address + "q"), address)
        }
    }

    func testTheCaseOfAnOlderAddressCounts() {
        for address in ["mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn", "2MzQwSSnBHWHqSAqtTVQ6v47XtaisrJa1Vc", "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] {
            XCTAssertTrue(Bitkit.OnchainAddress.isSame(address, address))
            XCTAssertFalse(Bitkit.OnchainAddress.isSame(address, address.lowercased()), address)
        }
    }

    @MainActor
    func testASendComparesItsAddressAsEverywhere() {
        let presentation = UUID()
        let comparisons: [(String, (String, String) -> Bool)] = [
            ("contact", { known, address in
                ContactPaymentContext(publicKey: "contact", destinations: [PaykitDestination(
                    appId: Data([4]), endpoint: "btc-regtest-p2wpkh", payload: known, payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: 1)
                )]).destination(.onchain, value: address) != nil
            }),
            ("approved fee", { known, address in
                SendConfirmationView.FeeReapproval(
                    miningFeeSats: 200, address: known, amountSats: 5000, isMaxAmount: false, feeRate: 1, utxos: nil
                ).covers(address: address, amountSats: 5000, feeRate: 1, utxos: nil)
            }),
            ("refused fee", { known, address in
                SendConfirmationView.isFeeRefusalCurrent(
                    presentationID: presentation, activePresentationID: presentation, address: known, currentAddress: address
                )
            }),
            ("hardware wallet", { known, address in
                HardwareSendProbe(address: known, amountSats: 5000, hardwareFunding: 1, satsPerVByte: 1)
                    .isSameSend(as: HardwareSendProbe(address: address, amountSats: 5000, hardwareFunding: 1, satsPerVByte: 2))
            }),
        ]
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        for (name, isSame) in comparisons {
            XCTAssertTrue(isSame("bcrt1qtest", "BCRT1QTEST"), name)
            XCTAssertTrue(isSame(legacy, legacy), name)
            XCTAssertFalse(isSame(legacy, legacy.lowercased()), name)
        }
    }
}
