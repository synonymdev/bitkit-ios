@testable import Bitkit
import LDKNode
import os
import XCTest

private final class StoreHolder: @unchecked Sendable {
    weak var store: ReceiveAddressReservationStore?
}

final class ReceiveAddressReservationStoreTests: XCTestCase {
    private let bob = "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o"
    private let carol = "pubky" + String(repeating: "y", count: 52)

    func testReservedAddressesStayOutOfReceiveAndAcrossABackupRestore() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0, 1])
        let wallet = AddressWallet()
        defaults.set(AddressWallet.address(5), forKey: "onchainAddress")
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        let firstUnavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(0))
        let secondUnavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(1))
        let receiveUnavailable = await store.isUnavailableForReusableReceive(address: receive)
        XCTAssertEqual(receive, AddressWallet.address(2))
        XCTAssertTrue(firstUnavailable)
        XCTAssertTrue(secondUnavailable)
        XCTAssertFalse(receiveUnavailable)
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), AddressWallet.address(5), "An unreserved cached address stays")

        let snapshot = await store.backupSnapshot()
        XCTAssertEqual(snapshot, ["nativeSegwit": 1])
        let restoredWallet = AddressWallet()
        let restored = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: restoredWallet.operations)
        await restored.restoreBackup(snapshot)
        let restoredReceive = try await restored.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: restoredWallet.derive)
        XCTAssertFalse([AddressWallet.address(0), AddressWallet.address(1)].contains(restoredReceive))
        let restoredUnavailable = await restored.isUnavailableForReusableReceive(address: AddressWallet.address(1))
        XCTAssertTrue(restoredUnavailable, "An address under a restored ceiling stays out of Receive")
    }

    func testARequestsAddressIsNeverOfferedAgainEitherSideOfARestore() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        var changes = 0
        let observation = ReceiveAddressReservationStore.walletBackupDataChangedPublisher.sink { changes += 1 }

        let first = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        observation.cancel()
        XCTAssertGreaterThan(changes, 0, "A new reservation reaches the wallet backup")
        let second = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertEqual(Set([first, second, receive]).count, 3)
        let isUnavailable = await store.isUnavailableForReusableReceive(address: first)
        XCTAssertTrue(isUnavailable)

        // Neither request was paid, so the restored wallet's sync finds nothing at their addresses.
        let snapshot = await store.backupSnapshot()
        let restoredWallet = AddressWallet()
        let restored = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: restoredWallet.operations)
        await restored.restoreBackup(snapshot)
        let nextRequest = try await restored.newAddress(for: bob, addressType: .nativeSegwit)
        let nextReceive = try await restored.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: restoredWallet.derive)

        XCTAssertTrue(Set([first, second]).isDisjoint(with: [nextRequest, nextReceive]))
        XCTAssertNotEqual(nextRequest, nextReceive)
    }

    func testARequestsAddressIsBackedUpBeforeTheRequestCanGoOut() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        for isBackedUp in [true, false] {
            var backedUp: [PaykitGivenAddress]?

            let address = try await store.newRequestAddress(for: bob) {
                backedUp = await store.givenAddressesSnapshot()?.values.first
                return isBackedUp
            }

            XCTAssertEqual(backedUp?.last?.address, address, "The backup holds it, and a server that can't be reached stops no request")
        }
    }

    func testARequestTakesTheAddressMadeAheadAndWaitsForNoUpload() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let ahead = Uploads()
        await store.prepareRequestAddress(for: bob, backUp: { await ahead.upload() })
        let prepared = await store.givenAddressesSnapshot()?[bob]?.map(\.address)
        XCTAssertEqual(prepared, [AddressWallet.address(0)])

        let atSend = Uploads()
        let sent = try await store.newRequestAddress(for: bob) { await atSend.upload() }

        XCTAssertEqual(sent, AddressWallet.address(0))
        let (uploadsAhead, uploadsAtSend) = await (ahead.count, atSend.count)
        XCTAssertEqual(uploadsAhead, 1)
        XCTAssertEqual(uploadsAtSend, 0)

        // The send may have failed or its result be unclear: the address is the first request's all the same.
        let next = try await store.newRequestAddress(for: bob) { await atSend.upload() }
        XCTAssertEqual(next, AddressWallet.address(1))
        let uploadsForNext = await atSend.count
        XCTAssertEqual(uploadsForNext, 1)
    }

    func testARequestSentDuringTheUploadWaitsForThatOne() async throws {
        for isBackedUp in [true, false] {
            let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
            let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
            let (ahead, atSend) = (Uploads(), Uploads())
            // However often the user goes on and back meanwhile, one upload is enough.
            for _ in 0 ..< 3 {
                await store.prepareRequestAddress(for: bob, backUp: {
                    for await _ in gate {}
                    _ = await ahead.upload()
                    return isBackedUp
                })
            }

            let contact = bob
            let sending = Task { () -> (String, Int) in
                let address = try await store.newRequestAddress(for: contact) { await atSend.upload() }
                return await (address, ahead.count)
            }
            try await Task.sleep(for: .milliseconds(50))
            gateContinuation.finish()

            let (sent, uploadsWhenSent) = try await sending.value
            XCTAssertEqual(sent, AddressWallet.address(0))
            XCTAssertEqual(uploadsWhenSent, 1)
            let uploadsAtSend = await atSend.count
            XCTAssertEqual(uploadsAtSend, isBackedUp ? 0 : 1, "Only one that failed is made again")
        }
    }

    func testCallsAtOnceShareTheAddressTheyPrepareForAContact() async throws {
        let wallet = AddressWallet()
        var operations = wallet.operations
        let (deriving, derivingContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        operations.derive = { addressType, isCurrent in
            derivingContinuation.yield()
            for await _ in gate {}
            return try await wallet.derive(addressType, isCurrent)
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        // The request takes the address once its backup ends, so the others have to have it before.
        let (upload, uploadContinuation) = AsyncStream<Void>.makeStream()
        let backUp: @Sendable () async -> Bool = {
            for await _ in upload {}
            return true
        }

        async let sent = store.newRequestAddress(for: bob, within: .seconds(60), backUp: backUp)
        for await _ in deriving {
            break
        }
        let (aheadAsks, aheadContinuation) = AsyncStream<Void>.makeStream()
        let (againAsks, againContinuation) = AsyncStream<Void>.makeStream()
        async let ahead: Void = store.prepareRequestAddress(for: bob, isCurrent: { aheadContinuation.yield(); return true }, backUp: backUp)
        async let again: Void = store.prepareRequestAddress(for: bob, isCurrent: { againContinuation.yield(); return true }, backUp: backUp)
        for asks in [aheadAsks, againAsks] {
            for await _ in asks {
                break
            }
        }
        async let others = store.newRequestAddress(for: carol) { true }
        gateContinuation.finish()
        _ = await (ahead, again)
        uploadContinuation.finish()
        _ = try await (sent, others)

        let given = await store.givenAddressesSnapshot()
        XCTAssertEqual(given?[bob]?.count, 1)
        XCTAssertEqual(given?[carol]?.count, 1)
    }

    func testAnAddressIsMadeWhenThePreparationWaitedForFails() async throws {
        let wallet = AddressWallet()
        var operations = wallet.operations
        let (deriving, derivingContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        let failsFirst = OSAllocatedUnfairLock(initialState: true)
        operations.derive = { addressType, isCurrent in
            derivingContinuation.yield()
            for await _ in gate {}
            if failsFirst.withLock({ fails in defer { fails = false }; return fails }) {
                throw URLError(.notConnectedToInternet)
            }
            return try await wallet.derive(addressType, isCurrent)
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)

        async let ahead: Void = store.prepareRequestAddress(for: bob, backUp: { true })
        for await _ in deriving {
            break
        }
        let (againAsks, againContinuation) = AsyncStream<Void>.makeStream()
        async let again: Void = store.prepareRequestAddress(for: bob, isCurrent: { againContinuation.yield(); return true }, backUp: { true })
        for await _ in againAsks {
            break
        }
        gateContinuation.finish()
        _ = await (ahead, again)

        let given = await store.givenAddressesSnapshot()?[bob]?.map(\.address)
        XCTAssertEqual(given, [AddressWallet.address(0)])
        let sent = try await store.newRequestAddress(for: bob) { true }
        XCTAssertEqual(sent, AddressWallet.address(0))
    }

    func testAnAddressGivenUpWhileItIsLookedUpIsNotPrepared() async throws {
        let wallet = AddressWallet()
        var operations = wallet.operations
        let box = StoreBox()
        operations.isUsed = { address in
            await box.value?.mergeBackup(["nativeSegwit": 0], legacyPublicAddresses: [])
            return await wallet.isUsed(address)
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        await store.prepareRequestAddress(for: bob, backUp: { true })

        box.value = store
        await store.prepareRequestAddress(for: bob, backUp: { true })

        let given = await store.givenAddressesSnapshot()?[bob]?.map(\.address)
        XCTAssertEqual(given, [AddressWallet.address(1)], "Another phone reserved the first one too")
    }

    func testAnAddressFoundPaidIsNeitherLookedUpAgainNorTheirs() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        var operations = wallet.operations
        let lookedUp = OSAllocatedUnfairLock(initialState: [String]())
        operations.isUsed = { address in
            lookedUp.withLock { $0.append(address) }
            return await wallet.isUsed(address)
        }
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: operations)
        await store.prepareRequestAddress(for: bob, backUp: { true })
        await wallet.use(AddressWallet.address(0))
        await store.prepareRequestAddress(for: bob, backUp: { true })
        lookedUp.withLock { $0 = [] }

        await store.prepareRequestAddress(for: bob, backUp: { true })
        await ReceiveAddressReservationStore(defaults: defaults, operations: operations).prepareRequestAddress(for: bob, backUp: { true })

        XCTAssertEqual(lookedUp.withLock { $0 }, [AddressWallet.address(1), AddressWallet.address(1)])
        // Bob never got it here, so the payment is that of the contact who got it from the other phone.
        let carols = PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 0, address: AddressWallet.address(0))
        await store.mergeBackup([:], givenAddresses: [carol: [carols]], legacyPublicAddresses: [])
        let payer = await store.contact(forAddresses: [AddressWallet.address(0)])
        XCTAssertEqual(payer, carol)
    }

    func testAnUploadThatFailedAheadIsMadeAgainAtSend() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        await store.prepareRequestAddress(for: bob, backUp: { false })

        let atSend = Uploads()
        let sent = try await store.newRequestAddress(for: bob) { await atSend.upload() }

        XCTAssertEqual(sent, AddressWallet.address(0))
        let uploadsAtSend = await atSend.count
        XCTAssertEqual(uploadsAtSend, 1)
    }

    func testARequestGoesOutAfterTheTimeLimitWhileTheBackupServerDoesntAnswer() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        defer { gateContinuation.finish() }
        let unanswered = { () async -> Bool in
            for await _ in gate {}
            return false
        }
        await store.prepareRequestAddress(for: bob, backUp: unanswered)

        let prepared = try await store.newRequestAddress(for: bob, within: .milliseconds(50), backUp: unanswered)
        let madeAtSend = try await store.newRequestAddress(for: bob, within: .milliseconds(50), backUp: unanswered)

        XCTAssertEqual([prepared, madeAtSend], [AddressWallet.address(0), AddressWallet.address(1)])
    }

    func testLeavingWithoutSendingUsesUpNoAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        let uploads = Uploads()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        for _ in 0 ..< 3 {
            await store.prepareRequestAddress(for: bob, backUp: { await uploads.upload() })
        }
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertEqual(receive, AddressWallet.address(1), "Receive never offers it")
        let list = try await store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)

        // The app was closed in between, so whether a backup holds the address is no longer known.
        let relaunched = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        await relaunched.prepareRequestAddress(for: bob, backUp: { await uploads.upload() })
        let other = try await relaunched.newRequestAddress(for: carol) { true }
        let sent = try await relaunched.newRequestAddress(for: bob) { await uploads.upload() }

        XCTAssertEqual(sent, AddressWallet.address(0))
        XCTAssertFalse([sent, list].contains(other))
        let count = await uploads.count
        XCTAssertEqual(count, 2, "One for each launch")

        let again = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        let next = try await again.newRequestAddress(for: bob) { true }
        XCTAssertFalse([sent, list, other].contains(next), "Neither one sent nor a payment list's")
    }

    func testTwoRequestsSentAtOnceGetAnAddressEach() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        await store.prepareRequestAddress(for: bob, backUp: { true })

        async let first = store.newRequestAddress(for: bob) { true }
        async let second = store.newRequestAddress(for: bob) { true }
        let sent = try await [first, second]

        XCTAssertEqual(Set(sent), [AddressWallet.address(0), AddressWallet.address(1)])
    }

    func testARequestTakesOnlyAnAddressOfTheSelectedType() async throws {
        let defaults = try makeIsolatedDefaults()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        await store.prepareRequestAddress(for: bob, backUp: { true })

        defaults.set("taproot", forKey: "selectedAddressType")
        let taproot = try await store.newRequestAddress(for: bob) { true }
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        let segwit = try await store.newRequestAddress(for: bob) { true }

        XCTAssertEqual(taproot, AddressWallet.address(1, addressType: .taproot))
        XCTAssertEqual(segwit, AddressWallet.address(0))
    }

    func testAnAddressAnotherPhoneHasTooIsNotSent() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        await store.prepareRequestAddress(for: bob, backUp: { true })
        let carols = PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 0, address: AddressWallet.address(0))
        await store.mergeBackup(["nativeSegwit": 0], givenAddresses: [carol: [carols]], legacyPublicAddresses: [])

        // The backup made at the send merges what the other phone reserved meanwhile.
        let afterMerge = try await store.newRequestAddress(for: bob) {
            await store.mergeBackup(["nativeSegwit": 1], legacyPublicAddresses: [])
            return true
        }
        XCTAssertEqual(afterMerge, AddressWallet.address(2))
        let holder = await store.contact(forAddresses: [AddressWallet.address(0)])
        XCTAssertEqual(holder, carol)

        // Paid on the other phone before the two joined their records.
        await store.prepareRequestAddress(for: bob, backUp: { true })
        await wallet.use(AddressWallet.address(3))
        let afterPayment = try await store.newRequestAddress(for: bob) { true }
        XCTAssertEqual(afterPayment, AddressWallet.address(4))
    }

    func testAWipedWalletLeavesNoAddressForTheNextRequest() async throws {
        let store = StoreBox()
        var operations = AddressWallet().operations
        // As the same wallet restored without its backup: its addresses start over.
        operations.derive = { _, _ in .init(address: AddressWallet.address(0), index: 0) }
        let reservations = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        store.value = reservations
        await reservations.prepareRequestAddress(for: bob, backUp: { true })

        await reservations.clear()

        let atSend = Uploads()
        _ = try await reservations.newRequestAddress(for: bob) { await atSend.upload() }
        let uploadsAtSend = await atSend.count
        XCTAssertEqual(uploadsAtSend, 1, "The backup made before the wipe doesn't count")

        await reservations.clear()
        do {
            _ = try await reservations.newRequestAddress(for: bob) {
                await store.value?.clear()
                return true
            }
            XCTFail("The wiped wallet's request got an address")
        } catch is CancellationError {}
        let snapshot = await reservations.backupSnapshot()
        XCTAssertNil(snapshot, "The next wallet has nothing of it")

        await reservations.prepareRequestAddress(for: bob, isCurrent: { false }, backUp: { true })
        let afterWipe = await reservations.backupSnapshot()
        XCTAssertNil(afterWipe, "Nothing is made ahead once a wipe began")
    }

    func testAWipedWalletsRequestTakesNoAddressOfTheNextOne() async throws {
        let store = StoreBox()
        var operations = AddressWallet().operations
        operations.derive = { _, _ in .init(address: AddressWallet.address(0), index: 0) }
        let reservations = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        store.value = reservations
        let contact = bob

        do {
            _ = try await reservations.newRequestAddress(for: bob) {
                await store.value?.clear()
                // The same wallet restored, which makes the same address.
                await Task { await store.value?.prepareRequestAddress(for: contact, backUp: { true }) }.value
                return true
            }
            XCTFail("The wiped wallet's request took the next wallet's address")
        } catch is CancellationError {}

        let atSend = Uploads()
        let next = try await reservations.newRequestAddress(for: bob) { await atSend.upload() }
        XCTAssertEqual(next, AddressWallet.address(0))
        let uploadsAtSend = await atSend.count
        XCTAssertEqual(uploadsAtSend, 0, "Its own backup was made ahead")
    }

    func testAWipeEndsTheUploadOfAnAddress() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        defer { gateContinuation.finish() }
        let isEnded = OSAllocatedUnfairLock(initialState: false)
        await store.prepareRequestAddress(for: bob, backUp: {
            for await _ in gate {}
            isEnded.withLock { $0 = Task.isCancelled }
            return false
        })

        await store.clear()

        await eventually("the upload ended") { isEnded.withLock { $0 } }
    }

    func testAWipedWalletsFailedUploadLeavesTheNextOnesAlone() async throws {
        var operations = AddressWallet().operations
        operations.derive = { _, _ in .init(address: AddressWallet.address(0), index: 0) }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        let isEnded = OSAllocatedUnfairLock(initialState: false)
        await store.prepareRequestAddress(for: bob, backUp: {
            for await _ in gate {}
            isEnded.withLock { $0 = true }
            return false
        })
        // Another phone reserved the address too, so it is given up here before the wipe.
        await store.mergeBackup(["nativeSegwit": 0], legacyPublicAddresses: [])
        await store.clear()
        // The same wallet restored, which makes the same address.
        await store.prepareRequestAddress(for: bob, backUp: { true })
        gateContinuation.finish()
        await eventually("the wiped wallet's upload ended") { isEnded.withLock { $0 } }

        let atSend = Uploads()
        let sent = try await store.newRequestAddress(for: bob) { await atSend.upload() }

        XCTAssertEqual(sent, AddressWallet.address(0))
        let uploadsAtSend = await atSend.count
        XCTAssertEqual(uploadsAtSend, 0, "Its own backup was made ahead")
    }

    func testASendEndedDuringTheUploadLeavesTheAddressForTheNextRequest() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let contact = bob
        let sending = Task {
            try await store.newRequestAddress(for: contact) {
                enteredContinuation.yield()
                for await _ in gate {}
                return true
            }
        }
        for await _ in entered {
            break
        }
        sending.cancel()
        gateContinuation.finish()
        do {
            _ = try await sending.value
            XCTFail("A send that ended got an address")
        } catch is CancellationError {}

        let next = try await store.newRequestAddress(for: bob) { true }

        XCTAssertEqual(next, AddressWallet.address(0))
    }

    func testARequestMakesItsAddressWhenNoneCouldBeMadeAhead() async throws {
        let wallet = AddressWallet()
        let isRunning = OSAllocatedUnfairLock(initialState: false)
        var operations = wallet.operations
        operations.derive = { addressType, isCurrent in
            guard isRunning.withLock({ $0 }) else { throw URLError(.notConnectedToInternet) }
            return try await wallet.derive(addressType, isCurrent)
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        await store.prepareRequestAddress(for: bob, backUp: { true })
        isRunning.withLock { $0 = true }

        let uploads = Uploads()
        let sent = try await store.newRequestAddress(for: bob) { await uploads.upload() }

        XCTAssertEqual(sent, AddressWallet.address(0))
        let count = await uploads.count
        XCTAssertEqual(count, 1)
    }

    func testARequestWithoutBitcoinOnChainAsksForNoAddress() async throws {
        let endpoints = try await PaymentRequestEndpoints.build(
            sats: 1000, note: "", expiresAt: .distantFuture, rails: [.spending, .usdt],
            invoice: { _, _, _ in "lnbcrt1" },
            address: {
                XCTFail("No address is needed, so none is waited for")
                return ""
            },
            usdtAddress: { "0x1" }
        )

        XCTAssertEqual(endpoints.map(\.identifier), [PaykitBitcoin.lightningBolt11, PaykitUsdt.identifier])
    }

    func testTheTypeOfAnAddressShownInPublicBeforeStaysWatched() async throws {
        let taproot = "bcrt1ppublic"
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        await store.restoreBackup(nil, legacyPublicAddresses: [taproot])
        let reserved = await store.reservedAddressTypes()
        XCTAssertEqual(reserved, [.taproot])

        let known = await store.newlyReservedAddressTypes(in: [:], givenAddresses: [:], legacyPublicAddresses: [taproot])
        XCTAssertEqual(known, [], "One the user switched off since stays off")
        let merged = await store.newlyReservedAddressTypes(in: [:], givenAddresses: [:], legacyPublicAddresses: [taproot, "mpublic"])
        XCTAssertEqual(merged, [.legacy])
    }

    func testTheCaseOfALegacyAddressCountsThatOfASegwitAddressDoesNot() async throws {
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        await store.restoreBackup(nil, givenAddresses: [
            bob: [PaykitGivenAddress(addressType: "legacy", receiveIndex: 1, address: legacy)],
            carol: [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 1, address: "bcrt1qlist")],
        ])

        let exact = await store.contact(forAddresses: [legacy])
        let otherCase = await store.contact(forAddresses: [legacy.replacingOccurrences(of: "F", with: "f")])
        let segwit = await store.contact(forAddresses: ["BCRT1QLIST"])
        XCTAssertEqual(exact, bob)
        XCTAssertNil(otherCase)
        XCTAssertEqual(segwit, carol)
    }

    func testAMergeAsksForOneBackup() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        var changes = 0
        let observation = ReceiveAddressReservationStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { observation.cancel() }
        let given = [bob: [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 5, address: AddressWallet.address(5))]]

        for _ in 0 ..< 2 {
            await store.mergeBackup(["nativeSegwit": 7], givenAddresses: given, legacyPublicAddresses: ["bcrt1qpublic"])
        }

        XCTAssertEqual(changes, 1, "None when nothing is new")
        let (highest, kept) = await (store.backupSnapshot(), store.givenAddressesSnapshot())
        XCTAssertEqual(highest, ["nativeSegwit": 7])
        XCTAssertEqual(kept, given)
    }

    func testARequestNeverTakesTheAddressReceiveShows() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(AddressWallet.address(0), forKey: "onchainAddress")
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let request = try await store.newAddress(for: bob, addressType: .nativeSegwit)

        XCTAssertEqual(request, AddressWallet.address(1))
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), AddressWallet.address(0))
    }

    func testContactsAndListsNeverShareAnAddressAndReceiveNeverGetsOne() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        defaults.set(AddressWallet.address(2), forKey: "onchainAddress")
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        var changes = 0
        let observation = ReceiveAddressReservationStore.walletBackupDataChangedPublisher.sink { changes += 1 }

        var given: [String] = []
        for contact in [bob, carol, bob] {
            try await given.append(store.newAddress(for: contact, addressType: .nativeSegwit))
        }
        observation.cancel()
        try await given.append(store.newAddress(for: bob, addressType: .nativeSegwit))
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)

        XCTAssertGreaterThanOrEqual(changes, 3, "Each address given reaches the wallet backup")
        XCTAssertEqual(Set(given + [receive]).count, 5)
        XCTAssertFalse(given.contains(AddressWallet.address(2)), "The address Receive shows is never given to a contact")
        for address in given {
            let isUnavailable = await store.isUnavailableForReusableReceive(address: address)
            XCTAssertTrue(isUnavailable)
        }
        // The same after a restart.
        let reopened = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        let old = await reopened.contact(forAddresses: [given[0]])
        let current = await reopened.contact(forAddresses: [given[2]])
        let carols = await reopened.contact(forAddresses: [given[1]])
        XCTAssertEqual([old, current], [bob, bob], "A payment to an old list is still named")
        XCTAssertEqual(carols, carol)
        let requested = await reopened.contact(forAddresses: ["bcrt1qchange", given[3].uppercased()])
        XCTAssertEqual(requested, bob, "A payment to a request's address is named too")
        let both = await reopened.contact(forAddresses: [given[0], given[1]])
        XCTAssertNil(both, "A transaction paying two contacts' addresses names neither")
        let unknown = await reopened.contact(forAddresses: [receive])
        XCTAssertNil(unknown)
    }

    func testARestoreKeepsWhoGotWhichAddress() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        let first = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        let second = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        let third = try await store.newAddress(for: carol, addressType: .nativeSegwit)

        let restoredWallet = AddressWallet()
        let restored = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: restoredWallet.operations)
        try await restore(restored, from: backup(of: store))

        let listed = await restored.contact(forAddresses: [first])
        let requested = await restored.contact(forAddresses: [second])
        let carols = await restored.contact(forAddresses: [third])
        let next = try await restored.newAddress(for: carol, addressType: .nativeSegwit)
        XCTAssertEqual([listed, requested], [bob, bob])
        XCTAssertEqual(carols, carol)
        XCTAssertFalse([first, second, third].contains(next))
    }

    func testABackupOfThreeTwoGivesOnlyTheHighestIndexAndReleasesNothing() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        let given = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        let threeTwo = Data(#"{"version":1,"createdAt":1,"transfers":[],"privatePaykitHighestReservedReceiveIndexByAddressType":{"nativeSegwit":7}}"#
            .utf8)

        try await restore(store, from: threeTwo)

        let highest = await store.backupSnapshot()
        let holder = await store.contact(forAddresses: [given])
        let next = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        XCTAssertEqual(highest, ["nativeSegwit": 7])
        XCTAssertEqual(holder, bob, "An older backup never makes the wallet forget who got an address")
        XCTAssertEqual(next, AddressWallet.address(8))
    }

    func testARestoredRecordJoinsTheOneOnTheDevice() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0], given: [bob: [["addressType": "nativeSegwit", "receiveIndex": 0], given(1)]])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        let backedUp = [
            // The same key as another version could write it, with an address this device has yet to work out.
            String(bob.dropFirst("pubky".count)): [given(0), given(2), given(1)], "unreadable": [given(9)],
        ]

        try await restore(store, from: JSONSerialization.data(withJSONObject: [
            "version": 1, "createdAt": 1, "transfers": [], "paykitGivenAddresses": backedUp,
        ] as [String: Any]))

        let snapshot = await store.givenAddressesSnapshot()
        let highest = await store.backupSnapshot()
        let entries = [UInt32(0), 1, 2].map { index in
            PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: index, address: AddressWallet.address(index))
        }
        XCTAssertEqual(snapshot?[bob], entries)
        XCTAssertEqual(snapshot?["unreadable"]?.map(\.receiveIndex), [9], "An address someone got is never forgotten")
        XCTAssertEqual(highest, ["nativeSegwit": 9], "The records alone reserve their addresses")
    }

    func testAnAddressFarPastTheGapLimitIsRevealedAfterARestore() async throws {
        let revealed = Revealed()
        var operations = AddressWallet().operations
        operations.reveal = { addressType, index, _ in await revealed.add("\(addressType.stringValue) \(index)") }
        let defaults = try makeIsolatedDefaults()
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        defaults.set("nativeSegwit", forKey: "addressTypesToMonitor")
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: operations)

        try await restore(store, from: JSONSerialization.data(withJSONObject: [
            "version": 1, "createdAt": 1, "transfers": [], "paykitGivenAddresses": [bob: [given(3), given(57)]],
        ] as [String: Any]))
        await store.revealReserved()

        let reveals = await revealed.all
        XCTAssertEqual(reveals, ["nativeSegwit 57"])
    }

    func testMoneyThatHasToGetOutTakesAnAddressPastTheReservedOnes() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0, 1])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)

        let address = try await store.nextSavingsAddress {
            XCTFail("The reservations gave an address")
            return "next"
        }

        XCTAssertEqual(address, AddressWallet.address(2))
    }

    func testAnAddressOwnMoneyWentToIsNoContactsOnThisPhoneNorTheOther() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(AddressWallet.address(0), forKey: "onchainAddress")
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        var changes = 0
        let observation = ReceiveAddressReservationStore.walletBackupDataChangedPublisher.sink { changes += 1 }

        let own = try await store.nextSavingsAddress()
        observation.cancel()

        XCTAssertEqual(own, AddressWallet.address(1), "Receive shows the first one")
        XCTAssertGreaterThan(changes, 0, "The other phone learns of it from the backup")
        let highest = await store.backupSnapshot()
        let given = await store.givenAddressesSnapshot()
        let contact = await store.contact(forAddresses: [own])
        XCTAssertEqual(highest, ["nativeSegwit": 1])
        XCTAssertNil(given)
        XCTAssertNil(contact, "The wallet's own money shows a contact's name")
        let listed = try await store.newAddress(for: bob)
        XCTAssertEqual(listed, AddressWallet.address(2))

        // The other phone's node has given out nothing yet.
        let other = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        await other.mergeBackup(highest ?? [:], legacyPublicAddresses: [])
        let listedThere = try await other.newAddress(for: carol)
        XCTAssertEqual(listedThere, AddressWallet.address(2))
    }

    func testMoneyThatHasToGetOutNeitherFailsNorWaitsForTheReservations() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0, 1])
        var failing = AddressWallet().operations
        failing.reveal = { _, _, _ in throw AppError(message: "unreadable", debugMessage: nil) }
        let (held, release) = AsyncStream<Void>.makeStream()
        var stuck = AddressWallet().operations
        // Ignores the cancellation, as a call into the node does.
        stuck.reveal = { _, _, _ in await Task.detached { for await _ in held {} }.value }

        let afterFailure = try await ReceiveAddressReservationStore(defaults: defaults, operations: failing).nextSavingsAddress { "next" }
        let afterTimeout = try await ReceiveAddressReservationStore(defaults: defaults, operations: stuck)
            .nextSavingsAddress(within: .milliseconds(50)) { "next" }
        release.finish()

        XCTAssertEqual(afterFailure, "next")
        XCTAssertEqual(afterTimeout, "next")
        let highest = await ReceiveAddressReservationStore(defaults: defaults, operations: failing).backupSnapshot()
        XCTAssertEqual(highest, ["nativeSegwit": 1])
    }

    func testTheOtherPhonesRecordOfWhoGotAnAddressReservesItByItself() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(AddressWallet.address(3), forKey: "onchainAddress")
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)

        await store.mergeBackup(
            ["nativeSegwit": 1], givenAddresses: [carol: [PaykitGivenAddress(
                addressType: "nativeSegwit", receiveIndex: 3, address: AddressWallet.address(3)
            )]], legacyPublicAddresses: []
        )

        XCTAssertNil(defaults.string(forKey: "onchainAddress"), "Receive still shows Carol's address")
        let next = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        XCTAssertEqual(next, AddressWallet.address(4))
        let highest = await store.backupSnapshot()
        XCTAssertEqual(highest, ["nativeSegwit": 4])
    }

    func testAnAddressIsTheContactsAloneUntilTheOtherPhonesReservationsReachIt() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let addresses = try await giveThree(to: bob, by: store)
        var held = await areHeld(addresses, by: bob, in: store, isBackedUp: false)
        XCTAssertEqual(held, [true, true, true])
        held = await areHeld(addresses, by: carol, in: store, isBackedUp: false)
        XCTAssertEqual(held, [false, false, false])

        await store.mergeBackup(["nativeSegwit": 0], legacyPublicAddresses: [addresses[2]])

        held = await areHeld(addresses, by: bob, in: store, isBackedUp: false)
        XCTAssertEqual(held, [false, true, false])
    }

    func testAGivenOrPublishedAddressIsComparedAsEverywhere() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let addresses = try await giveThree(to: bob, by: store).map { $0.uppercased() }
        var held = await areHeld(addresses, by: bob, in: store, isBackedUp: true)
        XCTAssertEqual(held, [true, true, true])

        await store.mergeBackup([:], legacyPublicAddresses: [addresses[2]])

        held = await areHeld(addresses.map { $0.lowercased() }, by: bob, in: store, isBackedUp: true)
        XCTAssertEqual(held, [true, true, false])
        for address in addresses {
            let isUnavailable = await store.isUnavailableForReusableReceive(address: address)
            XCTAssertTrue(isUnavailable, address)
        }
    }

    func testABackedUpAddressIsTheContactsAloneUntilTheOtherPhoneGaveItToAnother() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let addresses = try await giveThree(to: bob, by: store)
        // The other phone counts the addresses it joined among its own.
        await store.mergeBackup(["nativeSegwit": 2], legacyPublicAddresses: [])
        var held = await areHeld(addresses, by: bob, in: store, isBackedUp: true)
        XCTAssertEqual(held, [true, true, true])

        // Its type and index alone tell that it is the same address.
        let carols = PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 1)
        await store.mergeBackup(["nativeSegwit": 2], givenAddresses: [carol: [carols]], legacyPublicAddresses: [addresses[2]])

        held = await areHeld(addresses, by: bob, in: store, isBackedUp: true)
        XCTAssertEqual(held, [true, false, false])
    }

    func testAnAddressWhoseListNeverWentOutIsOnlyTheOtherPhonesOnceThatReservedItToo() async throws {
        let defaults = try makeIsolatedDefaults()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        var unsent: [String] = []
        for _ in 0 ..< 3 {
            try await unsent.append(store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true))
        }
        let sent = try await store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)
        let isSending = await store.startSending(sent, to: bob, isBackedUp: false)
        XCTAssertTrue(isSending)
        let request = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        let beyond = try await store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)

        // As after a relaunch. The other phone took all but the last: the first for Carol, the second for Bob too, the third
        // for the wallet's own money.
        let relaunched = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        await relaunched.mergeBackup(["nativeSegwit": 4], givenAddresses: [
            carol: [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 0, address: unsent[0])],
            bob: [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 1, address: unsent[1])],
        ], legacyPublicAddresses: [])

        var holders: [String?] = []
        for address in unsent + [sent, request, beyond] {
            await holders.append(relaunched.contact(forAddresses: [address]))
        }
        XCTAssertEqual(holders, [carol, bob, nil, bob, bob, bob])
        let goesOut = await relaunched.startSending(unsent[2], to: bob, isBackedUp: true)
        XCTAssertFalse(goesOut)
        let highest = await relaunched.backupSnapshot()
        XCTAssertEqual(highest, ["nativeSegwit": 5], "No address becomes free again")

        // The other phone's list with the second may be with Bob, so a copy without it changes nothing.
        await relaunched.mergeBackup(["nativeSegwit": 4], legacyPublicAddresses: [])
        let holder = await relaunched.contact(forAddresses: [unsent[1]])
        XCTAssertEqual(holder, bob)
    }

    func testAnAddressWhoseListNeverWentOutIsNoContactsOnceTheOtherPhonesBackupNamesItAsPublished() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let unsent = try await store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)
        let sent = try await store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)
        let isSending = await store.startSending(sent, to: bob, isBackedUp: false)
        XCTAssertTrue(isSending)

        // Published by an earlier version, without a reserved index that reaches them.
        await store.mergeBackup([:], legacyPublicAddresses: [unsent, sent])

        let given = await store.givenAddressesSnapshot()
        XCTAssertEqual(given, [bob: [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 1, address: sent)]])
        let holder = await store.contact(forAddresses: [unsent])
        XCTAssertNil(holder)
        let highest = await store.backupSnapshot()
        XCTAssertEqual(highest, ["nativeSegwit": 1], "No address becomes free again")
    }

    func testAnAddressWhoseListNeverWentOutIsComparedAsEverywhere() async throws {
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: AddressWallet().operations)
        let unsent = try await store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)
        let sent = try await store.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)
        let isSending = await store.startSending(sent.uppercased(), to: bob, isBackedUp: false)
        XCTAssertTrue(isSending)

        await store.mergeBackup([:], legacyPublicAddresses: [unsent.uppercased(), sent.uppercased()])

        let given = await store.givenAddressesSnapshot()
        XCTAssertEqual(given, [bob: [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 1, address: sent)]])
    }

    private func giveThree(to contact: String, by store: ReceiveAddressReservationStore) async throws -> [String] {
        var addresses: [String] = []
        for _ in 0 ..< 3 {
            try await addresses.append(store.newAddress(for: contact, addressType: .nativeSegwit))
        }
        return addresses
    }

    private func areHeld(
        _ addresses: [String], by contact: String, in store: ReceiveAddressReservationStore, isBackedUp: Bool
    ) async -> [Bool] {
        var held: [Bool] = []
        for address in addresses {
            await held.append(store.isHeld(address, onlyBy: contact, isBackedUp: isBackedUp))
        }
        return held
    }

    func testAnAddressForAnUnreadableContactIsRefusedBeforeOneIsTaken() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)

        do {
            _ = try await store.newAddress(for: "bob", addressType: .nativeSegwit)
            XCTFail("An address nobody could be credited for is not given out")
        } catch {}

        let derived = await wallet.derivedCount
        XCTAssertEqual(derived, 0)
    }

    func testAWipeWhileAnAddressIsTakenKeepsItOutOfTheNextWallet() async throws {
        let wallet = AddressWallet()
        let wiped = expectation(description: "wiped")
        let store = StoreBox()
        var operations = wallet.operations
        operations.derive = { addressType, isCurrent in
            await store.value?.clear()
            wiped.fulfill()
            return try await wallet.derive(addressType, isCurrent)
        }
        let reservations = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        store.value = reservations

        do {
            _ = try await reservations.newAddress(for: bob, addressType: .nativeSegwit)
            XCTFail("The wiped wallet's address went out")
        } catch {}

        await fulfillment(of: [wiped], timeout: 1)
        let snapshot = await reservations.backupSnapshot()
        let holder = await reservations.contact(forAddresses: [AddressWallet.address(0)])
        XCTAssertNil(snapshot)
        XCTAssertNil(holder)
    }

    func testAnAddressTwoContactsHoldNamesNeither() async throws {
        let defaults = try makeIsolatedDefaults()
        // Two phones on one wallet gave index 1 to different contacts before their records joined.
        try seedLedger(defaults, reservedIndexes: [0, 1], given: [
            bob: [given(0), given(1)], carol: [["addressType": "nativeSegwit", "receiveIndex": 1]],
        ])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)

        let shared = await store.contact(forAddresses: [AddressWallet.address(1)])
        let own = await store.contact(forAddresses: [AddressWallet.address(0)])

        XCTAssertNil(shared)
        XCTAssertEqual(own, bob)
    }

    func testThreeTwosContactAddressesAreReadAndWorkedOutOnce() async throws {
        let defaults = try makeIsolatedDefaults()
        // As 3.2 kept them: indexes only, the current one of a contact also on its own.
        try seedLedger(
            defaults, reservedIndexes: [0, 1, 2],
            current: [bob: ["addressType": "nativeSegwit", "receiveIndex": 1], carol: ["addressType": "nativeSegwit", "receiveIndex": 2]],
            given: [bob: [["addressType": "nativeSegwit", "receiveIndex": 0], ["addressType": "nativeSegwit", "receiveIndex": 1]]]
        )
        let resolved = ResolvedIndexes()
        var operations = AddressWallet().operations
        operations.resolve = { addressType, index in
            await resolved.add(index)
            return AddressWallet.address(index, addressType: addressType)
        }
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: operations)

        let old = await store.contact(forAddresses: [AddressWallet.address(0)])
        let current = await store.contact(forAddresses: [AddressWallet.address(2)])
        let next = try await store.newAddress(for: bob, addressType: .nativeSegwit)

        XCTAssertEqual(old, bob)
        XCTAssertEqual(current, carol, "An address 3.2 kept only as the current one is still the contact's")
        XCTAssertFalse((0 ... 2).map { AddressWallet.address($0) }.contains(next), "An address 3.2 gave never goes into a new list")
        let indexes = await resolved.take()
        XCTAssertEqual(indexes.sorted(), [0, 1, 2])
    }

    func testAnAddressTheNodeCantWorkOutLeavesTheOthersKnown() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0, 1], given: [bob: [["addressType": "taproot", "receiveIndex": 0], given(1)]])
        var operations = AddressWallet().operations
        operations.resolve = { _, _ in throw URLError(.notConnectedToInternet) }
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: operations)

        let contact = await store.contact(forAddresses: [AddressWallet.address(1)])

        XCTAssertEqual(contact, bob)
    }

    func testThousandsOfGivenAddressesAreCheckedWithoutWorkingThemOut() async throws {
        let defaults = try makeIsolatedDefaults()
        let count: UInt32 = 2000
        let contacts = (0 ..< 50).map { "pubky" + String(repeating: "y", count: 50) + String(Array("ybndrfg8ejkmcpqxot1uwisza345h769")[$0 % 32])
            + ($0 < 32 ? "y" : "b")
        }
        try seedLedger(
            defaults, reservedIndexes: Array(0 ..< count),
            given: Dictionary(grouping: 0 ..< count) { contacts[Int($0) % contacts.count] }.mapValues { $0.map { given($0) } }
        )
        defaults.set(AddressWallet.address(count + 5), forKey: "onchainAddress")
        let resolved = ResolvedIndexes()
        let wallet = AddressWallet()
        var operations = wallet.operations
        operations.resolve = { addressType, index in
            await resolved.add(index)
            return AddressWallet.address(index, addressType: addressType)
        }
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: operations)

        let next = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        let isUnavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(1234))
        let holder = await store.contact(forAddresses: [AddressWallet.address(1234)])

        XCTAssertEqual(next, AddressWallet.address(count))
        XCTAssertTrue(isUnavailable)
        XCTAssertEqual(holder, contacts[1234 % contacts.count])
        let indexes = await resolved.take()
        XCTAssertEqual(indexes, [], "Each check compares the text kept")
    }

    func testEveryMonitoredTypeIsRevealedUpToItsHighestReservedAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        defaults.set("nativeSegwit,taproot", forKey: "addressTypesToMonitor")
        let revealed = Revealed()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in AddressWallet.address(index, addressType: addressType) },
            reveal: { addressType, index, _ in await revealed.add("\(addressType.stringValue) \(index)") }
        ))
        await store.restoreBackup(["taproot": 7, "legacy": 3, "nativeSegwit": 2])

        await store.revealReserved()

        let reveals = await revealed.all
        XCTAssertEqual(reveals.sorted(), ["nativeSegwit 2", "taproot 7"], "A type the wallet doesn't monitor stays as it is")
    }

    func testAWipeDuringTheRevealStopsItBeforeTheNextType() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        defaults.set("nativeSegwit,taproot", forKey: "addressTypesToMonitor")
        let revealed = Revealed()
        let holder = StoreHolder()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in AddressWallet.address(index, addressType: addressType) },
            reveal: { addressType, index, isCurrent in
                await revealed.add("\(addressType.stringValue) \(index)")
                await holder.store?.clear()
                XCTAssertFalse(isCurrent(), "The wiped wallet's reveal is no longer current")
            }
        ))
        holder.store = store
        await store.restoreBackup(["taproot": 7, "nativeSegwit": 2])

        await store.revealReserved()

        let reveals = await revealed.all
        XCTAssertEqual(reveals.count, 1, "Nothing more is revealed once the wallet was wiped")
    }

    func testAWipeWhileAnOldAddressIsWorkedOutKeepsTheOthersOutOfTheNextWallet() async throws {
        let holder = StoreHolder()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: .init(
            resolve: { addressType, index in
                guard index == 2 else { return AddressWallet.address(index, addressType: addressType) }
                await holder.store?.clear()
                await holder.store?.restoreBackup(
                    nil, givenAddresses: ["next": [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 1)]]
                )
                throw URLError(.notConnectedToInternet)
            },
            reveal: { _, _, _ in }
        ))
        holder.store = store
        await store.restoreBackup(nil, givenAddresses: ["contact": [1, 2].map { PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: $0) }])

        _ = await store.contact(forAddresses: [])

        let given = await store.givenAddressesSnapshot()
        XCTAssertEqual(given?.keys.sorted(), ["next"])
        XCTAssertEqual(given?["next"]?.map(\.address), [nil], "The wiped wallet's address isn't the next one's")
    }

    func testTheReservedCheckWalksTheRestoredCeilingAndExplicitIndexesOnceEach() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [1, 2, 4], restoredCeiling: 2)
        let resolved = ResolvedIndexes()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in
                await resolved.add(index)
                return AddressWallet.address(index, addressType: addressType)
            },
            reveal: { _, _, _ in }
        ))

        let freeUnavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(3))
        let freeWalk = await resolved.take()
        let underCeiling = await store.isUnavailableForReusableReceive(address: AddressWallet.address(1))
        let explicitAbove = await store.isUnavailableForReusableReceive(address: AddressWallet.address(4))

        XCTAssertFalse(freeUnavailable)
        XCTAssertEqual(freeWalk, [0, 1, 2, 4], "The ceiling's range, then only the explicit indexes above it")
        XCTAssertTrue(underCeiling)
        XCTAssertTrue(explicitAbove)
    }

    func testACallerCancelledDuringTheWalkNeverCallsTheAddressFree() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [], restoredCeiling: 0)
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in
                enteredContinuation.yield()
                try? await Task.sleep(for: .seconds(30))
                return AddressWallet.address(index, addressType: addressType)
            },
            reveal: { _, _, _ in }
        ))

        let check = Task { await store.isUnavailableForReusableReceive(address: AddressWallet.address(7)) }
        for await _ in entered {
            break
        }
        check.cancel()
        let unavailable = await check.value

        XCTAssertTrue(unavailable, "Cancelled in the last resolve, the address still counts as unavailable")
    }

    func testAReservedIndexThatCantBeResolvedNeverLetsTheAddressCountAsFree() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [3])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { _, _ in throw URLError(.notConnectedToInternet) },
            reveal: { _, _, _ in }
        ))

        let unavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(7))

        XCTAssertTrue(unavailable, "A stopped node can't say which address is reserved, so none is offered")
    }

    func testOlderBackupCannotReleaseKnownPublicExclusions() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0, 1])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        defaults.set([AddressWallet.address(8)], forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey)
        let originalFloor = await store.backupSnapshot()
        for incoming in [nil, ["nativeSegwit": UInt32(0)]] {
            defaults.set(AddressWallet.address(0), forKey: "onchainAddress")
            await store.restoreBackup(incoming, legacyPublicAddresses: [AddressWallet.address(9)])
            let retainedFloor = await store.backupSnapshot()
            let retainedLegacy = await store.legacyPublicAddressesSnapshot()
            XCTAssertEqual(retainedFloor, originalFloor)
            XCTAssertEqual(retainedLegacy, [AddressWallet.address(8), AddressWallet.address(9)])
            XCTAssertNil(defaults.string(forKey: "onchainAddress"))
        }
        await store.restoreBackup(nil)
        let wallet = AddressWallet()
        let restarted = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        let receive = try await restarted.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertFalse([AddressWallet.address(0), AddressWallet.address(1)].contains(receive))
        let retainedLegacy = await restarted.legacyPublicAddressesSnapshot()
        XCTAssertEqual(retainedLegacy, [AddressWallet.address(8), AddressWallet.address(9)])
    }

    func testLegacyPublicAddressIsExcludedFromReceive() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        await store.restoreBackup(nil, legacyPublicAddresses: [AddressWallet.address(0)])

        let unavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(0))
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertTrue(unavailable)
        XCTAssertEqual(receive, AddressWallet.address(1))
        let floor = await store.backupSnapshot()
        XCTAssertEqual(floor, ["nativeSegwit": 0], "The skipped legacy index is kept in the backup floor")
        let legacy = await store.legacyPublicAddressesSnapshot()
        XCTAssertEqual(legacy, [AddressWallet.address(0)])
    }

    func testExistingPaykitLedgerRemainsCompatible() async throws {
        let defaults = try makeIsolatedDefaults()
        let oldLedger: [String: Any] = [
            "version": 1,
            "reservedReceiveIndexesByAddressType": ["nativeSegwit": [0]],
            "contactAssignments": [bob: ["addressType": "nativeSegwit", "receiveIndex": 0]],
            "contactAssignmentHistory": [:],
            "restoredReservedReceiveIndexCeilingsByAddressType": [:],
            "publicAssignments": ["pubky" + String(repeating: "y", count: 52): ["addressType": "nativeSegwit", "receiveIndex": 0]],
        ]
        try defaults.set(JSONSerialization.data(withJSONObject: oldLedger), forKey: "privatePaykitAddressReservations")
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let unavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(0))
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        let snapshot = await store.backupSnapshot()
        XCTAssertTrue(unavailable)
        XCTAssertNotEqual(receive, AddressWallet.address(0))
        XCTAssertEqual(snapshot, ["nativeSegwit": 0])
    }

    func testALedgerThisVersionCantReadStaysAndNobodyGetsAnAddress() async throws {
        let newer: [String: Any] = [
            "version": 2,
            "reservedReceiveIndexesByAddressType": ["nativeSegwit": [3]],
            "contactAssignments": [:],
            "contactAssignmentHistory": [:],
            "restoredReservedReceiveIndexCeilingsByAddressType": [:],
        ]
        for stored in try [JSONSerialization.data(withJSONObject: newer), Data("unreadable".utf8)] {
            let defaults = try makeIsolatedDefaults()
            defaults.set(stored, forKey: "privatePaykitAddressReservations")
            defaults.set(AddressWallet.address(7), forKey: "onchainAddress")
            let wallet = AddressWallet()
            let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

            await store.mergeBackup(["nativeSegwit": 9], givenAddresses: [:], legacyPublicAddresses: [AddressWallet.address(9)])
            let refused: [() async throws -> String] = [
                { try await store.newAddress(for: self.bob, addressType: .nativeSegwit, isForList: true) },
                { try await store.newRequestAddress(for: self.bob) { true } },
                { try await store.publicAddress(for: self.carol, addressType: .nativeSegwit) },
            ]
            for take in refused {
                do {
                    let address = try await take()
                    XCTFail("Someone may hold \(address) already")
                } catch {}
            }
            do {
                try await store.requireReadableForBackup()
                XCTFail("A wallet backup would carry none of the reservations")
            } catch {}

            XCTAssertEqual(defaults.data(forKey: "privatePaykitAddressReservations"), stored)
            XCTAssertEqual(defaults.string(forKey: "onchainAddress"), AddressWallet.address(7), "Nothing of the other phone's backup was taken")

            // The wallet's own money and Receive go on.
            _ = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
            _ = try await store.nextSavingsAddress()
            XCTAssertEqual(defaults.data(forKey: "privatePaykitAddressReservations"), stored)

            await store.restoreBackup(["nativeSegwit": 4])
            let address = try await store.newAddress(for: bob, addressType: .nativeSegwit)
            XCTAssertNotEqual(defaults.data(forKey: "privatePaykitAddressReservations"), stored, "A restore replaces it")
            XCTAssertFalse((0 ... 4).map { AddressWallet.address($0) }.contains(address))
        }
    }

    func testClearReleasesReservationsAndLegacyAddresses() async throws {
        let defaults = try makeIsolatedDefaults()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        let given = try await store.newAddress(for: bob, addressType: .nativeSegwit)
        await store.restoreBackup(nil, legacyPublicAddresses: [AddressWallet.address(3)])

        await store.clear()

        let contact = await store.contact(forAddresses: [given])
        XCTAssertNil(contact)

        let snapshot = await store.backupSnapshot()
        let legacy = await store.legacyPublicAddressesSnapshot()
        XCTAssertNil(snapshot)
        XCTAssertNil(legacy)
        XCTAssertNil(defaults.data(forKey: "privatePaykitAddressReservations"))
    }

    func testReservationChangesMarkTheWalletBackup() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        defaults.set([AddressWallet.address(0)], forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey)
        var changes = 0
        let observation = ReceiveAddressReservationStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { observation.cancel() }

        _ = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertGreaterThanOrEqual(changes, 1, "Reserving a skipped legacy address changes the wallet backup")

        let changesBeforeClear = changes
        await store.clear()
        XCTAssertGreaterThan(changes, changesBeforeClear, "Releasing reservations changes the wallet backup")
    }

    func testThePublicAddressStaysUntilUsedAndNeverComesBackToReceive() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        defaults.set(AddressWallet.address(0), forKey: "onchainAddress")
        await wallet.reveal(0)
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let first = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        let again = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        XCTAssertEqual(first, AddressWallet.address(1), "The cached Receive address is never published")
        XCTAssertEqual(again, first)
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        let unavailable = await store.isUnavailableForReusableReceive(address: first)
        XCTAssertNotEqual(receive, first)
        XCTAssertTrue(unavailable)

        await wallet.use(first)
        let rotated = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        XCTAssertNotEqual(rotated, first)
        let kept = try await store.publicAddress(for: bob, addressType: .taproot) { _ in true }
        XCTAssertEqual(kept, rotated, "A new Receive type leaves a monitored public address in place")
        let switched = try await store.publicAddress(for: bob, addressType: .taproot) { $0 != .nativeSegwit }
        XCTAssertEqual(switched, AddressWallet.address(4, addressType: .taproot))
        let snapshot = await store.backupSnapshot()
        XCTAssertEqual(snapshot?["nativeSegwit"], 3)
    }

    func testTheSelectedTypesPublicAddressStaysThoughItIsOutOfTheMonitoredList() async throws {
        let defaults = try makeIsolatedDefaults()
        // As a restore can leave it: the node monitors the selected type, which the list leaves out.
        defaults.set("taproot", forKey: "selectedAddressType")
        defaults.set("nativeSegwit", forKey: "addressTypesToMonitor")
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let first = try await store.publicAddress(for: bob)
        let again = try await store.publicAddress(for: bob)

        XCTAssertEqual(again, first, "An unused address of the selected type is kept, not replaced at each sync")
    }

    func testANewPublicAddressSkipsOneAlreadyUsed() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        // Restored history the wallet's sync has not reached yet.
        await wallet.use(AddressWallet.address(0))

        let published = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }

        XCTAssertEqual(published, AddressWallet.address(1))
    }

    func testReceiveSkipsAnAddressAlreadyUsed() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        // Restored history the wallet's sync has not reached yet.
        await wallet.use(AddressWallet.address(0))

        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)

        XCTAssertEqual(receive, AddressWallet.address(1))
    }

    func testRotatedPublicAddressesStayOutOfReceiveAfterABackupRestore() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        let first = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        await wallet.use(first)
        let second = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        let snapshot = await store.backupSnapshot()

        let restoredWallet = AddressWallet()
        let restored = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: restoredWallet.operations)
        await restored.restoreBackup(snapshot)
        let receive = try await restored.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: restoredWallet.derive)
        XCTAssertFalse([first, second].contains(receive))
    }

    func testAPublicAddressForACallerNoLongerCurrentIsNeitherDerivedNorKept() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)

        do {
            _ = try await store.publicAddress(for: bob, addressType: .nativeSegwit, isMonitored: { _ in true }, isCurrent: { false })
            XCTFail("A caller no longer current gets no address")
        } catch is CancellationError {}
        let snapshot = await store.backupSnapshot()
        XCTAssertNil(snapshot?["nativeSegwit"])
        let derived = await wallet.derivedCount
        XCTAssertEqual(derived, 0, "Nothing was derived for a caller no longer current")
    }

    func testAClearWhileThePublicAddressResolvesKeepsNothingOfIt() async throws {
        let wallet = AddressWallet()
        var operations = wallet.operations
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        let derive = operations.derive
        operations.derive = { addressType, isCurrent in
            enteredContinuation.yield()
            for await _ in gate {
                break
            }
            return try await derive(addressType, isCurrent)
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        let resolving = Task { try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true } }
        for await _ in entered {
            break
        }

        await store.clear()
        gateContinuation.yield()

        do {
            _ = try await resolving.value
            XCTFail("An address resolved across a clear is not kept")
        } catch is CancellationError {}
        let snapshot = await store.backupSnapshot()
        XCTAssertNil(snapshot?["nativeSegwit"])
    }

    func testAPublicAddressAnotherPhoneReservedMeanwhileIsSkipped() async throws {
        let wallet = AddressWallet()
        var operations = wallet.operations
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        operations.isUsed = { address in
            if address == AddressWallet.address(0) {
                enteredContinuation.yield()
                for await _ in gate {
                    break
                }
            }
            return false
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        let resolving = Task { try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true } }
        for await _ in entered {
            break
        }

        await store.mergeBackup(["nativeSegwit": 2], legacyPublicAddresses: [])
        gateContinuation.yield()

        let published = try await resolving.value
        XCTAssertEqual(published, AddressWallet.address(3), "The other phone may have handed out every address up to its highest")
    }

    func testAFailedUsageLookupNeitherRotatesNorReleasesThePublicAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        var operations = wallet.operations
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: operations)
        let first = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }

        operations.isUsed = { _ in throw URLError(.notConnectedToInternet) }
        let failing = ReceiveAddressReservationStore(defaults: defaults, operations: operations)
        do {
            _ = try await failing.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
            XCTFail("A failed lookup throws")
        } catch {}

        let again = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        let unavailable = await failing.isUnavailableForReusableReceive(address: first)
        XCTAssertEqual(again, first)
        XCTAssertTrue(unavailable)
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    }

    /// The Paykit part of `store`'s wallet backup, as `BackupService` writes it.
    private func backup(of store: ReceiveAddressReservationStore) async throws -> Data {
        let highest = await store.backupSnapshot()
        let given = await store.givenAddressesSnapshot()
        return try JSONEncoder().encode(WalletBackupV1(
            version: 1, createdAt: 1, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil,
            privatePaykitHighestReservedReceiveIndexByAddressType: highest, paykitGivenAddresses: given
        ))
    }

    private func restore(_ store: ReceiveAddressReservationStore, from backup: Data) async throws {
        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: backup)
        await store.restoreBackup(
            payload.privatePaykitHighestReservedReceiveIndexByAddressType, givenAddresses: payload.paykitGivenAddresses,
            legacyPublicAddresses: payload.publicPaykitLegacyAddresses
        )
    }

    private func given(_ index: UInt32) -> [String: Any] {
        ["addressType": "nativeSegwit", "receiveIndex": index, "address": AddressWallet.address(index)]
    }

    private func seedLedger(
        _ defaults: UserDefaults, reservedIndexes: [UInt32], restoredCeiling: UInt32? = nil,
        current: [String: [String: Any]] = [:], given: [String: [[String: Any]]] = [:]
    ) throws {
        let ledger: [String: Any] = [
            "version": 1,
            "reservedReceiveIndexesByAddressType": ["nativeSegwit": reservedIndexes],
            "contactAssignments": current,
            "contactAssignmentHistory": given,
            "restoredReservedReceiveIndexCeilingsByAddressType": restoredCeiling.map { ["nativeSegwit": $0] } ?? [:],
        ]
        try defaults.set(JSONSerialization.data(withJSONObject: ledger), forKey: "privatePaykitAddressReservations")
    }

    private final class StoreBox: @unchecked Sendable {
        var value: ReceiveAddressReservationStore?
    }

    private actor Uploads {
        private(set) var count = 0

        func upload() -> Bool {
            count += 1
            return true
        }
    }

    private actor Revealed {
        private(set) var all: [String] = []

        func add(_ reveal: String) {
            all.append(reveal)
        }
    }

    private actor ResolvedIndexes {
        private var indexes: [UInt32] = []

        func add(_ index: UInt32) {
            indexes.append(index)
        }

        func take() -> [UInt32] {
            defer { indexes = [] }
            return indexes
        }
    }

    /// Derives addresses the way LDK does: a reveal moves the next index past it.
    private actor AddressWallet {
        private var nextIndex: UInt32 = 0
        private var used: Set<String> = []
        private(set) var derivedCount = 0

        nonisolated var operations: ReceiveAddressReservationStore.AddressOperations {
            .init(
                resolve: { addressType, index in Self.address(index, addressType: addressType) },
                reveal: { _, index, _ in await self.reveal(index) },
                isUsed: { await self.isUsed($0) },
                derive: derive
            )
        }

        func use(_ address: String) {
            used.insert(address)
        }

        func isUsed(_ address: String) -> Bool {
            used.contains(address)
        }

        nonisolated var derive: ReceiveAddressReservationStore.Derive {
            { addressType, _ in await self.next(addressType: addressType) }
        }

        static func address(_ index: UInt32, addressType: LDKNode.AddressType = .nativeSegwit) -> String {
            let isMainnet = Env.network == .bitcoin
            let prefix: String = switch addressType {
            case .legacy: isMainnet ? "1" : "m"
            case .nestedSegwit: isMainnet ? "3" : "2"
            case .nativeSegwit: isMainnet ? "bc1q" : "bcrt1q"
            case .taproot: isMainnet ? "bc1p" : "bcrt1p"
            }
            return "\(prefix)reserved\(index)"
        }

        func next(addressType: LDKNode.AddressType) -> Bitkit.LightningService.AddressDerivationInfo {
            derivedCount += 1
            defer { nextIndex += 1 }
            return .init(address: Self.address(nextIndex, addressType: addressType), index: nextIndex)
        }

        func reveal(_ index: UInt32) {
            nextIndex = max(nextIndex, index + 1)
        }
    }
}
