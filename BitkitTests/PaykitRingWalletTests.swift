@testable import Bitkit
import Paykit
import XCTest

final class PaykitRingWalletTests: XCTestCase {
    private static let pubky = "pubky" + String(repeating: "y", count: 52)
    private static let otherPubky = "pubky" + String(repeating: "b", count: 52)

    func testOnlyAnEnrollmentRingApprovedForThePubkyOpens() {
        let approved = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: Self.pubky, scopes: "pay",
            ringSession: "session"
        )
        func opens(_ marker: PaykitEnrollmentState?, databaseExists: Bool = true) -> Bool {
            PaykitRingWallet.enrollment(of: Self.pubky, marker: marker, databaseExists: databaseExists, scopes: "pay") != nil
        }
        func changed(_ change: (inout PaykitEnrollmentState) -> Void) -> PaykitEnrollmentState {
            var marker = approved
            change(&marker)
            return marker
        }

        XCTAssertTrue(opens(approved))
        XCTAssertTrue(opens(changed { ($0.ringSession, $0.ringSessionEnded) = (nil, true) }), "Its identity signed out since")
        XCTAssertFalse(opens(nil))
        XCTAssertFalse(opens(approved, databaseExists: false))
        XCTAssertFalse(opens(changed { $0.identity = Self.otherPubky }))
        XCTAssertFalse(opens(changed { $0.scopes = "other" }))
        XCTAssertFalse(opens(changed { $0.appId = nil }))
        XCTAssertFalse(opens(changed { $0.ringSession = nil }), "An enrollment Bitkit approved itself")
    }

    /// The key is asked for when Ring's session has ended.
    func testAWalletOpensWithTheKeyOfTheReferenceItsOpenBeganWith() async throws {
        let marker = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: Self.pubky,
            scopes: PaykitSdkEnrollmentSteps.scopes.recordKey, ringSessionEnded: true
        )
        var asked: [String?] = []

        let opened = try await PaykitRingWallet.open(
            pubky: Self.pubky, adopted: (SharedPubkyKeychain.ringSourceApp, Self.pubky), attempt: PaykitOpenAttempt(), marker: { marker },
            databaseExists: { true }, heldKey: {
                asked.append($0?.pubky)
                return nil
            }
        )

        XCTAssertNil(opened)
        XCTAssertEqual(asked, [Self.pubky], "Not the one linked by now")
    }

    func testOnlyTheWalletOfNoIdentityOrTheSameOneIsReplaced() throws {
        struct Unreadable: Error {}
        let bare = String(Self.pubky.dropFirst(5))
        func mayTake(adopted: String?, hasStoredIdentity: Bool) throws -> Bool {
            try PaykitRingWallet.mayTakeWallet(
                for: Self.pubky, adopted: adopted.map { (SharedPubkyKeychain.ringSourceApp, $0) }, hasStoredIdentity: { hasStoredIdentity }
            )
        }

        XCTAssertTrue(try mayTake(adopted: nil, hasStoredIdentity: false))
        XCTAssertTrue(try mayTake(adopted: bare, hasStoredIdentity: true))
        XCTAssertFalse(try mayTake(adopted: nil, hasStoredIdentity: true), "An identity made in Bitkit")
        XCTAssertFalse(try mayTake(adopted: Self.otherPubky, hasStoredIdentity: true))
        XCTAssertThrowsError(try PaykitRingWallet.mayTakeWallet(for: Self.pubky, adopted: nil, hasStoredIdentity: { throw Unreadable() }))
    }

    /// The real calls up to the link Ring opens with, which need no network. An enrollment asks for what Paykit names.
    func testPaykitMakesTheLinkRingOpensWith() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-ring-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let enrollment = try WalletEnrollment(store: PaykitWalletStore(directory: directory))
        let (reference, secret) = (Data(repeating: 1, count: 16), Data(repeating: 2, count: 32))
        let clientKey = try XCTUnwrap(Data(base64Encoded: "UI2W2HTLVkgUMdGM+13Lkvv14DPnjLzDPsmkglnAJOE="))
        let capabilities = try await enrollment.beginEnrollment(reference: reference, scopes: PaykitSdkEnrollmentSteps.scopes).capabilities
        func prepare(_ capabilities: String) async throws -> Data {
            try await enrollment.prepareEnrollment(
                reference: reference, clientId: PubkySessionService.clientID, clientKey: clientKey, capabilities: capabilities,
                authSecret: secret, scopes: PaykitSdkEnrollmentSteps.scopes
            ).signedRequest
        }

        var grant = URLComponents()
        grant.scheme = "pubkyauth"
        grant.host = "signin_grant"
        grant.queryItems = [
            .init(name: "caps", value: capabilities), .init(name: "relay", value: "https://httprelay.pubky.app/inbox"),
            .init(name: "cid", value: PubkySessionService.clientID), .init(
                name: "cpk",
                value: "kng3psdw3pmrofbt4ggxszqm1m79mabuh6gm3o363g1ersqyruoo"
            ),
            .init(name: "secret", value: secret.base64EncodedString().replacingOccurrences(of: "=", with: "")),
        ]
        let link = try await dispatchAuthUrl(grantUrl: XCTUnwrap(grant.string), signedRequest: prepare(capabilities), dispatchOrigin: nil)

        let url = try XCTUnwrap(PaykitRingLink.request(authUrl: link, pubky: Self.pubky, nonce: "n"))
        XCTAssertTrue(url.absoluteString.hasPrefix("pubkyring://pubkyauth://signin_grant?"))

        // What Ring's link adds to a shop's would land in its fragment, the pubky included, so Paykit's refusal has to hold.
        func parseAsShop(_ url: String) throws -> PubkyAuthRequest {
            try PubkyAuthRequest.parse(url: url) { read in
                var request = try readAppRequest(link: read)
                request.scopes = [.requestLabel(label: "shop-1"), .settlements, .contacts]
                return request
            }
        }
        XCTAssertNotNil(try parseAsShop(link).shop)
        for fragment in ["#", "#a", "#&spk=b"] {
            XCTAssertThrowsError(try parseAsShop(link + fragment), fragment) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .unsupportedAppRequest, fragment)
            }
        }
    }

    func testOnlyAnApprovedStoreReplacesTheOldOne() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-ring-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (pending, storage) = (root.appendingPathComponent("pending"), root.appendingPathComponent("paykit"))
        for (directory, content) in [(pending, "new"), (storage, "old")] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: directory.appendingPathComponent("file"))
        }

        let lists = PaykitContactListFile(url: root.appendingPathComponent("contact-lists.json"))
        var removals = 0
        func adopt() throws {
            try PaykitRingWallet.adoptStore(from: pending, to: storage, lists: lists, storeRemoved: { removals += 1 })
        }

        try adopt()
        XCTAssertEqual(removals, 1, "What was paid from the old store no longer holds back the new one's requests")
        XCTAssertEqual(try Data(contentsOf: storage.appendingPathComponent("file")), Data("new".utf8))
        XCTAssertFalse(fileManager.fileExists(atPath: pending.path))

        XCTAssertThrowsError(try adopt(), "There is no store to install")
        XCTAssertEqual(try Data(contentsOf: storage.appendingPathComponent("file")), Data("new".utf8))
        XCTAssertEqual(removals, 1)
    }

    func testASignInIsInstalledOnceItsStoreIsTheWallets() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-ring-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (pending, storage) = (root.appendingPathComponent("pending"), root.appendingPathComponent("paykit"))
        let state = PaykitRingSignInState(
            pubky: Self.pubky, reference: Data([1]), appId: Data([2]), returnNonce: "n", openedAt: Date(), capabilities: "",
            clientKey: Data(), clientSecretKey: "", authSecret: Data(), link: ""
        )
        func isInstalled(appId: Data = Data([2]), session: String = "session") -> Bool {
            let marker = PaykitEnrollmentState(
                reference: Data([1]), clientKey: Data(), authSecret: Data(), appId: appId, identity: Self.pubky,
                scopes: PaykitSdkEnrollmentSteps.scopes.recordKey, ringSession: session
            )
            return PaykitRingWallet.isInstalled(state, session: "session", marker: marker, pending: pending, storage: storage)
        }

        XCTAssertFalse(isInstalled(), "No store")
        try fileManager.createDirectory(at: storage, withIntermediateDirectories: true)
        try Data().write(to: PaykitWalletStore.databaseUrl(in: storage))
        XCTAssertTrue(isInstalled())
        XCTAssertFalse(isInstalled(appId: Data([3])))
        XCTAssertFalse(isInstalled(session: "other"))
        try fileManager.createDirectory(at: pending, withIntermediateDirectories: true)
        XCTAssertFalse(isInstalled(), "The marker is saved, but the store is still the old one")
    }

    func testAnApprovalGoesOnOnlyWithTheRecordsOfItsOwnPubky() async throws {
        let keys: [KeychainEntryType] = [.paykitEnrollment, .paykitWalletBackup]
        let saved = try keys.map { try ($0, Keychain.load(key: $0)) }
        addTeardownBlock {
            try await PaykitWalletService.shared.wipe()
            for (key, data) in saved {
                if let data {
                    try Keychain.upsert(key: key, data: data)
                } else {
                    try Keychain.delete(key: key)
                }
            }
        }
        let (fileManager, pending) = (FileManager.default, PaykitRingWallet.pendingStorage)
        let requests = PaykitSentRequestFile.live.url.lastPathComponent
        let removedStore = PaykitRingRemoval.endedStorage.appendingPathComponent(Data([4]).hex)
        func marker(of pubky: String, appId: UInt8, removed: Bool = false) -> PaykitEnrollmentState {
            PaykitEnrollmentState(
                reference: Data([appId]), clientKey: Data(), authSecret: Data(), appId: Data([appId]), identity: pubky,
                scopes: PaykitSdkEnrollmentSteps.scopes.recordKey, ringSession: "session", removedAppId: removed ? Data([appId]) : nil
            )
        }

        for (pubky, isOwn) in [(Self.pubky, true), (Self.otherPubky, false)] {
            try await PaykitWalletService.shared.wipe()
            for directory in [Env.paykitStorage, pending] {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data("{}".utf8).write(to: Env.paykitStorage.appendingPathComponent(requests))
            try KeychainPaykitEnrollmentStateStore().save(marker(of: Self.pubky, appId: 4, removed: true))

            try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(marker(of: pubky, appId: 5))

            XCTAssertEqual(fileManager.fileExists(atPath: pending.appendingPathComponent(requests).path), isOwn, pubky)
            XCTAssertTrue(fileManager.fileExists(atPath: removedStore.appendingPathComponent(requests).path), pubky)
            XCTAssertFalse(fileManager.fileExists(atPath: Env.paykitStorage.path), pubky)
        }
    }

    func testAnApprovalForgetsTheRemovalsThatCouldntBeWrittenDownForAnotherPubkyOnly() throws {
        try isolatePaykitStorage()
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup, .paykitSession)
        let automatic = PaykitAutomaticPayments.shared
        addTeardownBlock { automatic.forgetRemovals() }
        let (fileManager, contact) = (FileManager.default, Data(repeating: 7, count: 32))
        func marker(of pubky: String, appId: UInt8) -> PaykitEnrollmentState {
            PaykitEnrollmentState(
                reference: Data([appId]), clientKey: Data(), authSecret: Data(), appId: Data([appId]), identity: pubky,
                scopes: PaykitSdkEnrollmentSteps.scopes.recordKey, ringSession: "session"
            )
        }
        for (pubky, isOwn) in [(Self.pubky, true), (Self.otherPubky, false)] {
            try fileManager.createDirectory(at: Env.paykitStorage, withIntermediateDirectories: true)
            try KeychainPaykitEnrollmentStateStore().save(marker(of: Self.pubky, appId: 4))
            try fileManager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: Env.paykitStorage.path)
            XCTAssertThrowsError(try automatic.noteGone(contact))
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Env.paykitStorage.path)

            try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(marker(of: pubky, appId: 5))

            // Any change of the file notes what is still to be noted.
            automatic.noteEnd(of: Data([1]))
            let gone = try PaykitStateFile<PaykitAutomaticPaymentState>.live.load().goneAtMs?[contact.hex]
            XCTAssertEqual(gone != nil, isOwn, pubky)
            for directory in [Env.paykitStorage, PaykitRingWallet.pendingStorage, PaykitRingRemoval.endedStorage] {
                try? fileManager.removeItem(at: directory)
            }
        }
    }

    /// Bitkit enrolled it itself before Ring took over, or a sign-in left open was approved after all. Its identity still lists it.
    func testAnApprovalGoesOnWithWhatAnAppThatWasNotRemovedLeft() async throws {
        let keys: [KeychainEntryType] = [.paykitEnrollment, .paykitWalletBackup, .paykitSession]
        let saved = try keys.map { try ($0, Keychain.load(key: $0)) }
        addTeardownBlock {
            try await PaykitWalletService.shared.wipe()
            for (key, data) in saved {
                if let data {
                    try Keychain.upsert(key: key, data: data)
                } else {
                    try Keychain.delete(key: key)
                }
            }
        }
        let (fileManager, pending) = (FileManager.default, PaykitRingWallet.pendingStorage)
        func file(_ live: URL) -> URL {
            pending.appendingPathComponent(live.lastPathComponent)
        }
        var unfinished = PaykitMethodAttempt(
            attemptId: "unfinished", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1,
            state: .submitting
        )
        unfinished.paysFor = PaykitIncomingRequest.ID(request: RequestId(payee: Data([1]), requestHash: Data([0xAB]))).journalKey
        let calls = PaykitRingSignInCalls.live(closeWallet: { _ in })

        for isStoreDamaged in [false, true] {
            try await PaykitWalletService.shared.wipe()
            for directory in [Env.paykitStorage, pending] {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try PaykitMethodJournalFile.live.save([unfinished])
            try PaykitSentRequestFile.live.save([PaykitSentRequest(
                id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
                requestHash: Data([1]), status: .requested, appId: Data([4])
            )])
            var old = try PaykitEnrollmentState.fresh(identity: Self.pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            old.appId = isStoreDamaged ? nil : Data([4])
            old.replaced = isStoreDamaged ? .init(reference: Data([9]), appId: Data([4])) : nil
            old.isSignedElsewhere = true
            try KeychainPaykitEnrollmentStateStore().save(old)
            try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
            var next = try PaykitEnrollmentState.fresh(identity: Self.pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            next.appId = Data([5])
            next.ringSession = "session"
            next.awaitsStore = true

            // A sign-in that goes on after Bitkit was closed comes here again.
            for start in 1 ... 2 {
                try calls.saveEnrollment(next)

                XCTAssertEqual(try PaykitMethodJournalFile(url: file(PaykitMethodJournalFile.live.url)).load(), [unfinished])
                XCTAssertEqual(PaykitPaymentChecks(url: file(PaykitPaymentChecks.live.url)).all().map(\.requestHash), [Data([0xAB])])
                let requests = try PaykitSentRequestFile(url: file(PaykitSentRequestFile.live.url)).load()
                XCTAssertEqual(requests.map(\.status), [.requested])
                XCTAssertEqual(requests.first?.appId, nil, "The next app would end those of another one")
                XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load(), next)
                if start == 1 {
                    XCTAssertNil(try Keychain.loadString(key: .paykitSession), "It belongs to the app before")
                    try Keychain.upsert(key: .paykitSession, data: Data("next".utf8))
                } else {
                    XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "next")
                }
            }
            try calls.adoptStore()
            XCTAssertEqual(try PaykitMethodJournalFile.live.load(), [unfinished])
        }
    }

    /// Bitkit was closed, or failed for a moment, before the store of the new app moved in.
    func testAnApprovalThatEndsBeforeItsStoreMovedInLeavesTheNextOneWhatBitkitKeeps() async throws {
        try isolatePaykitStorage()
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup, .paykitSession, .paykitRingSignIn)
        let (fileManager, pending) = (FileManager.default, PaykitRingWallet.pendingStorage)
        let store = KeychainPaykitEnrollmentStateStore()
        func marker(_ appId: UInt8) -> PaykitEnrollmentState {
            PaykitEnrollmentState(
                reference: Data([appId]), clientKey: Data(), authSecret: Data(), appId: Data([appId]), identity: Self.pubky,
                scopes: PaykitSdkEnrollmentSteps.scopes.recordKey, ringSession: "session", awaitsStore: true
            )
        }
        func setWritable(_ isWritable: Bool) throws {
            try fileManager.setAttributes([.posixPermissions: isWritable ? 0o700 : 0o500], ofItemAtPath: Env.paykitStorage.path)
        }
        addTeardownBlock { try? setWritable(true) }
        var unfinished = PaykitMethodAttempt(
            attemptId: "unfinished", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1,
            state: .submitting
        )
        unfinished.paysFor = PaykitIncomingRequest.ID(request: RequestId(payee: Data([1]), requestHash: Data([0xAB]))).journalKey
        let approved = PaykitRingSignInState(
            pubky: Self.pubky, reference: Data([5]), appId: Data([5]), returnNonce: "n", openedAt: Date(timeIntervalSince1970: 1),
            capabilities: "", clientKey: Data(), clientSecretKey: "", authSecret: Data(), link: "",
            step: .accepted(session: "session", receipt: .init(progress: Data()))
        )
        var isStanding = false
        var whileRevoking: () async -> Void = {}
        var calls = PaykitRingSignInCalls.live(closeWallet: { try $0() })
        calls.begin = { _ in throw WalletError.Closed }
        calls.mayTakeWallet = { _ in true }
        calls.isStanding = { _, _ in isStanding }
        calls.keepEnd = { try await PaykitWalletService.keepEndedApproval(for: $0) { _ in } }
        calls.install = { _, _ in }
        calls.revoke = { _ in await whileRevoking() }
        calls.acknowledge = { _, _ in .complete }

        let asks: (PaykitRingSignIn) async throws -> Void = { signIn in
            let ending = await signIn.resume()?.ending
            XCTAssertEqual(ending, .failed)
        }
        let hears: (PaykitRingSignIn) async throws -> Void = { signIn in
            await signIn.end(appId: Data([5]))
            XCTAssertTrue(try PaykitRingRemoval.keep(appId: Data([5]), adopted: (SharedPubkyKeychain.ringSourceApp, Self.pubky)))
        }
        let signsOut: (PaykitRingSignIn) async throws -> Void = { await $0.stop() }
        let signsOutMeanwhile: (PaykitRingSignIn) async throws -> Void = { signIn in
            whileRevoking = { await signIn.stop() }
            try await hears(signIn)
        }
        let isClosed: (PaykitRingSignIn) async throws -> Void = { signIn in
            try calls.deleteState()
            let isIn = try await signIn.bringStore(of: XCTUnwrap(store.load()), attempt: PaykitOpenAttempt())
            XCTAssertTrue(isIn)
            XCTAssertFalse(fileManager.fileExists(atPath: pending.path))
            XCTAssertNil(try store.load()?.awaitsStore)
            XCTAssertEqual(try PaykitMethodJournalFile.live.load(), [unfinished])
        }
        let cannotForget: (PaykitRingSignIn) async throws -> Void = { _ in
            var stuck = calls
            stuck.deleteState = { throw KeychainError.failedToDelete }
            try await hears(PaykitRingSignIn(calls: stuck))
        }

        let cases: [(name: String, named: UInt8, canMove: Bool, removed: UInt8?, end: (PaykitRingSignIn) async throws -> Void)] = [
            ("The sign-in asks", 5, true, 5, asks),
            ("The sign-in asks, and the move fails", 5, false, 5, asks),
            ("The session tells", 5, true, 5, hears),
            ("The session tells, and the move fails", 5, false, 5, hears),
            ("The session tells, and the sign-in stays saved", 5, true, 5, cannotForget),
            ("A sign-out while the session ends", 5, true, 5, signsOutMeanwhile),
            ("A sign-out, and the move fails", 5, false, nil, signsOut),
            ("Bitkit is closed while the sign-in ends", 5, true, nil, isClosed),
            ("The marker names the app before", 4, true, 4, asks),
        ]
        for (name, named, canMove, removed, end) in cases {
            (isStanding, whileRevoking) = (false, {})
            for directory in [Env.paykitStorage, pending, PaykitRingRemoval.endedStorage] {
                try? fileManager.removeItem(at: directory)
            }
            for directory in [Env.paykitStorage, pending] {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try PaykitMethodJournalFile.live.save([unfinished])
            var before = marker(4)
            before.awaitsStore = nil
            try store.save(before)
            try calls.saveState(approved)
            if named == 5 {
                try calls.saveEnrollment(marker(5))
            }
            if !canMove {
                // What can't be deleted there keeps the store out.
                try fileManager.createDirectory(at: Env.paykitStorage, withIntermediateDirectories: true)
                try Data().write(to: Env.paykitStorage.appendingPathComponent("file"))
                try setWritable(false)
                XCTAssertThrowsError(try calls.adoptStore(), name)
            }

            try await end(PaykitRingSignIn(calls: calls))

            if !canMove {
                let other = await PaykitRingSignIn(calls: calls).signIn(pubky: Self.otherPubky)
                XCTAssertEqual(other, .failed, name)
                XCTAssertTrue(fileManager.fileExists(atPath: pending.path), "\(name): it still waits")
                try setWritable(true)
            }
            // Ring removes an app without ending its session where the homeserver can't be reached.
            isStanding = true
            let resumed = await PaykitRingSignIn(calls: calls).resume()
            XCTAssertNotEqual(resumed?.ending, .signedIn, "\(name): the app came back")
            XCTAssertEqual(try store.load()?.removedAppId, removed.map { Data([$0]) }, name)
            XCTAssertNil(try calls.loadState(), name)

            _ = await PaykitRingSignIn(calls: calls).signIn(pubky: Self.pubky)
            XCTAssertFalse(fileManager.fileExists(atPath: pending.path), name)
            try fileManager.createDirectory(at: pending, withIntermediateDirectories: true)
            try calls.saveEnrollment(marker(6))
            try calls.adoptStore()

            XCTAssertEqual(try PaykitMethodJournalFile.live.load(), [unfinished], name)
            XCTAssertEqual(PaykitPaymentChecks.live.all().map(\.requestHash), [Data([0xAB])], "\(name): left to the user to check")
        }
    }

    func testNothingInMemoryOutlivesARemovedApprovalsStore() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-ring-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (pending, storage) = (root.appendingPathComponent("pending"), root.appendingPathComponent("paykit"))
        for directory in [pending, storage] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let removed = PaykitEnrollmentState(
            reference: Data([4]), clientKey: Data(), authSecret: Data(), appId: Data([4]), identity: Self.pubky,
            scopes: PaykitSdkEnrollmentSteps.scopes.recordKey, ringSession: "session", removedAppId: Data([4])
        )
        // As the marker's save does right before.
        try PaykitRingRemoval.setStoreAside(of: removed, storage: storage, ended: root.appendingPathComponent("ended"))
        XCTAssertFalse(fileManager.fileExists(atPath: storage.path))
        let lists = PaykitContactListFile(url: root.appendingPathComponent("contact-lists.json"))
        var removals = 0

        try PaykitRingWallet.adoptStore(from: pending, to: storage, lists: lists, storeRemoved: { removals += 1 })

        XCTAssertEqual(removals, 1)
    }

    func testAWipeFailsWhileTheStoreOfASignInIsLeft() async throws {
        let fileManager = FileManager.default
        let pending = PaykitRingWallet.pendingStorage
        try fileManager.createDirectory(at: pending, withIntermediateDirectories: true)
        try Data().write(to: pending.appendingPathComponent("file"))
        try fileManager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: pending.path)

        do {
            try await PaykitWalletService.shared.wipe()
            XCTFail("A store that can't be deleted must fail the wipe")
        } catch {}

        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pending.path)
        try await PaykitWalletService.shared.wipe()
        XCTAssertFalse(fileManager.fileExists(atPath: pending.path))
    }

    func testTheApprovedStoreStartsWithoutTheOldOnesPaymentLists() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-ring-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (pending, storage) = (root.appendingPathComponent("pending"), root.appendingPathComponent("paykit"))
        try fileManager.createDirectory(at: pending, withIntermediateDirectories: true)
        let lists = PaykitContactListFile(url: storage.appendingPathComponent("contact-lists.json"))
        try lists.update { $0.lists["alice"] = PaykitContactListRecords.List(address: "bcrt1qlist1", invoice: nil, usdtAddress: nil, madeAt: 1) }

        try PaykitRingWallet.adoptStore(from: pending, to: storage, lists: lists, storeRemoved: {})

        XCTAssertEqual(try lists.load(), PaykitContactListRecords())
    }
}
