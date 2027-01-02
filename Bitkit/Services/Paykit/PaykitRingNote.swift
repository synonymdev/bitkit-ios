import Foundation

/// What Bitkit knows of who manages a pubky made in Bitkit, beside the enrollment marker, which a refused first enrollment drops. Only
/// an answer of Paykit's or the homeserver's writes it. No backup has it, and it goes with the identity and with a wipe.
struct PaykitRingNote: Codable, Equatable {
    var pubky: String
    var isSignedElsewhere = false
    var isSessionRefused = false

    /// The entry as the keychain has it; replaceable in tests.
    @TaskLocal static var stored: @Sendable () throws -> Data? = { try Keychain.load(key: .paykitRingNote) }

    /// Writes the entry, or deletes it for nil; replaceable in tests.
    @TaskLocal static var write: @Sendable (Data?) throws -> Void = { data in
        if let data {
            try Keychain.upsert(key: .paykitRingNote, data: data)
        } else {
            try Keychain.delete(key: .paykitRingNote)
        }
    }

    /// Nil where there is none or it can't be read.
    static func load() -> PaykitRingNote? {
        try? kept()
    }

    /// As `load`, but it throws where the keychain doesn't give the entry out, which isn't the same as none. A damaged one is none.
    static func kept() throws -> PaykitRingNote? {
        try stored().flatMap { try? JSONDecoder().decode(PaykitRingNote.self, from: $0) }
    }

    /// The note of `pubky`, which starts anew where it names another.
    static func update(_ pubky: String, _ change: (inout PaykitRingNote) -> Void) {
        changing { updated($0, of: pubky, change) }
    }

    /// As `update`, but what must not get lost: it throws where it can't be saved.
    static func save(_ pubky: String, _ change: (inout PaykitRingNote) -> Void) throws {
        try saving { updated($0, of: pubky, change) }
    }

    private static func updated(_ note: PaykitRingNote?, of pubky: String, _ change: (inout PaykitRingNote) -> Void) -> PaykitRingNote {
        var next = note.flatMap { PubkyPublicKeyFormat.matches($0.pubky, pubky) ? $0 : nil }
            ?? PaykitRingNote(pubky: PubkyPublicKeyFormat.normalized(pubky) ?? pubky)
        change(&next)
        return next
    }

    /// Bitkit signs for its pubky again, as far as that goes.
    static func forget(_ flag: WritableKeyPath<PaykitRingNote, Bool>) {
        changing { note in
            var next = note
            next?[keyPath: flag] = false
            return next
        }
    }

    /// Another identity is signed in: a note of any but `pubky` goes.
    static func forgetOthers(than pubky: String?) {
        changing { note in note.flatMap { PubkyPublicKeyFormat.matches($0.pubky, pubky) ? $0 : nil } }
    }

    /// The identity left this phone. Deleted whatever can be read of it.
    static func remove() {
        do {
            try KeychainPaykitEnrollmentStateStore().changing { try write(nil) }
        } catch {
            Logger.warn("Who manages the pubky not removed: \(error)", context: "PaykitRingNote")
        }
    }

    private static func changing(_ change: (PaykitRingNote?) -> PaykitRingNote?) {
        do {
            try saving(change)
        } catch {
            Logger.warn("Who manages the pubky not kept: \(error)", context: "PaykitRingNote")
        }
    }

    /// Under the enrollment marker's lock, so one change holds both. A note the keychain doesn't give out now stays as it is, and one
    /// that isn't a note is dropped.
    private static func saving(_ change: (PaykitRingNote?) -> PaykitRingNote?) throws {
        try KeychainPaykitEnrollmentStateStore().changing {
            let data = try stored()
            let note = data.flatMap { try? JSONDecoder().decode(PaykitRingNote.self, from: $0) }
            let next = change(note)
            guard next != note || note == nil && data != nil else { return }
            if let next, next.isSignedElsewhere || next.isSessionRefused {
                try write(JSONEncoder().encode(next))
            } else {
                try write(nil)
            }
        }
    }
}

/// What is known of who manages a pubky, by its enrollment marker and by the note. The one place that joins them.
struct PaykitRingKnowledge {
    /// The marker of this pubky, nil where there is none or it is another's.
    var marker: PaykitEnrollmentState?
    var isSignedElsewhere = false
    var isSessionRefused = false
    /// Refused, and Ring hasn't approved since.
    var waitsForRing = false

    static func of(
        _ pubky: String?, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore(),
        note: () throws -> PaykitRingNote? = { PaykitRingNote.load() }, damagedCountsAsNone: Bool = false
    ) throws -> Self {
        // Before the note: one that is dropped meanwhile has left there what it said.
        let saved = try damagedCountsAsNone ? store.loadUndamaged() : store.load()
        let marker = saved.flatMap { PubkyPublicKeyFormat.matches($0.identity, pubky) ? $0 : nil }
        let note = try note().flatMap { PubkyPublicKeyFormat.matches($0.pubky, pubky) ? $0 : nil }
        return Self(
            marker: marker,
            isSignedElsewhere: marker?.isSignedElsewhere == true || note?.isSignedElsewhere == true,
            isSessionRefused: marker?.isSessionRefused == true || note?.isSessionRefused == true,
            // An approval the marker knows of is newer than the note's refusal, which may not have been cleared.
            waitsForRing: marker?.waitsForRingAfterRefusal == true
                || note?.isSessionRefused == true && marker?.isApprovedSinceRefusal != true
        )
    }
}
