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
    private var readWithRecord: Bool?
    private var duringSetUp: () -> Void = {}
    private var duringLook: () async -> Void = {}

    private lazy var subject = makeLook()

    /// The look of one form. Every one asks and is counted here.
    private func makeLook() -> NewPubkyLook {
        NewPubkyLook(
            setUp: { [unowned self] in duringSetUp() },
            look: { [unowned self] _ in
                looks += 1
                let given = answer
                await duringLook()
                return try given.get()
            },
            discard: { [unowned self] in discards += 1 },
            now: { [unowned self] in started + time }
        )
    }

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
        XCTAssertEqual(readWithRecord, true)
    }

    func testAFailedLookReadsTheProfile() async {
        answer = .failure(PubkyServiceError.sessionNotActive)

        let profile = await openPage()

        XCTAssertEqual(profile?.name, "Alice")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(readWithRecord, false)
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

    func testAPageLeftWhileTheClientIsSetUpLooksAndReadsNothing() async {
        duringSetUp = { [unowned self] in subject.leave() }

        let profile = await openPage()

        XCTAssertNil(profile)
        XCTAssertEqual(looks, 0)
        XCTAssertEqual(reads, 0)
    }

    func testAnAnswerThatComesAfterLeavingIsDiscarded() async {
        duringLook = { [unowned self] in subject.leave() }

        _ = await openPage()

        XCTAssertEqual(discards, 2)
        time = NewPubkyLook.renewAfter
        XCTAssertNil(subject.renew(publicKey: publicKey))
    }

    func testARecordFoundAfterLeavingIsNotRead() async {
        answer = .success(false)
        duringLook = { [unowned self] in subject.leave() }

        let profile = await openPage()

        XCTAssertNil(profile)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(discards, 2)
    }

    func testARenewalThatAnswersAfterLeavingIsDiscarded() async {
        _ = await openPage()
        duringLook = { [unowned self] in subject.leave() }

        time = NewPubkyLook.renewAfter
        await subject.renew(publicKey: publicKey)?.value

        XCTAssertEqual(looks, 2)
        XCTAssertEqual(discards, 2)
    }

    func testAPageThatComesBackLooksAgain() async {
        _ = await openPage()
        subject.leave()

        subject.enter()
        _ = await openPage()

        XCTAssertEqual(looks, 2)
        XCTAssertEqual(discards, 1)
    }

    func testALeftVisitsLateAnswerLeavesTheNextOneAlone() async {
        let (answered, answers) = AsyncStream<Void>.makeStream()
        answer = .success(false)
        duringLook = { for await _ in answered {} }
        let first = Task { await openPage() }
        await eventually("the first visit looks") { looks == 1 }

        subject.leave()
        subject.enter()
        answer = .success(true)
        duringLook = {}
        _ = await openPage()
        answers.finish()
        let profile = await first.value

        XCTAssertNil(profile)
        XCTAssertEqual(reads, 0)
        time = NewPubkyLook.renewAfter
        await subject.renew(publicKey: publicKey)?.value
        XCTAssertEqual(looks, 3)
    }

    func testALeftFormsLateAnswerLeavesTheNextFormsOneAlone() async {
        let (answered, answers) = AsyncStream<Void>.makeStream()
        duringLook = { for await _ in answered {} }
        let first = Task { await openPage() }
        await eventually("the first form looks") { looks == 1 }

        subject.leave()
        duringLook = {}
        _ = await openPage(makeLook())
        answers.finish()
        _ = await first.value

        XCTAssertEqual(discards, 1)
    }

    private func openPage(_ form: NewPubkyLook? = nil) async -> PubkyProfile? {
        await (form ?? subject).profile(publicKey: publicKey) { hasRecord in
            reads += 1
            readWithRecord = hasRecord
            return existing
        }
    }
}
