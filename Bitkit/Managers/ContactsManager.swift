import Combine
import Foundation
import os
import enum Paykit.WalletError

private let pubkyPrefix = "pubky"

private func ensurePubkyPrefix(_ key: String) -> String {
    key.hasPrefix(pubkyPrefix) ? key : "\(pubkyPrefix)\(key)"
}

enum AddContactValidationResult: Equatable {
    case empty
    case existingContact
    case invalidKey
    case ownKey
    case valid(normalizedKey: String)

    var localizedMessage: String? {
        switch self {
        case .empty, .valid:
            nil
        case .existingContact:
            t("contacts__add_error_existing")
        case .invalidKey:
            t("contacts__add_error_invalid_key")
        case .ownKey:
            t("contacts__add_error_self")
        }
    }
}

func resolveAddContactValidation(
    input: String,
    ownPublicKey: String?,
    existingContacts: [PubkyContact] = []
) -> AddContactValidationResult {
    let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)

    guard !trimmedInput.isEmpty else {
        return .empty
    }

    if PubkyPublicKeyFormat.matches(trimmedInput, ownPublicKey) {
        return .ownKey
    }

    guard let normalizedKey = PubkyPublicKeyFormat.normalized(trimmedInput) else {
        return .invalidKey
    }

    if existingContacts.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, normalizedKey) }) {
        return .existingContact
    }

    return .valid(normalizedKey: normalizedKey)
}

enum ContactsManagerError: LocalizedError {
    case invalidPublicKey
    case cannotAddYourself
    case alreadyExists

    var errorDescription: String? {
        switch self {
        case .invalidPublicKey:
            return t("contacts__add_error_invalid_key")
        case .cannotAddYourself:
            return t("contacts__add_error_self")
        case .alreadyExists:
            return t("contacts__add_error_existing")
        }
    }
}

// MARK: - PubkyContact

// swiftformat:disable:next redundantSendable
struct PubkyContact: Identifiable, Hashable, Sendable {
    let id: String
    let publicKey: String
    let profile: PubkyProfile

    static func == (lhs: PubkyContact, rhs: PubkyContact) -> Bool {
        lhs.publicKey == rhs.publicKey
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(publicKey)
    }

    /// What a row shows of the contact. `==` compares only the key, so a view that keeps a contact keeps this beside it:
    /// SwiftUI then redraws the view when the name or avatar changes.
    struct Look: Equatable {
        let name: String
        let imageUrl: String?
    }

    var look: Look {
        Look(name: displayName, imageUrl: profile.imageUrl)
    }

    var displayName: String {
        profile.name
    }

    init(publicKey: String, profile: PubkyProfile) {
        id = publicKey
        self.publicKey = publicKey
        self.profile = profile
    }
}

/// The fields an edit on a contact's edit screen saves.
struct ContactEdit {
    let name: String
    let bio: String
    let imageUrl: String?
    let links: [PubkyProfileLink]
    let tags: [String]
    /// A photo just picked, which takes the place of `imageUrl`.
    var photo: Data?
}

// MARK: - ContactsManager

/// What a load reads for: the owner's key and the sign-in it was asked for.
private struct ContactsLoadRequest {
    let publicKey: String
    let signIn: AnyHashable
}

/// How one load ended. A load whose sign-in ended applies nothing and leaves the last load's error in place.
private enum ContactsLoadResult {
    case loaded
    case failed(Error)
    case dropped
}

/// Membership lives on the Paykit wallet's Dispatch allow list, through `PaykitContactsHost`. Profiles come from
/// pubky.app; an edit stays in the app, by identity, and backups carry it.
@MainActor
class ContactsManager: ObservableObject {
    /// How long a contact profile resolved in this session is shown without being looked up again.
    nonisolated static let contactProfileFreshness: TimeInterval = 10 * 60
    /// Shortest time between two contact list updates of a background profile refresh.
    nonisolated static let contactRefreshBatchWindow: Duration = .milliseconds(300)
    /// How long a contact's public files may take before a payment can be requested from it without them.
    nonisolated static let paymentRequestReachTimeout: Duration = .seconds(5)
    private nonisolated static let maxConcurrentReachChecks = 8

    private var contactsRevision = 0
    /// The manager's one contacts loader: callers ask for a load and wait for it, but never own one. A reset ends the
    /// loader's epoch, which drops whatever its running load reads and ends every wait.
    private var loader: Task<Void, Never>?
    private var loaderEpoch = 0
    private var requestedLoad = 0
    private var completedLoad = 0
    private var completedLoadError: Error?
    private var latestLoadRequest: ContactsLoadRequest?
    /// Sent whenever a load completes, the loader stops or a reset comes, so each waiting caller checks its turn again.
    private let loadSignal = CurrentValueSubject<Void, Never>(())
    private let shopContactImporter: ShopContactImporter
    let legacyPaykitImport: LegacyPaykitImport
    private let legacyContactsTakenOver: (String) async -> Void
    /// The names Bitkit 3.2 had for the owner's contacts, shown for those without an edit or a public name.
    private var legacyNames: [String: String] = [:]
    private var isApplyingProfileRefresh = false
    private var profileRefresh: ContactProfileRefresh?
    private var profileRefreshCount = 0
    /// Each contact's lookup started by a screen, under an id its result is checked against, so the result of a lookup that
    /// was ended never lands.
    private var pendingProfileLookups: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    /// The last tag change queued for each contact, which the next one for that contact waits for. Forgotten on a reset
    /// or owner change, so a change for the next session never waits behind one from the session before.
    private var tagChanges: [String: Task<Void, Error>] = [:]
    /// Profiles resolved this session for the owner's contacts, shown in place of the key placeholder while a load
    /// refreshes, each with the time it was resolved.
    private var resolvedProfiles: [String: ResolvedContactProfile] = [:]
    private var resolvedProfilesOwner: String?
    private var resolvedProfilesGeneration = 0
    /// Contacts removed in this session and not added back, so an edit or tag change still queued for one writes
    /// nothing back.
    private var removedContactKeys: Set<String> = []
    /// How many times each contact was removed in this session. An edit or tag change is written only while the
    /// count is the one it started with, so one queued before a removal writes nothing even once the contact is added back.
    private var contactRemovals: [String: Int] = [:]
    private let contactsHost: any PaykitContactsHost
    private let contactPhotos: ContactPhotos
    private let deletedContacts: DeletedContacts
    /// Told as a deletion of the contact begins and once it ended.
    private let contactLeaving: (_ publicKey: String, _ isUnderWay: Bool) -> Void
    /// Has the open wallet say whether another phone goes on with it.
    private let askForPause: () async -> Void
    /// How long a screen waits for a change of a contact.
    private let answerWait: PaykitAnswerWait
    private let contactEdits = ContactEdits()
    private let rememberedContacts = RememberedContacts()
    /// Those of the open wallet's identity, read once for `shownContact`.
    private var lastSeen: (owner: String, contacts: [String: PubkyContact])?
    /// Whose contacts the list holds, nil until the wallet told who is on it.
    private var listOwner: String?
    private let fetchFollows: @Sendable (String) async throws -> [String]
    private let fetchRemoteProfile: @Sendable (String) async throws -> PubkyProfile?
    private let hasDispatchApp: @Sendable (String) async throws -> Bool
    private let currentIdentity: @Sendable () async -> String?
    private let currentDate: @Sendable () -> Date
    private let walletStarts: PaykitWalletStarts
    private let openWalletIdentity: () -> String?
    /// The sign-in in force now, nil while none is or one is changing. The loader's one check: a load applies only while
    /// the sign-in it was asked for is still this one.
    private let currentSignIn: @MainActor () -> AnyHashable?
    private let isPaykitUIEnabled: () -> Bool
    private var usdtContactsChange: AnyCancellable?

    init(
        contactsHost: any PaykitContactsHost = PaykitWalletContacts.shared,
        contactPhotos: ContactPhotos = .shared,
        deletedContacts: DeletedContacts = DeletedContacts(),
        contactLeaving: @escaping (_ publicKey: String, _ isUnderWay: Bool) -> Void = {
            guard let peer = try? PaykitWalletContacts.peer($0) else { return }
            PaykitAutomaticPayments.shared.noteLeaving(peer, isUnderWay: $1)
        },
        askForPause: @escaping () async -> Void = { await PaykitWalletService.shared.askForPause() },
        answerWait: PaykitAnswerWait = PaykitAnswerWait(),
        fetchFollows: @escaping @Sendable (String) async throws -> [String] = { try await PubkyService.getContacts(publicKey: $0) },
        fetchRemoteProfile: @escaping @Sendable (String) async throws -> PubkyProfile? = ContactsManager.fetchRemoteContactProfile,
        hasDispatchApp: @escaping @Sendable (String) async throws -> Bool = { try await PubkyService.hasDispatchApp(publicKey: $0) },
        // Also the pubky that waits for Ring without a session: what Bitkit keeps about contacts on this phone needs none.
        currentIdentity: @escaping @Sendable () async -> String? = {
            if let publicKey = await PubkyService.currentPublicKey() {
                return publicKey
            }
            return await PaykitSessionRefusal.waitingPubky()
        },
        currentDate: @escaping @Sendable () -> Date = { Date() },
        shopContactImporter: ShopContactImporter? = nil,
        legacyPaykitImport: LegacyPaykitImport? = nil,
        legacyContactsTakenOver: @escaping (String) async -> Void = { await PaykitWalletRequests.shared.legacyContactsTakenOver(for: $0) },
        walletStarts: PaykitWalletStarts? = nil,
        openWalletIdentity: @escaping () -> String? = { PaykitWalletService.openWalletIdentity },
        currentSignIn: @escaping @MainActor () -> AnyHashable? = { "previews" },
        isPaykitUIEnabled: @escaping () -> Bool = { PaykitFeatureFlags.isUIEnabled },
        importLookupTimeout: Duration = .seconds(10)
    ) {
        self.importLookupTimeout = importLookupTimeout
        self.currentSignIn = currentSignIn
        self.isPaykitUIEnabled = isPaykitUIEnabled
        self.walletStarts = walletStarts ?? .shared
        self.openWalletIdentity = openWalletIdentity
        self.contactsHost = contactsHost
        self.contactPhotos = contactPhotos
        self.deletedContacts = deletedContacts
        self.contactLeaving = contactLeaving
        self.askForPause = askForPause
        self.answerWait = answerWait
        self.fetchFollows = fetchFollows
        self.fetchRemoteProfile = fetchRemoteProfile
        self.hasDispatchApp = hasDispatchApp
        self.currentIdentity = currentIdentity
        self.currentDate = currentDate
        self.shopContactImporter = shopContactImporter
            ?? ShopContactImporter(saveContacts: ShopContactImporter.saveContacts(to: contactsHost, deleted: deletedContacts))
        self.legacyPaykitImport = legacyPaykitImport ?? LegacyPaykitImport(deleted: deletedContacts)
        self.legacyContactsTakenOver = legacyContactsTakenOver
        // A USDT transfer carries no contact, so the views that name one have to be told when it is saved.
        usdtContactsChange = PaykitUsdtContacts.changed.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.objectWillChange.send() }
    }

    /// Profile refreshes replace rows without counting as a change to the saved contacts.
    @Published var contacts: [PubkyContact] = [] {
        didSet {
            rememberContacts()
            guard !isApplyingProfileRefresh else { return }
            contactsRevision += 1
            forgetPaymentRequestReach(of: Set(oldValue.map(\.publicKey)).subtracting(contacts.map(\.publicKey)))
            // A contact added or imported here is checked at once, not only after the next load.
            if isPaykitUIEnabled(), Set(contacts.map(\.publicKey)) != Set(oldValue.map(\.publicKey)) {
                refreshPaymentRequestReach()
            }
        }
    }

    /// The extension needs only the names of this session's contacts.
    func pushNames(of identity: String) -> [String: String] {
        guard PubkyPublicKeyFormat.matches(listOwner, identity) else { return [:] }
        var names = [String: String]()
        for contact in contacts where !contact.displayName.isEmpty {
            if let key = PubkyPublicKeyFormat.normalized(contact.publicKey) {
                names[key] = contact.displayName
            }
        }
        return names
    }

    /// What the contacts' public files told about each, absent until a contact was checked. One that had an app when last
    /// checked, in this session or before, is reachable until a check tells otherwise.
    @Published private(set) var paymentRequestReach: [String: PaykitRequestReach] = [:]
    /// The contacts reachable by a check of an earlier session, until one of this session tells.
    private var rememberedReach: Set<String> = []
    /// The running check of each contact, by its number: one of a contact removed since tells nothing.
    private var paymentRequestReachChecks: [String: Int] = [:]
    private var lastPaymentRequestReachCheck = 0

    @Published var isLoading = false
    @Published var hasLoaded = false
    /// Reloads an opened wallet started that have not ended. Each ends only its own count, so one ending never ends
    /// another, and no screen shows the earlier load's error while any runs.
    @Published private(set) var walletReloads = 0
    /// Bumped by a reset, so a reload started before it never ends a count started after.
    private var walletReloadGeneration = 0
    @Published var loadErrorMessage: String?
    @Published var shouldOpenAddContactSheet = false

    /// Pending contacts discovered during import, such as pubky.app follows after Ring auth.
    @Published var pendingImportProfile: PubkyProfile?
    /// Moves on with each import prepared or cleared, so an earlier discovery, also of the same identity, writes nothing.
    private(set) var importGeneration = 0
    @Published var pendingImportContacts: [PubkyContact] = []
    /// The names still being looked up for the pending import, and those found but not shown yet.
    private var importLookups: Task<Void, Never>?
    private var importNames: [String: PubkyProfile] = [:]
    private var importNamesFlush: Task<Void, Never>?
    /// While `importContacts` runs, so neither import screen starts another beside it.
    @Published private(set) var isImportingContacts = false
    private let importLookupTimeout: Duration

    static let maxConcurrentImportLookups = 6

    var hasPendingImport: Bool {
        pendingImportProfile != nil && !pendingImportContacts.isEmpty
    }

    /// The contacts' first load is still to come: one is running, or the Paykit wallet they are read from is opening or
    /// has just opened. The one place screens read this from.
    var isAwaitingFirstLoad: Bool {
        contacts.isEmpty && isAwaitingLoad
    }

    private var isAwaitingLoad: Bool {
        isLoading || ((walletStarts.isOpening || walletReloads > 0) && !hasLoaded)
    }

    /// Whether no load got through yet and none is under way, as after a start while the Dispatch was away.
    var isLoadMissing: Bool {
        !hasLoaded && !isAwaitingLoad
    }

    /// The error Contacts shows in place of its list, with the button that opens a closed wallet again. The contacts
    /// remembered from an earlier start don't hide it.
    var listLoadError: String? {
        (contacts.isEmpty || !hasLoaded) && !isAwaitingLoad ? loadErrorMessage : nil
    }

    /// Starts the reload an opened wallet asks for `session`'s contacts, while `isCurrent` holds and no reset came
    /// between, checked before it starts and after each wait. It is counted before
    /// this returns, in the same main-actor turn as the wallet-opened delivery, so no frame shows the earlier load's
    /// error between; a reset ends the count. It runs whether or not a screen shows the contacts, so every screen reads
    /// one result.
    @discardableResult
    func reloadAfterWalletOpened(for publicKey: String, isCurrent: @escaping @MainActor () -> Bool) -> Task<Void, Never> {
        walletReloads += 1
        let generation = walletReloadGeneration
        return Task {
            defer {
                if walletReloadGeneration == generation {
                    walletReloads -= 1
                }
            }
            let isStillCurrent: @MainActor () -> Bool = { self.walletReloadGeneration == generation && isCurrent() }
            guard isStillCurrent() else { return }
            do {
                try await loadFreshContacts(for: publicKey, while: isStillCurrent)
            } catch is CancellationError {
                return
            } catch {
                Logger.warn("Failed to reload contacts after the Paykit wallet opened: \(error)", context: "ContactsManager")
            }
        }
    }

    func reset() {
        shopContactImporter.reset()
        legacyPaykitImport.reset()
        loaderEpoch += 1
        loader?.cancel()
        loader = nil
        requestedLoad = 0
        completedLoad = 0
        completedLoadError = nil
        latestLoadRequest = nil
        walletReloadGeneration += 1
        walletReloads = 0
        endRemovalSession()
        forgetResolvedProfiles(owner: nil)
        lastSeen = nil
        contacts = []
        isLoading = false
        hasLoaded = false
        loadErrorMessage = nil
        shouldOpenAddContactSheet = false
        clearPendingImport()
        loadSignal.send(())
    }

    func clearPendingImport() {
        importGeneration += 1
        stopImportLookups()
        pendingImportProfile = nil
        pendingImportContacts = []
    }

    /// What `prepareImport` found.
    enum ImportPreparation: Equatable {
        /// Follows to offer, pending under `token` until another import or a clear replaces them.
        case ready(token: Int)
        /// No follows, or none could be read.
        case none
        /// A sign-out, another identity's load, a later import or a cancellation overtook it: what is pending is not its own.
        case overtaken
    }

    /// Clears the pending import only while it is still the one `prepareImport` left under `token`.
    func clearPendingImport(token: Int) {
        guard importGeneration == token else { return }
        clearPendingImport()
    }

    /// Clears the pending import once an import of it finishes and returns whether it was still pending. An import
    /// outlives its screens and leaving the import flow discards the pending import, so false means the user left, or
    /// started another import, and must not be taken to Pay Contacts.
    func completePendingImport(token: Int) -> Bool {
        guard hasPendingImport, importGeneration == token else { return false }
        clearPendingImport()
        return true
    }

    // MARK: - Load Contacts

    /// Saves the contacts the user didn't pick here: those from Bitkit 3.2, then the readers of locked posts and the Shop's
    /// sellers. Those wait, or they would bring back someone the user deleted on 3.2 before that block is in.
    func importSavedContacts(for publicKey: String, isSessionCurrent: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard try await legacyPaykitImport.run(for: publicKey, contactsSaved: {
            try? await self.loadFreshContacts(for: publicKey, while: isSessionCurrent)
        }, isStillCurrent: isSessionCurrent), isSessionCurrent() else { return }
        await legacyContactsTakenOver(publicKey)
        _ = try await shopContactImporter.importPage(publicKey: publicKey, refreshContacts: {
            try await self.loadFreshContacts(for: publicKey, while: isSessionCurrent)
        }, isStillCurrent: isSessionCurrent)
    }

    /// Reads the contacts again through the manager's one loader, which checks the sign-in itself. `isCurrent` is only the
    /// caller's own condition, such as being online, and ends only this caller's wait.
    func refreshContacts(for publicKey: String, while isCurrent: @MainActor () -> Bool = { true }) async throws {
        try await requestLoad(for: publicKey, while: isCurrent)
    }

    private func loadFreshContacts(for publicKey: String, while isCurrent: @MainActor () -> Bool = { true }) async throws {
        try await requestLoad(for: publicKey, while: isCurrent)
    }

    /// Waits until the saved contacts have loaded, or until `timeout` passes, without starting a load itself.
    func waitUntilLoaded(timeout: Duration) async {
        guard !hasLoaded else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                for await loaded in self.$hasLoaded.values where loaded {
                    return
                }
            }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    /// The Contacts list's pull to refresh. The wallet's allow list is the only source, so this is a plain load.
    func loadObservedContacts(for publicKey: String, while isCurrent: @MainActor () -> Bool = { true }) async throws {
        try await requestLoad(for: publicKey, while: isCurrent)
    }

    /// Publishes the saved contacts straight away, each with the best profile already known, then looks the remaining
    /// profiles up in the background and updates rows as they resolve. A profile resolved in this session less than
    /// `contactProfileFreshness` ago is not looked up again, so coming back to Contacts does not look every contact up
    /// again. A failed lookup leaves its row as it is and remembers nothing, so the next load looks that contact up again.
    func loadContacts(for publicKey: String, while isCurrent: @MainActor () -> Bool = { true }) async throws {
        try await requestLoad(for: publicKey, while: isCurrent)
    }

    /// Asks the manager's one loader for a load that starts after this call and waits for it. The load belongs to the
    /// manager, not the caller: cancelling the caller ends only its own wait, and a load another caller waits for runs
    /// on. The caller then gets the result of the first load that started after it asked, or of a newer one, the
    /// load's error included; it returns with nothing once the sign-in ends, a reset comes, or it is cancelled.
    /// `isCurrent` is the caller's own condition, such as being online: checked before it asks and around its wait,
    /// never by the loader, so one caller's condition never drops a load another caller waits for.
    private func requestLoad(for publicKey: String, while isCurrent: @MainActor () -> Bool) async throws {
        guard !Task.isCancelled, isCurrent(), let signIn = currentSignIn() else { return }
        requestedLoad += 1
        let version = requestedLoad
        let epoch = loaderEpoch
        latestLoadRequest = ContactsLoadRequest(publicKey: publicKey, signIn: signIn)
        if loader == nil {
            startLoader()
        }
        let isSignInCurrent = { epoch == self.loaderEpoch && self.currentSignIn() == signIn }
        for await _ in loadSignal.values {
            guard !Task.isCancelled, isSignInCurrent(), isCurrent() else { return }
            if completedLoad >= version {
                break
            }
        }
        guard !Task.isCancelled, isSignInCurrent(), isCurrent() else { return }
        if let completedLoadError {
            throw completedLoadError
        }
    }

    /// Runs loads until one has started after the newest request. Each load reads for the newest request, applies only
    /// while the sign-in it was asked for is still the current one, and then answers every caller that asked before it
    /// started.
    private func startLoader() {
        let epoch = loaderEpoch
        isLoading = true
        loader = Task {
            while epoch == loaderEpoch, completedLoad < requestedLoad, let request = latestLoadRequest {
                let version = requestedLoad
                let result = await load(request, epoch: epoch)
                guard epoch == loaderEpoch else { return }
                completedLoad = version
                switch result {
                case .loaded: completedLoadError = nil
                case let .failed(error): completedLoadError = error
                case .dropped: break
                }
                loadSignal.send(())
            }
            guard epoch == loaderEpoch else { return }
            loader = nil
            isLoading = false
            loadSignal.send(())
        }
    }

    /// One read of the saved contacts for `request`, read again when the saved contacts change meanwhile. A load whose
    /// sign-in ended, before it starts or while it reads, or that a reset overtook, touches no state and is dropped.
    private func load(_ request: ContactsLoadRequest, epoch: Int) async -> ContactsLoadResult {
        let isCurrent = { epoch == self.loaderEpoch && self.currentSignIn() == request.signIn }
        guard isCurrent() else { return .dropped }
        let publicKey = request.publicKey
        useResolvedProfiles(of: publicKey)
        loadErrorMessage = nil
        let remembered = Array(rememberedContacts.contacts(of: publicKey).keys)
        if !hasLoaded, contacts.isEmpty, !remembered.isEmpty {
            // The wallet answers only once it has opened; until then the contacts last listed show.
            list(remembered, of: publicKey)
        }
        Logger.info("Loading contacts for \(PubkyPublicKeyFormat.redacted(publicKey))", context: "ContactsManager")

        let contactsHost = contactsHost
        while isCurrent() {
            let revision = contactsRevision
            let pauseVersion = PaykitWalletPause.shared.version
            do {
                let entries = try await contactsHost.contacts()
                guard isCurrent() else { return .dropped }
                guard contactsRevision == revision else { continue }

                var seen = Set<String>()
                let keys = entries.compactMap { PubkyPublicKeyFormat.normalized($0.publicKey) }.filter { seen.insert($0).inserted }
                contactEdits.claim(seen, for: publicKey)
                listOwner = publicKey
                legacyNames = legacyPaykitImport.contactNames(of: publicKey)
                list(keys, of: publicKey)
                // A contact removed here and saved again, as from another device, is listed again and takes edits; an edit
                // started before its removal is still refused by its removal count.
                removedContactKeys.subtract(keys)
                hasLoaded = true

                if isPaykitUIEnabled() {
                    refreshPaymentRequestReach()
                }

                Logger.info("Loaded \(contacts.count) contacts", context: "ContactsManager")
                return .loaded
            } catch {
                guard isCurrent() else { return .dropped }
                guard contactsRevision == revision else { continue }

                if PaykitWalletPause.shared.isTold(by: error, at: pauseVersion) {
                    // Another phone has the wallet, and this one doesn't read them again: those it listed last are all it knows.
                    hasLoaded = true
                    if isPaykitUIEnabled() {
                        refreshPaymentRequestReach()
                    }
                    Logger.info("Kept \(contacts.count) contacts, as the Paykit wallet is paused here", context: "ContactsManager")
                    return .loaded
                }
                if case PaykitContactsError.walletUnavailable = error {
                    Logger.info("Contacts not loaded, as the Paykit wallet isn't open", context: "ContactsManager")
                } else {
                    Logger.error("Failed to load contacts: \(error)", context: "ContactsManager")
                }
                if contacts.isEmpty || !hasLoaded {
                    loadErrorMessage = AppViewModel.toastDescription(for: error)
                }
                return .failed(error)
            }
        }
        return .dropped
    }

    /// Checks which contacts a payment can be requested from, all or only `publicKey`, but those this session knows to be. A
    /// contact keeps what an earlier check told until a later one tells more, so those not checked yet come first.
    func refreshPaymentRequestReach(of publicKey: String? = nil, timeout: Duration = ContactsManager.paymentRequestReachTimeout) {
        let unconfirmed = contacts.map(\.publicKey).filter { key in
            (paymentRequestReach[key] != .reachable || rememberedReach.contains(key)) && paymentRequestReachChecks[key] == nil
                && publicKey.map { PubkyPublicKeyFormat.matches($0, key) } ?? true
        }
        guard !unconfirmed.isEmpty else { return }
        let keys = unconfirmed.filter { paymentRequestReach[$0] == nil } + unconfirmed.filter { paymentRequestReach[$0] != nil }
        lastPaymentRequestReachCheck += 1
        let number = lastPaymentRequestReachCheck
        for key in keys {
            paymentRequestReachChecks[key] = number
        }
        let hasDispatchApp = hasDispatchApp
        Task { [weak self] in
            await withTaskGroup(of: (String, PaykitRequestReach).self) { group in
                let check: @Sendable (String) async -> (String, PaykitRequestReach) = { key in
                    do {
                        return try await (key, hasDispatchApp(key) ? .reachable : .unreachable)
                    } catch {
                        Logger.warn(
                            "Failed to check the Paykit apps of \(PubkyPublicKeyFormat.redacted(key)): \(error)", context: "ContactsManager"
                        )
                        return (key, .unknown)
                    }
                }
                var waiting = keys.makeIterator()
                for _ in 0 ..< Self.maxConcurrentReachChecks {
                    guard let key = waiting.next() else { break }
                    group.addTask { await check(key) }
                }
                while let (key, reach) = await group.next() {
                    self?.finishReachCheck(of: key, reach: reach, number: number)
                    if let next = waiting.next() {
                        group.addTask { await check(next) }
                    }
                }
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.offerUncheckedContacts(keys, number: number)
        }
    }

    /// Whether a payment can be requested from this contact, once its check under way ended or after `timeout`. One not
    /// known by then can be asked, as sending the request finds out.
    func canRequestPayment(from publicKey: String, waitingAtMost timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while true {
            let key = contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }?.publicKey
            let reach = key.flatMap { paymentRequestReach[$0] }
            let isAnswered = key.map { reach == .reachable || (reach != nil && paymentRequestReachChecks[$0] == nil) } ?? hasLoaded
            if isAnswered || ContinuousClock.now >= deadline {
                return key != nil && reach != .unreachable
            }
            guard await (try? Task.sleep(for: .milliseconds(50))) != nil else { return false }
        }
    }

    /// A removed contact is checked anew once it is saved again, whatever an earlier check told or still tells.
    private func forgetPaymentRequestReach(of removed: Set<String>) {
        for publicKey in removed {
            paymentRequestReachChecks[publicKey] = nil
            paymentRequestReach[publicKey] = nil
        }
        rememberedReach.subtract(removed)
    }

    private func finishReachCheck(of publicKey: String, reach: PaykitRequestReach, number: Int) {
        guard paymentRequestReachChecks[publicKey] == number else { return }
        paymentRequestReachChecks[publicKey] = nil
        let earlier = paymentRequestReach[publicKey]
        guard reach != .unknown || earlier == nil else { return }
        paymentRequestReach[publicKey] = reach
        rememberedReach.remove(publicKey)
        if (earlier == .reachable) != (reach == .reachable) {
            rememberContacts()
        }
    }

    private func offerUncheckedContacts(_ publicKeys: [String], number: Int) {
        for publicKey in publicKeys where paymentRequestReachChecks[publicKey] == number && paymentRequestReach[publicKey] == nil {
            paymentRequestReach[publicKey] = .unknown
        }
    }

    /// Lists `publicKeys`, the contacts of `owner`, and looks up the profiles not read lately.
    private func list(_ publicKeys: [String], of owner: String) {
        let edits = contactEdits.edits(of: owner)
        let remembered = rememberedContacts.contacts(of: owner)
        let withApp = publicKeys.filter { remembered[$0]?.hasApp == true && paymentRequestReach[$0] == nil }
        if !withApp.isEmpty {
            rememberedReach.formUnion(withApp)
            paymentRequestReach.merge(withApp.map { ($0, .reachable) }) { _, new in new }
        }
        contacts = publicKeys.map { savedContact(publicKey: $0, edits: edits, lastSeen: remembered[$0]) }.sorted(by: Self.isOrderedByName)
        let now = currentDate()
        refreshContactProfiles(for: publicKeys.filter { edits[$0] == nil && resolvedProfiles[$0]?.isFresh(at: now) != true })
    }

    /// Keeps the contacts for the next start. A sign-out forgets them before the list is emptied.
    private func rememberContacts() {
        guard let listOwner, currentSignIn() != nil else { return }
        let withApp = Set(paymentRequestReach.filter { $0.value == .reachable }.keys)
        rememberedContacts.save(contacts, withApp: withApp, of: listOwner)
    }

    /// The contact to show for `publicKey` beside what the open Paykit wallet lists. The wallet opens before the session is
    /// restored and stays open without a connection, so until `contacts` is there this is the contact as last seen. Only for
    /// display: having `contacts` means signed in.
    func shownContact(_ publicKey: String) -> PubkyContact? {
        if let contact = contacts.first(where: { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }) {
            return contact
        }
        guard contacts.isEmpty, !hasLoaded, let owner = openWalletIdentity() else { return nil }
        if lastSeen?.owner != owner {
            let edits = contactEdits.edits(of: owner)
            let contacts = rememberedContacts.contacts(of: owner).map { savedContact(publicKey: $0.key, edits: edits, lastSeen: $0.value) }
            lastSeen = (owner, Dictionary(contacts.map { ($0.publicKey, $0) }) { first, _ in first })
        }
        return lastSeen?.contacts[PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey]
    }

    /// `lastSeen` shows until the contact's profile is read in this session.
    private func savedContact(
        publicKey: String, edits: [String: PubkyContactEdit], lastSeen: (name: String?, imageUrl: String?, hasApp: Bool)?
    ) -> PubkyContact {
        if let edit = edits[publicKey] {
            return PubkyContact(publicKey: publicKey, profile: edit.profile.toProfile(publicKey: publicKey))
        }
        let seenName = lastSeen?.name.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let name = seenName ?? legacyNames[publicKey]
        return PubkyContact(
            publicKey: publicKey,
            profile: resolvedProfiles[publicKey]?.profile.withNameFallback(name)
                ?? .forDisplay(publicKey: publicKey, name: name, imageUrl: lastSeen?.imageUrl)
        )
    }

    /// Keeps a running refresh that already looks up every one of `keys`, so reopening Contacts does not start the same
    /// lookups again; otherwise replaces it. The refresh applies the profiles it finds in batches, at most once every
    /// `contactRefreshBatchWindow`, sorting and publishing the list once per batch rather than once per contact, and
    /// applies the last batch as soon as its lookups finish.
    private func refreshContactProfiles(for keys: [String]) {
        let keys = Set(keys)
        // Only lookups still running or results still to apply cover a key: one that failed, or was stopped or taken
        // over, is looked up again. With no key to look up, a running refresh is obsolete and stops.
        if let running = profileRefresh, !keys.isEmpty, running.pendingKeys.union(running.batchedProfiles.keys).isSuperset(of: keys) {
            return
        }
        stopProfileRefresh()
        guard !keys.isEmpty else { return }

        startProfileRefresh()
        addProfileLookups(of: keys)
    }

    /// A refresh without a lookup yet. It ends once every lookup added to it has.
    private func startProfileRefresh() {
        profileRefreshCount += 1
        let refreshID = profileRefreshCount
        let task = Task { [weak self] in
            var index = 0
            while let refresh = self?.profileRefresh, refresh.id == refreshID, index < refresh.added.count {
                await refresh.added[index].value
                index += 1
            }
            self?.applyBatchedProfiles(of: refreshID)
            self?.finishProfileRefresh(refreshID)
        }
        profileRefresh = ContactProfileRefresh(id: refreshID, task: task)
    }

    /// Adds lookups of `keys` to the running refresh. With `atOnce`, only so many of them run at a time, each for a limited time.
    private func addProfileLookups(of keys: some Collection<String>, atOnce: Int? = nil) {
        guard var refresh = profileRefresh else { return }
        let refreshID = refresh.id
        let fetchRemoteProfile = fetchRemoteProfile
        let timeout = importLookupTimeout
        var added: [Task<Void, Never>] = []
        for publicKey in keys {
            let before = atOnce.flatMap { added.count >= $0 ? added[added.count - $0] : nil }
            let lookup = Task { [weak self] in
                if let before {
                    await before.value
                    // Not one that a screen took over or that was removed while it waited, nor one of a refresh that is over.
                    guard let running = self?.profileRefresh, running.id == refreshID, running.pendingKeys.contains(publicKey) else { return }
                }
                let resolve = { @Sendable () -> PubkyProfile? in
                    try? await Self.resolveContactProfile(publicKey: publicKey, fetchRemoteProfile: fetchRemoteProfile)
                }
                let profile = if atOnce == nil {
                    await resolve()
                } else {
                    await withDeadline(timeout, resolve) ?? nil
                }
                self?.finishRefreshLookup(of: publicKey, profile: profile, refreshID: refreshID)
            }
            added.append(lookup)
            refresh.lookups[publicKey] = lookup
            refresh.pendingKeys.insert(publicKey)
        }
        refresh.added += added
        profileRefresh = refresh
    }

    /// Drops the result for a contact whose lookup a screen took over; the refresh leaves its own read of that contact
    /// running. Any other profile found joins the next batch.
    private func finishRefreshLookup(of publicKey: String, profile: PubkyProfile?, refreshID: Int) {
        guard profileRefresh?.id == refreshID, profileRefresh?.pendingKeys.remove(publicKey) != nil,
              let profile
        else { return }
        rememberResolvedProfile(profile, for: publicKey)
        profileRefresh?.batchedProfiles[publicKey] = profile
        guard profileRefresh?.batchFlush == nil else { return }
        profileRefresh?.batchFlush = Task { [weak self] in
            try? await Task.sleep(for: Self.contactRefreshBatchWindow)
            guard !Task.isCancelled else { return }
            self?.applyBatchedProfiles(of: refreshID)
        }
    }

    /// Applies the profiles the refresh found since its last update. A batch of a refresh that was replaced or stopped,
    /// as by a reset, a sign-out or another owner's load, is dropped with it and never reaches the rows.
    private func applyBatchedProfiles(of refreshID: Int) {
        guard let refresh = profileRefresh, refresh.id == refreshID else { return }
        refresh.batchFlush?.cancel()
        profileRefresh?.batchFlush = nil
        profileRefresh?.batchedProfiles = [:]
        applyResolvedProfiles(refresh.batchedProfiles)
    }

    private func stopProfileRefresh() {
        profileRefresh?.cancel()
        profileRefresh = nil
    }

    /// Cancels the lookups of removed contacts, the running refresh's and any a screen started, and drops whatever they
    /// found. A removed contact can be added back with a newer profile before such a lookup returns.
    private func stopProfileLookups(for publicKeys: [String]) {
        for publicKey in publicKeys {
            let key = Self.contactKey(for: publicKey)
            profileRefresh?.lookups[key]?.cancel()
            profileRefresh?.pendingKeys.remove(key)
            profileRefresh?.batchedProfiles[key] = nil
            pendingProfileLookups.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func stopPendingProfileLookups() {
        pendingProfileLookups.values.forEach { $0.task.cancel() }
        pendingProfileLookups = [:]
    }

    private func finishProfileRefresh(_ refreshID: Int) {
        if profileRefresh?.id == refreshID {
            profileRefresh = nil
        }
    }

    /// Looks a saved contact's profile up on its own while its row still shows only its key placeholder because the background
    /// refresh has not reached it, so an edit made on its screen keeps the contact's avatar, bio and links. The lookup
    /// takes the contact over from the running background refresh, which then drops its own result for it, so that refresh
    /// cannot change the row under an edit. Returns at once for any other row, and joins a lookup already running for the
    /// contact. When the lookup fails, the row keeps its placeholder. A profile the refresh already found for the contact but
    /// holds for its next batch is applied at once instead.
    func resolvePendingContactProfile(publicKey: String) async {
        guard let key = PubkyPublicKeyFormat.normalized(publicKey) else { return }
        if let refresh = profileRefresh, refresh.batchedProfiles[key] != nil {
            applyBatchedProfiles(of: refresh.id)
        }
        if let lookup = pendingProfileLookups[key] {
            return await lookup.task.value
        }
        guard let refresh = profileRefresh,
              refresh.pendingKeys.contains(key),
              resolvedProfiles[key] == nil,
              shownEdits[key] == nil
        else { return }

        profileRefresh?.pendingKeys.remove(key)
        let lookupID = UUID()
        let fetchRemoteProfile = fetchRemoteProfile
        let lookup = Task { [weak self] in
            let profile = try? await Self.resolveContactProfile(publicKey: key, fetchRemoteProfile: fetchRemoteProfile)
            self?.finishPendingProfileLookup(lookupID, of: key, profile: profile)
        }
        pendingProfileLookups[key] = (lookupID, lookup)
        await lookup.value
    }

    /// Drops the result of a lookup that was ended, by removing the contact, a reset or another owner's load, before it
    /// reaches the cache or the rows.
    private func finishPendingProfileLookup(_ lookupID: UUID, of publicKey: String, profile: PubkyProfile?) {
        guard pendingProfileLookups[publicKey]?.id == lookupID else { return }
        pendingProfileLookups[publicKey] = nil
        if let profile {
            rememberResolvedProfile(profile, for: publicKey)
            applyResolvedProfiles([publicKey: profile])
        }
    }

    /// Replaces the rows of `profiles` in one sorted publish. A row the user edited keeps the edit, and when every row
    /// already shows its profile nothing is published.
    private func applyResolvedProfiles(_ profiles: [String: PubkyProfile]) {
        guard !profiles.isEmpty else { return }
        let edits = shownEdits
        var refreshed = contacts
        var hasChanges = false
        for index in refreshed.indices {
            let publicKey = refreshed[index].publicKey
            // The old name can have come after the lookup.
            guard let profile = profiles[publicKey]?.withNameFallback(legacyNames[publicKey]),
                  edits[publicKey] == nil,
                  !refreshed[index].profile.hasSameContent(as: profile)
            else { continue }
            refreshed[index] = PubkyContact(publicKey: publicKey, profile: profile)
            hasChanges = true
        }
        guard hasChanges else { return }

        refreshed.sort(by: Self.isOrderedByName)
        isApplyingProfileRefresh = true
        contacts = refreshed
        isApplyingProfileRefresh = false
    }

    /// The edits of the identity whose contacts the rows are.
    private var shownEdits: [String: PubkyContactEdit] {
        resolvedProfilesOwner.map { contactEdits.edits(of: $0) } ?? [:]
    }

    private func useResolvedProfiles(of ownerPublicKey: String) {
        let owner = PubkyPublicKeyFormat.normalized(ownerPublicKey) ?? ownerPublicKey
        guard owner != resolvedProfilesOwner else { return }
        guard resolvedProfilesOwner != nil else {
            // The session's first load: a reset already cleared the last owner's state, and work this session started stays.
            resolvedProfilesOwner = owner
            return
        }
        endRemovalSession()
        forgetResolvedProfiles(owner: owner)
    }

    /// Stops every profile lookup still running for the previous owner, so none of them can fill the next owner's rows
    /// or cache, and drops that owner's queued tag changes, which then stop without saving.
    private func forgetResolvedProfiles(owner: String?) {
        resolvedProfilesGeneration += 1
        stopImportLookups()
        stopProfileRefresh()
        stopPendingProfileLookups()
        tagChanges = [:]
        removedContactKeys = []
        contactRemovals = [:]
        resolvedProfiles = [:]
        legacyNames = [:]
        resolvedProfilesOwner = owner
        listOwner = nil
    }

    /// A placeholder is not remembered, so a contact whose lookup found nothing is still looked up on the next load.
    private func rememberResolvedProfile(_ profile: PubkyProfile, for publicKey: String) {
        guard !profile.isPlaceholder, let normalizedKey = PubkyPublicKeyFormat.normalized(publicKey) else { return }
        resolvedProfiles[normalizedKey] = ResolvedContactProfile(profile: profile, resolvedAt: currentDate())
    }

    #if DEBUG
        func waitForProfileRefreshForTesting() async {
            await profileRefresh?.task.value
        }

        func waitForImportLookupsForTesting() async {
            await importLookups?.value
        }

        var batchedProfileCountForTesting: Int {
            profileRefresh?.batchedProfiles.count ?? 0
        }
    #endif

    // MARK: - Add Contact

    /// Saving a blocked contact unblocks it: adding is the user's explicit choice. A reset, another
    /// identity's load or a sign-in change while it runs, such as a sign-out, stops it with `CancellationError`: it saves
    /// nothing once the session changed and adds nothing to the next session's list.
    func addContact(publicKey: String, existingProfile: PubkyProfile? = nil, ownPublicKey: String? = nil) async throws {
        // Signed out, the save fails as it is; with an identity and no sign-in, a sign-out is under way.
        let isCurrent = signInCheck(signedOutIsCurrent: ownPublicKey == nil)
        guard isCurrent() else { throw CancellationError() }
        let owner = await currentIdentity()
        guard let prefixedKey = PubkyPublicKeyFormat.normalized(publicKey) else {
            throw ContactsManagerError.invalidPublicKey
        }

        if PubkyPublicKeyFormat.matches(prefixedKey, ownPublicKey) {
            throw ContactsManagerError.cannotAddYourself
        }

        guard !contacts.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, prefixedKey) }) else {
            throw ContactsManagerError.alreadyExists
        }

        let profile: PubkyProfile = if let existingProfile {
            PubkyProfile(
                publicKey: prefixedKey,
                name: existingProfile.name,
                bio: existingProfile.bio,
                imageUrl: existingProfile.imageUrl,
                links: existingProfile.links,
                tags: existingProfile.tags,
                status: existingProfile.status
            )
        } else {
            try await overtaken(unless: isCurrent) {
                try await resolveContactProfile(publicKey: prefixedKey, includePlaceholder: true, retryTransient: true)
            }
        }
        guard isCurrent() else {
            Logger.info("Dropped a contact add that a reset overtook", context: "ContactsManager")
            throw CancellationError()
        }
        try await changeInWallet(prefixedKey, isRemoval: false, while: isCurrent) { [self] in
            do {
                try await savePicked(prefixedKey, of: owner, while: isCurrent)
            } catch where PaykitWalletService.mayTakeEffect(error) && !PaykitWalletPause.isRefusal(error) {
                Logger.warn("A contact may still be added: \(PaykitWalletService.describe(error))", context: "ContactsManager")
                throw PaykitContactsError.unconfirmed
            }
        } worked: { [self] in
            Logger.info("Added contact \(PubkyPublicKeyFormat.redacted(prefixedKey))", context: "ContactsManager")
            removedContactKeys.remove(prefixedKey)
            if let owner {
                deletedContacts.remove(prefixedKey, of: owner)
            }

            rememberResolvedProfile(profile, for: prefixedKey)
            let contact = PubkyContact(publicKey: prefixedKey, profile: profile)
            if let row = contacts.firstIndex(where: { $0.publicKey == prefixedKey }) {
                // A refresh listed them before. What the user changed of them since is newer.
                guard !profile.isPlaceholder, owner.flatMap({ contactEdits.edits(of: $0)[prefixedKey] }) == nil else { return }
                contacts[row] = contact
            } else {
                contacts.append(contact)
            }
            contacts.sort(by: Self.isOrderedByName)
        }
    }

    // MARK: - Changes In The Wallet

    /// The last change of each contact under way in the wallet.
    private var walletChanges: [String: (change: WalletChange, end: Task<Void, Error>)] = [:]

    private final class WalletChange {
        let isRemoval: Bool
        let isCurrent: @MainActor () -> Bool
        /// Runs once the change worked, for whoever asked for it last.
        var worked: @MainActor () -> Void

        init(isRemoval: Bool, isCurrent: @escaping @MainActor () -> Bool, worked: @escaping @MainActor () -> Void) {
            self.isRemoval = isRemoval
            self.isCurrent = isCurrent
            self.worked = worked
        }
    }

    /// Makes `change` of the contact in the wallet, after an earlier one of them, or waits for the same one under way. Throws
    /// `PaykitContactsError.unconfirmed` once there was no sign of an answer for too long. The change goes on then, and `worked`
    /// runs when it worked after all. A session that ended meanwhile gets neither: it ends with `CancellationError`. The contact
    /// is leaving from the start of a removal to its end, also while it waits for the earlier change.
    private func changeInWallet(
        _ key: String, isRemoval: Bool, while isCurrent: @escaping @MainActor () -> Bool,
        _ change: @escaping @MainActor () async throws -> Void, worked: @escaping @MainActor () -> Void
    ) async throws {
        let underWay = walletChanges[key].flatMap { $0.change.isCurrent() ? $0 : nil }
        let end: Task<Void, Error>
        if let underWay, underWay.change.isRemoval == isRemoval {
            underWay.change.worked = worked
            end = underWay.end
        } else {
            let next = WalletChange(isRemoval: isRemoval, isCurrent: isCurrent, worked: worked)
            if isRemoval {
                contactLeaving(key, true)
            }
            end = Task {
                defer {
                    if isRemoval {
                        contactLeaving(key, false)
                    }
                    if walletChanges[key]?.change === next {
                        walletChanges[key] = nil
                    }
                }
                _ = await underWay?.end.result
                guard isCurrent() else { throw CancellationError() }
                try await overtaken(unless: isCurrent, change)
                guard isCurrent() else {
                    Logger.info("Left out a contact change that a reset overtook", context: "ContactsManager")
                    throw CancellationError()
                }
                next.worked()
            }
            walletChanges[key] = (next, end)
        }
        let ended = try await answerWait.endUnlessSilent(end)
        // The session can end between the change's end and this.
        guard isCurrent() else { throw CancellationError() }
        guard let ended else {
            Task {
                // No screen tells of a pause that refused it now, but the card that offers to carry on here shows all the same.
                guard case let .failure(error) = await end.result, PaykitWalletPause.isRefusal(error), isCurrent() else { return }
                await askForPause()
            }
            throw PaykitContactsError.unconfirmed
        }
        try ended.get()
    }

    /// Saves a contact the user picked, who then is none of those taken over from Bitkit 3.2 any more. That is noted first, so
    /// nothing that ends in between leaves them as one, and taken back for one the wallet surely doesn't have: not while the
    /// save may still go through, which no look at the wallet tells. Once a reset overtook the save nothing is noted, as a wipe
    /// leaves nothing behind.
    private func savePicked(
        _ publicKey: String, of owner: String?, isNew: Bool = false, while isCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        if let owner {
            try legacyPaykitImport.forget(publicKey, of: owner)
        }
        do {
            if isNew {
                try await contactsHost.saveNewContact(publicKey: publicKey) { await isCurrent() }
            } else {
                try await contactsHost.saveContact(publicKey: publicKey) { await isCurrent() }
            }
        } catch where !PaykitWalletService.mayTakeEffect(error) {
            if let owner, isCurrent(), let saved = try? await contactsHost.contacts(), isCurrent(),
               !saved.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) })
            {
                legacyPaykitImport.remember(publicKey, of: owner)
            }
            throw error
        }
    }

    /// `savePicked` of many in one call. Answers with why each that wasn't saved failed.
    private func savePicked(
        _ publicKeys: [String], new: Set<String>, of owner: String?, while isCurrent: @escaping @MainActor () -> Bool
    ) async -> [String: Error] {
        var failures: [String: Error] = [:]
        if let owner {
            for publicKey in publicKeys {
                do {
                    try legacyPaykitImport.forget(publicKey, of: owner)
                } catch {
                    failures[publicKey] = error
                }
            }
        }
        let unsaved = await contactsHost.saveContacts(publicKeys: publicKeys.filter { failures[$0] == nil }, new: new) { await isCurrent() }
        failures.merge(unsaved) { first, _ in first }
        let surelyUnsaved = unsaved.filter { _, error in
            // Among many, an answer such as `Storage` can come for one whose save does take effect.
            !(PaykitWalletService.mayTakeEffect(error)
                || (!PaykitWalletPause.isRefusal(error) && PaykitWalletService.mayTakeEffectAmongMany(error)))
        }.keys
        if let owner, !surelyUnsaved.isEmpty, isCurrent(), let saved = try? await contactsHost.contacts(), isCurrent() {
            for publicKey in surelyUnsaved where !saved.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }) {
                legacyPaykitImport.remember(publicKey, of: owner)
            }
        }
        return failures
    }

    /// Runs `body`, reading its failure as a cancellation once the session it began in has ended.
    private func overtaken<T>(unless isCurrent: @MainActor () -> Bool, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            // A sign-out or reset that closed the wallet fails the call with a wallet error; that is its cancellation.
            guard isCurrent() else { throw CancellationError() }
            throw error
        }
    }

    /// True while no reset or other owner's load has run and the sign-in is still the one in force now. A sign-out closes
    /// the wallet before the contacts reset, so the sign-in is checked as well; none in force counts as one ending.
    private func signInCheck(signedOutIsCurrent: Bool = false) -> @MainActor () -> Bool {
        let signIn = currentSignIn()
        return sessionCheck { [weak self] in
            (signIn != nil || signedOutIsCurrent) && self?.currentSignIn() == signIn
        }
    }

    // MARK: - Import Contacts

    /// Saves the selected contacts in one call, skipping those already listed, and remembers the profiles it saves for this
    /// session, so the Contacts list shows them at once rather than only their placeholders. A placeholder for a follow whose
    /// lookup failed is not remembered, so that profile is still looked up. A contact whose save fails doesn't stop the
    /// others; what `endsImport` names does, and so does a cancellation. The contacts saved are listed either way, and the
    /// first error is thrown. One read after the last save leaves out whoever isn't a contact any more: they aren't listed,
    /// stay noted as deleted and get no payment list for this import. A reset, another identity's load or a sign-in change
    /// before or while it runs, such as a sign-out, stops it with `CancellationError`: it adds nothing to the next session's
    /// list.
    func importContacts(contacts selected: [PubkyContact]) async throws {
        let isCurrent = signInCheck()
        guard isCurrent() else { throw CancellationError() }
        var existingKeys = Set(contacts.map(\.publicKey))
        let candidates = selected.compactMap { contact -> PubkyContact? in
            guard let key = PubkyPublicKeyFormat.normalized(contact.publicKey), existingKeys.insert(key).inserted else { return nil }
            return key == contact.publicKey ? contact : PubkyContact(publicKey: key, profile: contact.profile)
        }
        try Task.checkCancellation()
        guard !candidates.isEmpty else { return }
        isImportingContacts = true
        defer { isImportingContacts = false }
        let removalsBefore = contactRemovals
        let owner = await currentIdentity()

        var imported: [PubkyContact] = []
        var failure: Error?
        let hold = await contactsHost.beginSavingMany()
        // One read for the run. Without it each save reads for itself.
        var listed: Set<String>?
        do {
            listed = try await contactsHost.keptOrBlocked()
        } catch {
            if Self.endsImport(error) {
                failure = error
            }
        }
        if failure == nil, isCurrent() {
            do {
                try Task.checkCancellation()
                let publicKeys = candidates.map(\.publicKey)
                let new = Set(publicKeys.filter { key in listed.map { !$0.contains(key) } ?? false })
                let failures = await savePicked(publicKeys, new: new, of: owner, while: isCurrent)
                imported = candidates.filter { failures[$0.publicKey] == nil }
                failure = publicKeys.lazy.compactMap { failures[$0] }.first
            } catch {
                failure = error
            }
        }
        // Who is a contact now. Nil when that can't be read, and the pass over the payment lists then reads it itself.
        var saved: Set<String>?
        if isCurrent(), !imported.isEmpty {
            saved = await (try? contactsHost.contacts()).map { Set($0.map { Self.contactKey(for: $0.publicKey) }) }
        }
        let gone = imported.map(\.publicKey).filter { saved?.contains($0) != true }
        await contactsHost.endSavingMany(hold, leaving: gone)

        guard isCurrent() else {
            Logger.info("Discarded a contact import that a reset overtook", context: "ContactsManager")
            throw CancellationError()
        }
        // Also one the user deleted here since the import began.
        imported.removeAll { contact in
            saved?.contains(contact.publicKey) == false || isRemoving(publicKey: contact.publicKey)
                || contactRemovals[contact.publicKey] != removalsBefore[contact.publicKey]
        }
        if let owner {
            deletedContacts.remove(imported.map(\.publicKey), of: owner)
        }
        for contact in imported {
            removedContactKeys.remove(contact.publicKey)
            rememberResolvedProfile(contact.profile, for: contact.publicKey)
        }
        let currentKeys = Set(contacts.map(\.publicKey))
        // A name can have been read since the tap.
        let added = imported.filter { !currentKeys.contains($0.publicKey) }.map { contact in
            resolvedProfiles[contact.publicKey].map { PubkyContact(publicKey: contact.publicKey, profile: $0.profile) } ?? contact
        }
        if !added.isEmpty {
            contacts = (contacts + added).sorted(by: Self.isOrderedByName)
        }
        lookUpImportedContacts(added.filter(\.profile.isPlaceholder).map(\.publicKey))
        Logger.info("Imported \(imported.count) new contacts", context: "ContactsManager")
        if let failure {
            throw failure
        }
    }

    /// Whether the saves after the one that failed with `error` would fail too: the wallet is closed or another phone took
    /// it over, the identity changed, or its server can't be reached or asks to wait.
    nonisolated static func endsImport(_ error: Error) -> Bool {
        switch error {
        case is CancellationError, PaykitContactsError.walletUnavailable, PubkyServiceError.identityChanged,
             PubkyServiceError.sessionNotActive, WalletError.Closed:
            true
        // What the app may not do at all, or not with this clock.
        case let WalletError.NeedsUser(failure)
            where ["scope_missing", "device_clock_off", "dispatch_permission_missing"].contains(failure.code()):
            true
        case let WalletError.Recovery(failure) where failure.code() == "dispatch_cert_expired":
            true
        case let WalletError.RetryLater(failure) where failure.code() == "dispatch_stale_timestamp":
            true
        default:
            PaykitWalletService.isRemoved(error) || PaykitWalletPause.isRefusal(error) || PaykitWalletService.lacksConnection(error)
                || PaykitWalletService.pauseAsked(by: error) > .zero
        }
    }

    // MARK: - Update Contact

    /// True while work started now still belongs to its session: `isSessionCurrent` still holds and no reset or other
    /// owner's load has run since.
    private func sessionCheck(_ isSessionCurrent: @escaping @MainActor () -> Bool) -> @MainActor () -> Bool {
        let generation = resolvedProfilesGeneration
        return { [weak self] in
            self?.resolvedProfilesGeneration == generation && isSessionCurrent()
        }
    }

    /// Saves an edit made on a contact's edit screen once the lookup of a profile the row is still waiting for is done, so
    /// the save keeps the bio, links and avatar that lookup finds. `makeEdit` runs only then and returns the fields to
    /// save, such as by filling the form again from the row. Returns the saved profile.
    ///
    /// An edit belongs to the session Save was tapped in, bound before it waits for anything. Once `isSessionCurrent` is
    /// false, or a reset or another owner's load has run, it stops quietly and returns nil: `makeEdit` does not run, or its
    /// result or error is dropped, and it writes no edit and reports no error. The lookup it waits for can finish after a
    /// sign-out, and the next identity may have saved a contact with the same key. `expectedIdentity` is the pubky signed in
    /// when Save was tapped; the edit is dropped just as quietly unless it is still signed in when the edit is written.
    func saveContactEdit(
        publicKey: String,
        expectedIdentity: String,
        isSessionCurrent: @escaping @MainActor () -> Bool,
        makeEdit: @MainActor () async throws -> ContactEdit
    ) async throws -> PubkyProfile? {
        // In line with the contact's tag changes: a change queued while this saves applies over it, and neither is lost.
        let key = Self.contactKey(for: publicKey)
        // An edit of a contact removed, or removed while it runs, is dropped before `makeEdit` and after it.
        guard let isListed = listedCheck(key) else { return nil }
        let isCurrent = sessionCheck(isSessionCurrent)
        let isLive: @MainActor () -> Bool = { isCurrent() && isListed() }
        let previousChange = tagChanges[key]
        let (saved, markSaved) = AsyncStream<Void>.makeStream()
        tagChanges[key] = Task<Void, Error> { for await _ in saved {} }
        defer { markSaved.finish() }
        _ = await previousChange?.result
        guard isLive() else { return nil }
        await resolvePendingContactProfile(publicKey: publicKey)
        guard isLive() else { return nil }
        let edit: ContactEdit
        do {
            edit = try await makeEdit()
        } catch {
            guard isLive() else { return nil }
            throw error
        }
        guard isListed() else { return nil }
        return try await updateContact(
            publicKey: publicKey,
            name: edit.name,
            bio: edit.bio,
            imageUrl: edit.imageUrl,
            links: edit.links,
            tags: edit.tags,
            photo: edit.photo,
            expectedIdentity: expectedIdentity,
            isListed: isListed,
            isCurrent: isCurrent
        )
    }

    /// Whether the contact is still the one listed when this was asked: not removed since, nor removed and added back. Nil
    /// when it is removed already.
    private func listedCheck(_ key: String) -> (@MainActor () -> Bool)? {
        guard !removedContactKeys.contains(key) else { return nil }
        let removals = contactRemovals[key, default: 0]
        return { [weak self] in
            guard let self else { return false }
            return !removedContactKeys.contains(key) && contactRemovals[key, default: 0] == removals
        }
    }

    /// Writes the edit for the identity it was made in. `isCurrent` is checked once the signed-in identity is read, with
    /// nothing suspending between that check and the writes. Returns the saved profile, or nil when the edit was dropped.
    @discardableResult
    private func updateContact(
        publicKey: String,
        name: String,
        bio: String,
        imageUrl: String?,
        links: [PubkyProfileLink],
        tags: [String],
        photo: Data? = nil,
        expectedIdentity: String,
        isListed: @MainActor () -> Bool,
        isCurrent: @MainActor () -> Bool
    ) async throws -> PubkyProfile? {
        guard let prefixedKey = PubkyPublicKeyFormat.normalized(publicKey) else { return nil }

        let contactData = PubkyProfileData(
            name: name,
            bio: bio,
            image: photo.map(ContactPhotos.reference) ?? imageUrl,
            links: links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) },
            tags: tags
        )

        guard isCurrent() else { return nil }
        let identity = await currentIdentity()
        guard isCurrent() else {
            Logger.info("Dropped a contact update that a session change overtook", context: "ContactsManager")
            return nil
        }
        guard PubkyPublicKeyFormat.matches(identity, expectedIdentity) else {
            Logger.info("Dropped a contact update for an identity that is no longer signed in", context: "ContactsManager")
            return nil
        }
        guard isListed() else {
            Logger.info("Dropped a contact update for a removed contact", context: "ContactsManager")
            return nil
        }
        let saveEdit = { [contactEdits, currentDate] in
            contactEdits.save(contactData, of: prefixedKey, by: expectedIdentity, now: currentDate())
        }
        if let photo {
            try contactPhotos.save(photo) { _ in saveEdit() }
        } else {
            saveEdit()
        }

        let updatedProfile = contactData.toProfile(publicKey: prefixedKey)
        if let index = contacts.firstIndex(where: { $0.publicKey == prefixedKey }) {
            contacts[index] = PubkyContact(publicKey: prefixedKey, profile: updatedProfile)
            contacts.sort(by: Self.isOrderedByName)
        }

        Logger.info("Updated contact \(PubkyPublicKeyFormat.redacted(prefixedKey))", context: "ContactsManager")
        return updatedProfile
    }

    /// Saves a tag change made on a contact's screen over the contact's latest profile once the changes queued before it
    /// for that contact are done, so each one applies over the tags the last one saved. It first waits for the lookup of a
    /// profile the row is still waiting for, so the save keeps the bio, links and avatar that lookup finds. An edit another
    /// device made counts from its merge, before the row shows it. `shownProfile` stands in when the contact is no longer
    /// listed.
    ///
    /// A change belongs to the session it was queued in. Once `isSessionCurrent` is false, or a reset or another owner's
    /// load has run, it stops quietly: it writes no edit and reports no error. `expectedIdentity` is the pubky
    /// signed in when the change was queued; the change is dropped just as quietly unless it is still signed in.
    func updateContactTags(
        publicKey: String,
        shownProfile: PubkyProfile,
        expectedIdentity: String,
        isSessionCurrent: @escaping @MainActor () -> Bool,
        transform: @escaping ([String]) -> [String]
    ) -> Task<Void, Error> {
        let key = Self.contactKey(for: publicKey)
        // A tag change of a contact removed, or removed while it waits, writes nothing.
        guard let isListed = listedCheck(key) else { return Task<Void, Error> {} }
        let isCurrent = sessionCheck(isSessionCurrent)
        let previousChange = tagChanges[key]
        let change = Task<Void, Error> {
            _ = await previousChange?.result
            // A removal cancels the contact's last queued change.
            guard isCurrent(), isListed(), !Task.isCancelled else { return }
            await resolvePendingContactProfile(publicKey: publicKey)
            guard isCurrent(), isListed(), !Task.isCancelled else { return }
            let latest = contactEdits.edits(of: expectedIdentity)[key]?.profile.toProfile(publicKey: key)
                ?? contacts.first(where: { $0.publicKey == key })?.profile ?? shownProfile
            try await updateContact(
                publicKey: publicKey,
                name: latest.name,
                bio: latest.bio,
                imageUrl: latest.imageUrl,
                links: latest.links,
                tags: transform(latest.tags),
                expectedIdentity: expectedIdentity,
                isListed: isListed,
                isCurrent: isCurrent
            )
        }
        tagChanges[key] = change
        return change
    }

    // MARK: - Delete Contact

    /// The running deletes of each contact in this session. Its screens wait for the delete to finish instead of closing
    /// when a contacts refresh no longer lists it, so the delete's progress and toast stay together.
    private var runningRemovals: [String: Set<UUID>] = [:]
    /// Moves on a sign-out or a switch to another identity, never on the session's first load.
    private var removalSession = 0

    func isRemoving(publicKey: String) -> Bool {
        runningRemovals.keys.contains { PubkyPublicKeyFormat.matches($0, publicKey) }
    }

    /// True while no sign-out, reset or switch has ended the removal session and a sign-in is still the one in force now.
    private func removalCheck() -> @MainActor () -> Bool {
        let session = removalSession
        let signIn = currentSignIn()
        return { [weak self] in signIn != nil && self?.removalSession == session && self?.currentSignIn() == signIn }
    }

    private func endRemovalSession() {
        removalSession += 1
        runningRemovals = [:]
    }

    /// Removes the contact from the allow list, then drops its edit. Also stops the profile lookups of the contact, the
    /// running refresh's and any a screen started. Throws `CancellationError` when a reset or a sign-in change overtook the
    /// removal, leaving the next session's state as it is, and `PaykitContactsError.unconfirmed` when the contact may still go.
    func removeContact(publicKey: String) async throws {
        guard let prefixedKey = PubkyPublicKeyFormat.normalized(publicKey) else {
            throw ContactsManagerError.invalidPublicKey
        }
        let isCurrent = removalCheck()
        guard isCurrent() else { throw CancellationError() }
        let removal = UUID()
        runningRemovals[prefixedKey, default: []].insert(removal)
        defer {
            runningRemovals[prefixedKey]?.remove(removal)
            if runningRemovals[prefixedKey]?.isEmpty == true {
                runningRemovals[prefixedKey] = nil
            }
        }

        let owner = await currentIdentity()
        guard isCurrent() else { throw CancellationError() }
        try await changeInWallet(prefixedKey, isRemoval: true, while: isCurrent) { [self] in
            try await removeFromWallet(prefixedKey, of: owner, isCurrent: isCurrent)
        } worked: { [self] in
            stopProfileLookups(for: [prefixedKey])
            removedContactKeys.insert(prefixedKey)
            contactRemovals[prefixedKey, default: 0] += 1
            tagChanges[prefixedKey]?.cancel()
            tagChanges[prefixedKey] = nil
            if let owner {
                contactEdits.remove([prefixedKey], of: owner)
            }
            contacts.removeAll { $0.publicKey == prefixedKey }

            Logger.info("Removed contact \(PubkyPublicKeyFormat.redacted(prefixedKey))", context: "ContactsManager")
        }
    }

    private static let removalsPerCall = 8

    /// The wallet's removals of each contact of an identity that run at once, as from two screens, and whether the contact stays
    /// noted as deleted when the last of them fails.
    private var walletRemovals: [[String]: (running: Set<UUID>, staysNoted: Bool)] = [:]

    /// Notes the contact as deleted right before the wallet is asked to remove them, so a deletion the app doesn't see end is
    /// known all the same. Once it and every other one under way failed, a contact the wallet still has is no longer noted,
    /// unless Paykit may remove them later, which throws `PaykitContactsError.unconfirmed`. The caller has them leaving before:
    /// noted and with the wallet having them still, they would count as saved again.
    private func removeFromWallet(_ key: String, of owner: String?, isCurrent: @escaping @MainActor () -> Bool) async throws {
        let (removal, id) = (UUID(), [owner ?? "", key])
        defer {
            walletRemovals[id]?.running.remove(removal)
            if walletRemovals[id]?.running.isEmpty == true {
                walletRemovals[id] = nil
            }
        }
        do {
            try await contactsHost.removeContact(publicKey: key, isStillCurrent: { await isCurrent() }, willRemove: { [self] in
                try await noteRemoving(key, of: owner, removal: removal, isCurrent: isCurrent)
            })
            walletRemovals[id]?.staysNoted = true
        } catch {
            try await removalFailed(of: key, of: owner, removal: removal, with: error, isCurrent: isCurrent)
        }
    }

    private func noteRemoving(_ key: String, of owner: String?, removal: UUID, isCurrent: @MainActor () -> Bool) throws {
        guard isCurrent() else { throw CancellationError() }
        let wasNoted = owner.map { deletedContacts.contains(key, of: $0) } ?? false
        if let owner {
            try deletedContacts.add(key, of: owner)
        }
        walletRemovals[[owner ?? "", key], default: ([], wasNoted)].running.insert(removal)
    }

    /// Throws what the failed removal of `key` means.
    private func removalFailed(
        of key: String, of owner: String?, removal: UUID, with error: Error, amongMany: Bool = false, isCurrent: @MainActor () -> Bool
    ) async throws {
        let id = [owner ?? "", key]
        // One that failed before the wallet was asked changed nothing.
        guard walletRemovals[id]?.running.contains(removal) == true else { throw error }
        let isPaused = PaykitWalletPause.isRefusal(error)
        let mayArrive = PaykitWalletService.mayTakeEffect(error)
            || (amongMany && !isPaused && PaykitWalletService.mayTakeEffectAmongMany(error))
        // After a sign-out or switch the wallet open is another one, and a paused one, which removes nobody, lists nobody either.
        let stays = if owner == nil || mayArrive || !isCurrent() {
            false
        } else if isPaused {
            true
        } else {
            await (try? contactsHost.contacts())?.contains { Self.contactKey(for: $0.publicKey) == key } == true
        }
        if !stays {
            walletRemovals[id]?.staysNoted = true
        }
        if let owner, let removals = walletRemovals[id], removals.running == [removal], !removals.staysNoted, isCurrent() {
            deletedContacts.remove(key, of: owner)
        }
        guard mayArrive, !isPaused else { throw error }
        Logger.warn("A contact may still be removed: \(PaykitWalletService.describe(error))", context: "ContactsManager")
        throw PaykitContactsError.unconfirmed
    }

    /// `removeFromWallet` of many in one call. Answers with why each that wasn't removed failed.
    private func removeFromWallet(
        _ keys: [String], of owner: String?, isCurrent: @escaping @MainActor () -> Bool
    ) async -> [String: Error] {
        let removal = UUID()
        let ids = keys.map { [owner ?? "", $0] }
        defer {
            for id in ids {
                walletRemovals[id]?.running.remove(removal)
                if walletRemovals[id]?.running.isEmpty == true {
                    walletRemovals[id] = nil
                }
            }
        }
        var failures = await contactsHost.removeContacts(
            publicKeys: keys, isStillCurrent: { await isCurrent() },
            willRemove: { [self] key in try await noteRemoving(key, of: owner, removal: removal, isCurrent: isCurrent) }
        )
        for key in keys {
            guard let error = failures[key] else {
                walletRemovals[[owner ?? "", key]]?.staysNoted = true
                continue
            }
            do {
                try await removalFailed(of: key, of: owner, removal: removal, with: error, amongMany: true, isCurrent: isCurrent)
            } catch {
                failures[key] = error
            }
        }
        return failures
    }

    /// Stops the running profile refresh and every lookup a screen started first: every contact is going, their reads would
    /// only compete with the removals, and a contact can be added back with a newer profile before one returns. Removes
    /// every contact it can and throws the first failure, leaving listed only the contacts still saved. Throws
    /// `CancellationError` when a reset overtook it, leaving the next session's state as it is, or once its task is cancelled.
    /// `walletGave` gets the contacts the wallet lists, before any is removed, and `contactRemoved` is called after each removal.
    func deleteAllContacts(walletGave: ([String]) -> Void = { _ in }, contactRemoved: () -> Void = {}) async throws {
        let isCurrent = removalCheck()
        guard isCurrent() else { throw CancellationError() }
        stopProfileRefresh()
        stopPendingProfileLookups()
        let saved: [PaykitContactEntry]
        do {
            saved = try await contactsHost.contacts()
        } catch {
            guard isCurrent() else { throw CancellationError() }
            throw error
        }
        let owner = await currentIdentity()
        guard isCurrent() else { throw CancellationError() }

        let keys = saved.map { Self.contactKey(for: $0.publicKey) }
        walletGave(keys)
        var deletedKeys = Set<String>()
        var failure: Error?
        // A reset or another identity's wallet may take over meanwhile; nothing removes that session's contacts.
        // Some in each call, so `contactRemoved` shows that it goes on.
        for start in stride(from: 0, to: keys.count, by: Self.removalsPerCall) where isCurrent() && !Task.isCancelled {
            let cut = Array(keys[start ..< min(start + Self.removalsPerCall, keys.count)])
            cut.forEach { contactLeaving($0, true) }
            defer { cut.forEach { contactLeaving($0, false) } }
            let failures = await removeFromWallet(cut, of: owner, isCurrent: isCurrent)
            for key in cut {
                if let error = failures[key] {
                    if isCurrent() {
                        failure = failure ?? error
                    }
                } else {
                    deletedKeys.insert(key)
                    contactRemoved()
                }
            }
        }
        guard isCurrent() else {
            Logger.info("Kept the contacts a reset loaded while deleting all contacts", context: "ContactsManager")
            throw CancellationError()
        }
        try Task.checkCancellation()
        for key in deletedKeys {
            tagChanges[key]?.cancel()
            tagChanges[key] = nil
            contactRemovals[key, default: 0] += 1
        }
        removedContactKeys.formUnion(deletedKeys)
        if let owner {
            contactEdits.remove(deletedKeys, of: owner)
        }
        contacts.removeAll { deletedKeys.contains($0.publicKey) }
        if let failure {
            throw failure
        }

        // Every saved contact is gone, so clear any local-only state too. An edit merged from another device for a contact
        // not saved here would come back with the next merge otherwise.
        if let owner {
            try contactEdits.edits(of: owner).keys.forEach { try deletedContacts.add($0, of: owner) }
            contactEdits.removeAll(of: owner)
        }
        contacts.removeAll()
        Logger.info("Deleted all contacts", context: "ContactsManager")
    }

    /// For a profile that is gone already, so it ends once `limit` passes without a contact removed, whatever the service
    /// does. Those it couldn't remove, or didn't get to, are noted as deleted all the same, so no import brings them back to a
    /// new profile of this pubky.
    func deleteAllContactsBestEffort(limit: Duration = PaykitWalletService.deletionLimit) async {
        let isCurrent = removalCheck()
        let lastRemoval = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let walletKeys = OSAllocatedUnfairLock(initialState: [String]())
        let result: Result<Void, Error>? = await withDeadline(until: {
            while case let end = lastRemoval.withLock({ $0 }).advanced(by: limit), end > .now {
                try await Task.sleep(until: end, clock: .continuous)
            }
        }) {
            do {
                guard isCurrent() else { throw CancellationError() }
                try await self.deleteAllContacts(
                    walletGave: { keys in walletKeys.withLock { $0 = keys } },
                    contactRemoved: { lastRemoval.withLock { $0 = .now } }
                )
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        switch result {
        case .success:
            return
        case let .failure(error):
            guard !(error is CancellationError) else { return }
            Logger.warn("Continuing after contact cleanup failed: \(error)", context: "ContactsManager")
        case nil:
            Logger.warn("Continuing without the end of the contact cleanup", context: "ContactsManager")
        }
        let owner = await currentIdentity()
        guard isCurrent() else { return }
        if let owner {
            noteAllDeleted(walletKeys.withLock { $0 }, of: owner)
            contactEdits.removeAll(of: owner)
        }
        contacts.removeAll()
    }

    /// Notes `walletKeys` and every contact listed, edited or last seen here as deleted, also while a removal of one is still under
    /// way. With an account the server lost, those last seen can be the only ones this phone still knows.
    private func noteAllDeleted(_ walletKeys: [String], of owner: String) {
        var keys = walletKeys + contacts.map(\.publicKey)
        keys += contactEdits.edits(of: owner).keys
        keys += rememberedContacts.contacts(of: owner).keys
        for key in keys {
            walletRemovals[[owner, key]]?.staysNoted = true
        }
        do {
            try deletedContacts.add(keys, of: owner)
        } catch {
            Logger.warn("Failed to note the deleted contacts: \(error)", context: "ContactsManager")
        }
    }

    // MARK: - Remote Contact Discovery

    /// Returns once the follows are listed. Their names are read after that, and neither the import screens nor the import
    /// wait for them. Stops quietly, with nothing pending, when a sign-out or another identity's load overtakes the discovery.
    @discardableResult
    func prepareImport(profile: PubkyProfile?, publicKey: String) async -> ImportPreparation {
        clearPendingImport()
        useResolvedProfiles(of: publicKey)
        let generation = resolvedProfilesGeneration
        let importGeneration = importGeneration
        await discoverRemoteContacts(publicKey: publicKey)

        // A sign-out, another identity's load or a later import that overtook it owns what is pending now.
        guard generation == resolvedProfilesGeneration, importGeneration == self.importGeneration else { return .overtaken }
        guard !Task.isCancelled else {
            clearPendingImport()
            return .overtaken
        }
        guard !pendingImportContacts.isEmpty else {
            return .none
        }

        pendingImportProfile = profile ?? PubkyProfile.placeholder(publicKey: ensurePubkyPrefix(publicKey))
        return .ready(token: importGeneration)
    }

    /// Lists the pubky.app follows of `publicKey`, with their profiles, as contacts to import.
    func discoverRemoteContacts(publicKey: String) async {
        let fetchRemoteProfile = fetchRemoteProfile
        await discoverRemoteContacts(
            publicKey: publicKey,
            fetchContactKeys: fetchFollows,
            resolveProfile: { try await Self.resolveContactProfile(publicKey: $0, includePlaceholder: true, fetchRemoteProfile: fetchRemoteProfile) }
        )
    }

    func discoverRemoteContacts(
        publicKey: String,
        fetchContactKeys: @escaping @Sendable (String) async throws -> [String],
        resolveProfile: @escaping @Sendable (String) async throws -> PubkyProfile
    ) async {
        let prefixedKey = ensurePubkyPrefix(publicKey)
        let generation = resolvedProfilesGeneration
        let importGeneration = importGeneration
        let isCurrent = { @MainActor [weak self] in
            self?.resolvedProfilesGeneration == generation && self?.importGeneration == importGeneration && !Task.isCancelled
        }

        do {
            let contactKeys = try await Task.detached {
                try await fetchContactKeys(prefixedKey)
            }.value

            Logger.info("Discovered \(contactKeys.count) contacts from pubky.app", context: "ContactsManager")

            // A key listed twice, in either form or case, is one contact.
            var seen = Set<String>()
            let keys = contactKeys.compactMap { key -> String? in
                guard let pk = PubkyPublicKeyFormat.normalized(key), seen.insert(pk).inserted, !PubkyPublicKeyFormat.matches(pk, prefixedKey),
                      !PubkyModerationBot.matches(pk)
                else { return nil }
                return pk
            }

            guard isCurrent() else { return }
            pendingImportContacts = keys.map { PubkyContact(publicKey: $0, profile: .placeholder(publicKey: $0)) }
                .sorted(by: Self.isOrderedByName)
            lookUpImportNames(of: keys, resolveProfile: resolveProfile)
        } catch {
            guard isCurrent() else { return }
            Logger.warn("Failed to discover remote contacts: \(error)", context: "ContactsManager")
            pendingImportContacts = []
        }
    }

    /// A few at a time and each for a limited time. A follow whose name isn't found stays listed under its key.
    private func lookUpImportNames(of keys: [String], resolveProfile: @escaping @Sendable (String) async throws -> PubkyProfile) {
        stopImportLookups()
        let importGeneration = importGeneration
        let timeout = importLookupTimeout
        let isSameSignIn = signInCheck(signedOutIsCurrent: true)
        let isCurrent = { @MainActor [weak self] in isSameSignIn() && self?.importGeneration == importGeneration }
        importLookups = Task { [weak self] in
            await withTaskGroup(of: (String, PubkyProfile?).self) { group in
                let lookUp: @Sendable (String) async -> (String, PubkyProfile?) = { key in
                    await (key, withDeadline(timeout) { try? await resolveProfile(key) } ?? nil)
                }
                var waiting = keys.makeIterator()
                for _ in 0 ..< Self.maxConcurrentImportLookups {
                    guard let key = waiting.next() else { break }
                    group.addTask { await lookUp(key) }
                }
                while let (key, profile) = await group.next() {
                    guard !Task.isCancelled, let self, isCurrent() else { return group.cancelAll() }
                    if let profile, !profile.isPlaceholder {
                        self.collectImportName(profile, of: key, while: isCurrent)
                    }
                    if let key = waiting.next() {
                        group.addTask { await lookUp(key) }
                    }
                }
            }
            guard !Task.isCancelled, isCurrent() else { return }
            self?.showImportNames()
        }
    }

    /// Names are shown in batches, as a list that sorts itself again for each of them never holds still.
    private func collectImportName(_ profile: PubkyProfile, of key: String, while isCurrent: @escaping @MainActor () -> Bool) {
        rememberResolvedProfile(profile, for: key)
        importNames[key] = profile
        guard importNamesFlush == nil else { return }
        importNamesFlush = Task { [weak self] in
            try? await Task.sleep(for: Self.contactRefreshBatchWindow)
            guard !Task.isCancelled, isCurrent() else { return }
            self?.showImportNames()
        }
    }

    private func showImportNames() {
        importNamesFlush?.cancel()
        importNamesFlush = nil
        let names = importNames
        importNames = [:]
        guard !names.isEmpty else { return }
        pendingImportContacts = pendingImportContacts.map { contact in
            names[contact.publicKey].map { PubkyContact(publicKey: contact.publicKey, profile: $0) } ?? contact
        }.sorted(by: Self.isOrderedByName)
        // Contacts imported meanwhile are listed under their keys.
        applyResolvedProfiles(names)
    }

    private func stopImportLookups() {
        importLookups?.cancel()
        importLookups = nil
        importNamesFlush?.cancel()
        importNamesFlush = nil
        importNames = [:]
    }

    /// Looks up the contacts imported under their keys, a few at a time, as their names were at the import. The lookups a
    /// running refresh has under way go on.
    private func lookUpImportedContacts(_ publicKeys: [String]) {
        let covered = profileRefresh.map { $0.pendingKeys.union($0.batchedProfiles.keys) } ?? []
        let keys = publicKeys.filter { !covered.contains($0) }
        guard !keys.isEmpty else { return }
        if profileRefresh == nil {
            startProfileRefresh()
        }
        addProfileLookups(of: keys, atOnce: Self.maxConcurrentImportLookups)
    }

    private struct ResolvedContactProfile {
        let profile: PubkyProfile
        let resolvedAt: Date

        func isFresh(at now: Date) -> Bool {
            let age = now.timeIntervalSince(resolvedAt)
            return age >= 0 && age < ContactsManager.contactProfileFreshness
        }
    }

    /// A background refresh of saved contacts' profiles. `lookups` has each contact it looks up, and `pendingKeys` those
    /// whose lookup has not finished, that no screen's lookup has taken over and that were not removed, whose rows may
    /// still show only the key placeholder.
    private struct ContactProfileRefresh {
        let id: Int
        var pendingKeys: Set<String> = []
        /// One lookup per contact, so removing a contact can cancel its lookup alone.
        var lookups: [String: Task<Void, Never>] = [:]
        /// Every lookup added, in turn, also one replaced by a later lookup of its contact.
        var added: [Task<Void, Never>] = []
        /// Finishes once every lookup has.
        let task: Task<Void, Never>
        /// Profiles found and not applied to the rows yet, applied together once `batchFlush` fires or the refresh ends.
        var batchedProfiles: [String: PubkyProfile] = [:]
        var batchFlush: Task<Void, Never>?

        func cancel() {
            added.forEach { $0.cancel() }
            task.cancel()
            batchFlush?.cancel()
        }
    }

    // MARK: - Contact Profile Resolution

    func fetchContactProfile(publicKey: String, includePlaceholder: Bool = false, retryTransient: Bool = false) async -> PubkyProfile? {
        guard let normalizedKey = PubkyPublicKeyFormat.normalized(publicKey) else {
            return nil
        }

        do {
            return try await resolveContactProfile(publicKey: normalizedKey, includePlaceholder: includePlaceholder, retryTransient: retryTransient)
        } catch {
            return nil
        }
    }

    // MARK: - Helpers

    private func resolveContactProfile(
        publicKey: String,
        includePlaceholder: Bool = false,
        retryTransient: Bool = false
    ) async throws -> PubkyProfile {
        try await Self.resolveContactProfile(
            publicKey: publicKey,
            includePlaceholder: includePlaceholder,
            retryTransient: retryTransient,
            fetchRemoteProfile: fetchRemoteProfile
        )
    }

    nonisolated static let fetchRemoteContactProfile: @Sendable (String) async throws -> PubkyProfile? = {
        try await remoteContactProfile(publicKey: $0)
    }

    /// The contact's pubky.app profile, or nil when it has none. A profile made in Paykit v0.1 before pubky.app may live
    /// only in Bitkit's profile copy, which is read in its place.
    nonisolated static func remoteContactProfile(publicKey: String) async throws -> PubkyProfile? {
        let key = PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
        if let snapshot = try await PubkyService.fetchPubkyProfileWithRevision(publicKey: key) {
            return PubkyProfile(publicKey: key, pubkyProfile: snapshot.profile)
        }
        return try await PubkyService.fetchBitkitProfileCopy(publicKey: key).map {
            try PubkyAppProfileStore.bitkitProfile(from: $0).toProfile(publicKey: key)
        }
    }

    /// A missing profile is never retried. `retryTransient` retries any other failure once and is for user-initiated
    /// lookups only: a key with no pkarr record and a network failure can fail the same way, so a retry in bulk loads
    /// doubles the wait for every contact without a profile.
    nonisolated static func resolveContactProfile(
        publicKey: String,
        includePlaceholder: Bool = false,
        retryTransient: Bool = false,
        fetchRemoteProfile: @Sendable (String) async throws -> PubkyProfile? = ContactsManager.fetchRemoteContactProfile
    ) async throws -> PubkyProfile {
        let prefixedKey = ensurePubkyPrefix(publicKey)
        for attempt in 0 ..< 2 {
            do {
                if let profile = try await fetchRemoteProfile(prefixedKey) {
                    return profile
                }
                throw PubkyServiceError.profileNotFound
            } catch {
                if retryTransient, attempt == 0, isRetryableContactProfileError(error) {
                    Logger.warn(
                        "Retrying contact profile resolution for '\(PubkyPublicKeyFormat.redacted(prefixedKey))' after transient error: \(error)",
                        context: "ContactsManager"
                    )
                    try await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }

                if includePlaceholder, !(error is CancellationError) {
                    let message = Self.isMissingContactsDataError(error)
                        ? "No remote profile found"
                        : "Failed to resolve remote profile"
                    Logger.warn(
                        "\(message) for '\(PubkyPublicKeyFormat.redacted(prefixedKey))', using placeholder: \(error)",
                        context: "ContactsManager"
                    )
                    return PubkyProfile.placeholder(publicKey: prefixedKey)
                }

                Logger.warn(
                    "Failed to resolve contact profile for '\(PubkyPublicKeyFormat.redacted(prefixedKey))': \(error)",
                    context: "ContactsManager"
                )
                throw error
            }
        }

        throw PubkyServiceError.profileNotFound
    }

    private nonisolated static func isRetryableContactProfileError(_ error: Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if case .profileNotFound? = error as? PubkyServiceError {
            return false
        }
        return true
    }

    nonisolated static func isOrderedByName(_ lhs: PubkyContact, _ rhs: PubkyContact) -> Bool {
        lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
    }

    private nonisolated static func contactKey(for publicKey: String) -> String {
        PubkyPublicKeyFormat.normalized(publicKey) ?? ensurePubkyPrefix(publicKey)
    }

    nonisolated static func isMissingContactsDataError(_ error: Error) -> Bool {
        if case .profileNotFound = error as? PubkyServiceError {
            return true
        }

        if let appError = error as? AppError,
           isMissingContactsDataMessage(appError.debugMessage)
        {
            return true
        }

        let nsError = error as NSError

        if nsError.domain == NSCocoaErrorDomain {
            let cocoaCode = CocoaError.Code(rawValue: nsError.code)
            if cocoaCode == .fileNoSuchFile || cocoaCode == .fileReadNoSuchFile {
                return true
            }
        }

        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
            return true
        }

        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorFileDoesNotExist {
            return true
        }

        if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMissingContactsDataError(underlyingError)
        }

        if isMissingContactsDataMessage(String(describing: error))
            || isMissingContactsDataMessage(String(reflecting: error))
        {
            return true
        }

        if isMissingContactsDataMessage(error.localizedDescription) {
            return true
        }

        return false
    }

    private nonisolated static func isMissingContactsDataMessage(_ message: String?) -> Bool {
        guard let message else {
            return false
        }

        let normalized = message.lowercased()
        return normalized.contains("404")
            || normalized.contains("no such file")
            || normalized.contains("does not exist")
            || normalized.contains("profile not found")
            || normalized.contains("profilenotfound")
            || (normalized.contains("fetch failed") && normalized.contains("not found"))
    }
}

private extension PubkyProfile {
    /// Compares everything a contact's row and screen show. A `PubkyProfileLink` gets a new id each time one is made, so
    /// links compare by label and URL.
    func hasSameContent(as other: PubkyProfile) -> Bool {
        publicKey == other.publicKey && name == other.name && bio == other.bio && imageUrl == other.imageUrl
            && tags == other.tags && status == other.status
            && links.map(\.label) == other.links.map(\.label) && links.map(\.url) == other.links.map(\.url)
    }
}

extension ContactsManager {
    /// The one wait for the Paykit wallet that contacts are read from and saved to: returns whether it opened within
    /// `limit`, the same as on Android. Throws `CancellationError` when the caller is cancelled or the link is no longer
    /// wanted, such as after a newer link, a sign-out or a profile deletion.
    nonisolated static func awaitWallet(
        limit: Duration = .seconds(30),
        poll: Duration = .milliseconds(250),
        isWanted: @MainActor () -> Bool = { true },
        isOpen: () async -> Bool = { await PaykitWalletService.shared.nativeWallet != nil }
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        while true {
            guard await isWanted() else { throw CancellationError() }
            let isOpen = await isOpen()
            // The check can outlast a sign-out or deletion, whose link then gets no answer.
            guard await isWanted() else { throw CancellationError() }
            if isOpen {
                return true
            }
            guard clock.now < deadline else { return false }
            try await Task.sleep(for: poll)
        }
    }
}
