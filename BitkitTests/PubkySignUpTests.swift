@testable import Bitkit
import BitkitCore
import XCTest

final class PubkySignUpTests: XCTestCase {
    /// Hands out a new code each time, and answers the sign-ups in turn; one past the last succeeds.
    private actor Backend {
        private var answers: [Error]
        private let signInError: Error?
        private(set) var codesHandedOut = 0
        private(set) var codesUsed: [String?] = []
        private(set) var signIns = 0

        init(_ answers: [Error], signInError: Error? = nil) {
            self.answers = answers
            self.signInError = signInError
        }

        func findHomeserver() -> PubkySignUp.Homeserver {
            codesHandedOut += 1
            return PubkySignUp.Homeserver(publicKey: "homeserver", signupCode: "code\(codesHandedOut)")
        }

        func register(_ homeserver: PubkySignUp.Homeserver) throws {
            codesUsed.append(homeserver.signupCode)
            guard !answers.isEmpty else { return }
            throw answers.removeFirst()
        }

        func signIn() throws {
            signIns += 1
            if let signInError {
                throw signInError
            }
        }
    }

    private let noAnswer = PubkyError.Transport(reason: "timeout")

    private func signUp(_ backend: Backend, isOver: Bool = false) -> PubkySignUp {
        PubkySignUp(
            checkEpoch: { _ in
                if isOver {
                    throw PubkyServiceError.identityChanged
                }
            },
            findHomeserver: { await backend.findHomeserver() },
            register: { _, homeserver, _ in try await backend.register(homeserver) },
            signIn: { _, _ in try await backend.signIn() },
            retryDelay: .milliseconds(1)
        )
    }

    func testAnUnansweredSignUpIsTriedAgainWithTheSameCode() async throws {
        let backend = Backend([noAnswer, noAnswer])

        try await signUp(backend).signUpOrSignIn(secretKeyHex: "key", epoch: 0)

        let codes = await backend.codesUsed
        XCTAssertEqual(codes, ["code1", "code1", "code1"])
        let signIns = await backend.signIns
        XCTAssertEqual(signIns, 0)
    }

    func testAfterThreeUnansweredTriesTheUsersNextTryUsesTheSameCode() async throws {
        let backend = Backend([noAnswer, noAnswer, noAnswer])
        let signUp = signUp(backend)

        do {
            try await signUp.signUpOrSignIn(secretKeyHex: "key", epoch: 0)
            XCTFail("Three unanswered tries end the sign-up")
        } catch {
            guard case PubkyError.Transport = error else { return XCTFail("\(error)") }
        }
        var codes = await backend.codesUsed
        XCTAssertEqual(codes, ["code1", "code1", "code1"])
        let signIns = await backend.signIns
        XCTAssertEqual(signIns, 0, "An unanswered sign-up says nothing about an account")

        try await signUp.signUpOrSignIn(secretKeyHex: "key", epoch: 0)
        codes = await backend.codesUsed
        XCTAssertEqual(codes.last, "code1")
    }

    func testASpentOrRejectedCodeIsNeverUsedAgain() async throws {
        let backend = Backend([PubkyError.SignupCodeRejected])
        let signUp = signUp(backend)

        for _ in 0 ..< 3 {
            try await signUp.signUpOrSignIn(secretKeyHex: "key", epoch: 0)
        }

        let codes = await backend.codesUsed
        XCTAssertEqual(codes, ["code1", "code2", "code3"])
    }

    func testAPubkyWithAnAccountElsewhereSignsIn() async throws {
        let backend = Backend([PubkyError.Refused(reason: "another homeserver")])

        try await signUp(backend).signUpOrSignIn(secretKeyHex: "key", epoch: 0)

        let signIns = await backend.signIns
        XCTAssertEqual(signIns, 1)
        let codes = await backend.codesUsed
        XCTAssertEqual(codes.count, 1)
    }

    func testWhenSignInFailsTooTheUserLearnsWhyTheSignUpFailed() async {
        let backend = Backend([PubkyError.Refused(reason: "sign-up")], signInError: PubkyError.Identity(reason: "sign-in"))

        do {
            try await signUp(backend).signUpOrSignIn(secretKeyHex: "key", epoch: 0)
            XCTFail("Neither worked")
        } catch {
            guard case PubkyError.Refused = error else { return XCTFail("\(error)") }
        }
    }

    func testASignUpThatASignOutEndedAsksForNoCode() async {
        let backend = Backend([])

        do {
            try await signUp(backend, isOver: true).signUpOrSignIn(secretKeyHex: "key", epoch: 0)
            XCTFail("The sign-out ended the sign-up")
        } catch {
            guard case PubkyServiceError.identityChanged = error else { return XCTFail("\(error)") }
        }

        let codes = await backend.codesHandedOut
        XCTAssertEqual(codes, 0)
        let signIns = await backend.signIns
        XCTAssertEqual(signIns, 0)
    }

    func testASignOutDuringTheSignUpNeverSignsIn() async {
        let backend = Backend([PubkyServiceError.identityChanged])

        do {
            try await signUp(backend).signUpOrSignIn(secretKeyHex: "key", epoch: 0)
            XCTFail("The sign-out ended the sign-up")
        } catch {
            guard case PubkyServiceError.identityChanged = error else { return XCTFail("\(error)") }
        }
        let signIns = await backend.signIns
        XCTAssertEqual(signIns, 0)
    }
}
