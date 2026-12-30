@testable import Bitkit
import XCTest

@MainActor
final class NewPubkyLookTests: XCTestCase {
    private let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5ksq5y"
    private let started = ContinuousClock.now

    private var answer: Result<Bool, Error> = .success(true)
    private var time: Duration = .zero
    private var looks = 0
    private var reads = 0
    private var discards = 0

    private lazy var subject = NewPubkyLook(
        look: { [unowned self] _ in
            looks += 1
            return try answer.get()
        },
        discard: { [unowned self] in discards += 1 },
        now: { [unowned self] in started + time }
    )

    private var existing: PubkyProfile {
        PubkyProfile(publicKey: publicKey, name: "Alice", bio: "", imageUrl: nil, links: [], tags: [], status: nil)
    }

    func testAPubkyWithoutARecordHasNoProfileRead() async {
        let profile = await openPage()

        XCTAssertNil(profile)
        XCTAssertEqual(looks, 1)
        XCTAssertEqual(reads, 0)
    }

    func testAPubkyWithARecordHasItsProfileReadAndOfferedForRestore() async {
        answer = .success(false)

        let profile = await openPage()

        XCTAssertEqual(profile?.name, "Alice")
        XCTAssertEqual(reads, 1)
    }

    func testAFailedLookReadsTheProfile() async {
        answer = .failure(PubkyServiceError.sessionNotActive)

        let profile = await openPage()

        XCTAssertEqual(profile?.name, "Alice")
        XCTAssertEqual(reads, 1)
    }

    func testAnOldAnswerIsRenewedOnce() async {
        _ = await openPage()

        time = NewPubkyLook.renewAfter - .seconds(1)
        XCTAssertNil(subject.renew(publicKey: publicKey))

        time = NewPubkyLook.renewAfter
        await subject.renew(publicKey: publicKey)?.value
        XCTAssertEqual(looks, 2)

        time = NewPubkyLook.renewAfter * 3
        XCTAssertNil(subject.renew(publicKey: publicKey))
    }

    func testThereIsNothingToRenewAfterARecordWasFound() async {
        answer = .success(false)
        _ = await openPage()

        time = NewPubkyLook.renewAfter
        XCTAssertNil(subject.renew(publicKey: publicKey))
    }

    func testLeavingThePageDiscardsTheAnswer() async {
        _ = await openPage()

        subject.leave()

        XCTAssertEqual(discards, 1)
        time = NewPubkyLook.renewAfter
        XCTAssertNil(subject.renew(publicKey: publicKey))
    }

    private func openPage() async -> PubkyProfile? {
        await subject.profile(publicKey: publicKey) {
            reads += 1
            return existing
        }
    }
}
