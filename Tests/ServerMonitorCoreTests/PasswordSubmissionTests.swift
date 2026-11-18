import XCTest
@testable import ServerMonitorCore

final class PasswordSubmissionTests: XCTestCase {
    private func request(_ kind: SSHAuthenticationRequest.Kind = .password,
                         prompt: String = "pi@10.10.3.2's password: ") -> SSHAuthenticationRequest {
        .init(kind: kind, prompt: prompt)
    }
    func testTypedPasswordIsSingleUseAndPreservesRememberChoice() {
        let entry = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "synthetic", remember: true)
        guard case .provide(let password, let remember)? = entry.response(for: request()) else { return XCTFail("Expected form password") }
        XCTAssertEqual(password, "synthetic"); XCTAssertTrue(remember)
        XCTAssertNil(entry.response(for: request()))
    }
    func testHostConfirmationPreservesPasswordButJumpHostCannotReceiveIt() {
        let entry = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "synthetic", remember: false)
        XCTAssertNil(entry.response(for: request(.hostTrust, prompt: "Confirm fingerprint")))
        XCTAssertNotNil(entry.response(for: request()))
        let other = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "synthetic", remember: false)
        XCTAssertNil(other.response(for: request(prompt: "pi@jump.example's password: ")))
        XCTAssertNil(other.response(for: request()))
    }
    func testMFAAndDifferentUsersRequireExplicitInput() {
        for prompt in [request(.challenge, prompt: "Password or OTP:"), request(prompt: "root@10.10.3.2's password: ")] {
            let entry = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "synthetic", remember: false)
            XCTAssertNil(entry.response(for: prompt)); XCTAssertNil(entry.response(for: request()))
        }
    }
    func testDiscardAndUnknownUsernamePreventAutofill() {
        let entry = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "synthetic", remember: false)
        entry.discard(); XCTAssertNil(entry.response(for: request()))
        let alias = PasswordSubmission(host: "server-alias", username: "", password: "synthetic", remember: false)
        XCTAssertNil(alias.response(for: request()))
    }

    func testTargetBoundKeyboardInteractivePasswordUsesFormInput() {
        let entry = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "synthetic", remember: true)
        let prompt = HostTrust.request(prompt: "(pi@10.10.3.2) Password: ", hint: nil)
        XCTAssertEqual(prompt.kind, .password)
        guard case .provide(let value, let remember)? = entry.response(for: prompt) else {
            return XCTFail("A target-bound ordinary password must not prompt twice")
        }
        XCTAssertEqual(value, "synthetic"); XCTAssertTrue(remember)
        XCTAssertNil(entry.response(for: prompt))
        for text in ["Password:", "(pi@10.10.3.2) Verification code: ",
                     "(pi@10.10.3.2) Password and OTP: ", "(pi@10.10.3.2) New password: "] {
            XCTAssertEqual(HostTrust.request(prompt: text, hint: nil).kind, .challenge)
        }
    }

    @MainActor func testSavedFormCanStartLaterFromItsOwnPanelOnlyOnce() {
        let staged = PendingPasswordStore(), host = UUID(), otherHost = UUID()
        let entry = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "synthetic", remember: false)
        staged.set(entry, for: host)
        XCTAssertTrue(staged.contains(host)); XCTAssertNil(staged.take(for: otherHost))
        let pending = staged.take(for: host)
        XCTAssertFalse(staged.contains(host)); XCTAssertNil(staged.take(for: host))
        XCTAssertNotNil(pending?.response(for: request()))
        XCTAssertNil(pending?.response(for: request()))
    }

    @MainActor func testReplacingOrDeletingStagedFormDiscardsOldPassword() {
        let staged = PendingPasswordStore(), host = UUID(), otherHost = UUID()
        let old = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "old-synthetic", remember: false)
        let new = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "new-synthetic", remember: false)
        staged.set(old, for: host); staged.set(new, for: host)
        XCTAssertNil(old.response(for: request()))
        staged.discard(for: otherHost); XCTAssertTrue(staged.contains(host))
        staged.discard(for: host); XCTAssertNil(new.response(for: request()))
        XCTAssertFalse(staged.contains(host))
    }

    @MainActor func testAppExitClearsAllUnsubmittedPasswords() {
        let staged = PendingPasswordStore()
        let first = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "first-synthetic", remember: false)
        let second = PasswordSubmission(host: "10.10.3.2", username: "pi", password: "second-synthetic", remember: false)
        staged.set(first, for: UUID()); staged.set(second, for: UUID())
        staged.discardAll()
        XCTAssertNil(first.response(for: request())); XCTAssertNil(second.response(for: request()))
    }
}
