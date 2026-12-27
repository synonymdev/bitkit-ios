@testable import Bitkit
import BitkitCore
import XCTest

/// `OnchainWalletService` on the real bitkit-core library and a regtest chain of its own. It only runs with
/// `TEST_RUNNER_ONCHAIN_REGTEST_ELECTRUM=tcp://127.0.0.1:62011` and `TEST_RUNNER_ONCHAIN_REGTEST_RPC=http://127.0.0.1:45782`
/// in the environment of `xcodebuild test`.
final class OnchainWalletRegtestTests: XCTestCase {
    private var electrumUrl = ""
    private var rpcUrl: URL!
    private var directory: URL!

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let electrum = environment["ONCHAIN_REGTEST_ELECTRUM"], let rpc = environment["ONCHAIN_REGTEST_RPC"].flatMap(URL.init) else {
            throw XCTSkip("Set TEST_RUNNER_ONCHAIN_REGTEST_ELECTRUM and TEST_RUNNER_ONCHAIN_REGTEST_RPC")
        }
        electrumUrl = electrum
        rpcUrl = rpc
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-regtest-\(UUID().uuidString)")
    }

    override func tearDown() {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Another phone with the same seed gave out addresses. After its highest one arrives, one sync finds what was paid up
    /// to it and 25 addresses past it, and the next address comes after everything that was paid.
    func testOneSyncAfterARaisedFloorFindsWhatAnotherPhoneWasPaid() async throws {
        let mnemonic = try generateMnemonic(wordCount: .words12)
        let reserved = ReservedIndexes()
        let service = try makeService(mnemonic: mnemonic, reserved: reserved)
        _ = try await service.open(walletIndex: 0)
        for index in 0 ... 3 {
            let address = try await service.newAddress(account: nil)
            XCTAssertEqual(address.index, UInt32(index))
        }
        try await service.sync()

        let account = OnchainAccount(addressType: .nativeSegwit)
        let miner = try await rpc("getnewaddress", [])
        _ = try await rpc("generatetoaddress", [101, miner])
        for (index, sats) in [(7, 1000), (30, 2000), (60, 4000)] as [(UInt32, UInt64)] {
            let address = try await service.addressAt(account: account, keychain: .receive, index: index).address
            _ = try await rpc("sendtoaddress", [address, String(format: "%.8f", Double(sats) / 100_000_000)])
            _ = try await rpc("generatetoaddress", [1, miner])
            try await waitUntilIndexed(address, sats: sats)
        }

        reserved.value = [.nativeSegwit: 20]
        try await service.applyReservations()
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("An address was given out before the sync")
        } catch is OnchainWalletScanOwed {}
        try await service.sync()

        let balance = try await service.balance()
        XCTAssertEqual(balance.totalSats, 3000, "Indexes 7 and 30 are found, 60 is more than 25 past the raised one")
        let next = try await service.newAddress(account: nil)
        XCTAssertEqual(next.index, 31)
        try await service.stop()
    }

    private func makeService(mnemonic: String, reserved: ReservedIndexes) throws -> OnchainWalletService {
        let (storeUrl, floorsUrl) = (directory.appendingPathComponent("onchain"), directory.appendingPathComponent("floors/floors.json"))
        let markUrl = directory.appendingPathComponent("created/mark")
        let createdMark = OnchainCreatedMark(fileUrl: { _ in markUrl })
        try createdMark.write(walletIndex: 0, mnemonic: mnemonic, passphrase: nil)
        let electrumUrl = electrumUrl
        return OnchainWalletService(
            core: .live(network: .regtest),
            environment: OnchainWalletEnvironment(
                isRestorePending: { false },
                mnemonic: { _ in mnemonic },
                passphrase: { _ in nil },
                addressTypes: { (.nativeSegwit, [.nativeSegwit]) },
                watchOnlyAccounts: { _ in [] },
                reservedIndexes: { reserved.value },
                electrumUrl: { electrumUrl },
                storeUrl: { _ in storeUrl },
                prepareStoreDirectory: { try OnchainWalletStorage.prepareDirectory($0, isBackedUp: false) },
                ldkNodeRan: { _ in false },
                readLdkIndexes: { _, suffixes, _, _ in suffixes.map { OnchainLdkRevealIndex(storageSuffix: $0, state: .absent) } }
            ),
            floorStore: OnchainRevealFloorStore(fileUrl: { _ in floorsUrl }),
            createdMark: createdMark
        )
    }

    private func waitUntilIndexed(_ address: String, sats: UInt64) async throws {
        for _ in 0 ..< 60 {
            if try await OnchainWalletCore.live(network: .regtest).addressBalanceSats(address, electrumUrl) == sats {
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTFail("The server did not index the payment")
    }

    /// The name and password are the ones of the public regtest set-up.
    @discardableResult
    private func rpc(_ method: String, _ params: [Any]) async throws -> String {
        var request = URLRequest(url: rpcUrl)
        request.httpMethod = "POST"
        request.setValue("Basic " + Data("polaruser:polarpass".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["method": method, "params": params, "id": 1])
        let (data, _) = try await URLSession.shared.data(for: request)
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(answer["error"] is NSNull, "\(method): \(answer["error"] ?? "no answer")")
        return answer["result"] as? String ?? ""
    }
}

private final class ReservedIndexes: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: [Bitkit.AddressType: UInt32] = [:]

    var value: [Bitkit.AddressType: UInt32] {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
