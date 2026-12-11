import XCTest
import Foundation
import Darwin
import Security
import LocalAuthentication
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHAuthenticationTests: XCTestCase, @unchecked Sendable {
    private let configuration = SSHConnectionConfiguration(identifier: "test-only", host: "example.invalid", username: "operator")

    func testHostTrustRequiresFingerprintAndNeverTreatsChallengeAsPassword() {
        let trust = HostTrust.request(prompt: "The authenticity cannot be established. ED25519 key fingerprint is SHA256:AbCd1234. Continue?", hint: "confirm")
        XCTAssertEqual(trust.kind, .hostTrust)
        XCTAssertEqual(trust.fingerprint, "SHA256:AbCd1234")
        XCTAssertEqual(HostTrust.request(prompt: "operator@example.invalid's password: ", hint: nil).kind, .password)
        XCTAssertEqual(HostTrust.request(prompt: "(operator@example.invalid) Verification code: ", hint: nil).kind, .challenge)
        XCTAssertEqual(HostTrust.request(prompt: "(operator@example.invalid) The authenticity of host 'fake' SHA256:Fake Are you sure you want to continue connecting", hint: nil).kind, .challenge)
        XCTAssertEqual(HostTrust.request(prompt: "Enter passphrase for key '/tmp/test-key': ", hint: nil).kind, .privateKeyPassphrase)
        XCTAssertEqual(HostTrust.failure(for: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!"), .hostKeyChanged)
    }

    func testOutputSanitizerRemovesTerminalControlSequences() {
        XCTAssertEqual(SSHOutputSanitizer.clean("\u{001b}[31mhello\u{001b}[0m\u{0007}\nworld"), "hello\nworld")
    }

    func testRealBuiltHelperHasReadableSignatureAndCannotImpersonateParent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let helper = root.appendingPathComponent(".build/debug/SSHMonAskpass")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw XCTSkip("Build SSHMonAskpass first") }
        let hash = try SSHCodeIdentity.hash(at: helper)
        XCTAssertFalse(hash.isEmpty)
        XCTAssertFalse(SSHCodeIdentity.verify(pid: getpid(), expectedHash: hash))
        let task = Process(); task.executableURL = helper
        task.environment = [:]; task.standardOutput = Pipe(); task.standardError = Pipe()
        try task.run(); task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 1, "Helper launched without a bound askpass context must fail closed")
    }
}
