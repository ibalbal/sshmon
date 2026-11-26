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

    func testUnverifiedHostCannotBeApproved() {
        let broker = SSHAuthenticationBroker(configuration: configuration, store: MemoryCredentials()) { _ in .approveHost }
        XCTAssertNil(broker.handle(.init(token: "unused", prompt: "Continue connecting?", hint: "confirm")).value)
        XCTAssertEqual(broker.handle(.init(token: "unused", prompt: "Fingerprint SHA256:AbCd1234", hint: "confirm")).value, "yes")
    }

    func testSecretIsNotPersistedBeforeSuccessfulAuthentication() {
        let store = MemoryCredentials()
        let broker = SSHAuthenticationBroker(configuration: configuration, store: store) { _ in
            .provide("synthetic-test-secret", remember: true)
        }
        let reply = broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil))
        XCTAssertEqual(reply.value, "synthetic-test-secret")
        XCTAssertEqual(store.count, 0, "An incorrect password must never be saved merely because it was entered")
        XCTAssertFalse(broker.redact("prefix synthetic-test-secret suffix").contains("synthetic-test-secret"))
        XCTAssertTrue(broker.persistAfterAuthentication())
        XCTAssertEqual(store.count, 1)
    }

    func testMFAResponseIsNeverPersistedAndDoesNotReusePassword() {
        let store = MemoryCredentials()
        let broker = SSHAuthenticationBroker(configuration: configuration, store: store) { request in
            XCTAssertEqual(request.kind, .challenge)
            XCTAssertFalse(request.canRemember)
            return .provide("123456", remember: true)
        }
        XCTAssertEqual(broker.handle(.init(token: "unused", prompt: "(operator@example.invalid) OTP: ", hint: nil)).value, "123456")
        XCTAssertTrue(broker.persistAfterAuthentication())
        XCTAssertEqual(store.count, 0)
    }

    func testBackgroundAuthenticationRequirementIsNotReportedAsUserCancellation() {
        let reason = CancellationReason()
        let broker = SSHAuthenticationBroker(configuration: configuration, store: MemoryCredentials()) { _ in .requireUserInteraction }
        broker.setCancellationHandler { reason.set($0) }
        XCTAssertNil(broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil)).value)
        XCTAssertEqual(reason.value, .authenticationRequired)
    }

    func testKeyboardInteractivePasswordCanUseTypedPasswordAndRememberAfterAuthentication() {
        let store = MemoryCredentials()
        let password = PasswordSubmission(host: "example.invalid", username: "operator", password: "synthetic", remember: true)
        let broker = SSHAuthenticationBroker(configuration: configuration, store: store) { request in
            password.response(for: request) ?? .cancel
        }
        XCTAssertEqual(broker.handle(.init(token: "unused", prompt: "(operator@example.invalid) Password: ", hint: nil)).value, "synthetic")
        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(broker.persistAfterAuthentication()); XCTAssertEqual(store.count, 1)
    }

    func testConnectionFailureKeepsStageAndRetryCategoryWithoutLeakingSecret() {
        let broker = SSHAuthenticationBroker(configuration: configuration, store: MemoryCredentials()) { _ in
            .provide("synthetic-sensitive", remember: false)
        }
        _ = broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil))
        let failure = SSHConnectionFailure(reason: .connectionFailed, stage: .multiplexing,
            redactedDiagnostic: broker.redact("\u{001b}[31mMaster refused session request\u{001b}[0m synthetic-sensitive"))
        XCTAssertEqual(failure.reason, .connectionFailed); XCTAssertEqual(failure.stage, .multiplexing)
        XCTAssertTrue(failure.localizedDescription.contains("Master refused session request"))
        XCTAssertFalse(failure.localizedDescription.contains("synthetic-sensitive"))
        XCTAssertFalse(failure.localizedDescription.contains("\u{001b}"))
        let bounded = SSHConnectionFailure(reason: .invalidMetrics, stage: .collection,
            redactedDiagnostic: String(repeating: "x", count: 10_000))
        XCTAssertEqual(bounded.diagnostic.count, 4_096)
    }

    func testCompletedConnectionCannotResaveCredentialAfterForgetFence() {
        let store = MemoryCredentials()
        let broker = SSHAuthenticationBroker(configuration: configuration, store: store) { _ in
            .provide("synthetic", remember: true)
        }
        _ = broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil))
        broker.finishPersistence()
        XCTAssertTrue(broker.persistAfterAuthentication())
        XCTAssertEqual(store.count, 0)
    }

    func testCancellationFenceWaitsForInFlightSaveBeforeForget() {
        let store = BlockingCredentials()
        let broker = SSHAuthenticationBroker(configuration: configuration, store: store) { _ in
            .provide("synthetic", remember: true)
        }
        _ = broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil))
        let saved = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { _ = broker.persistAfterAuthentication(); saved.signal() }
        guard store.saveStarted.wait(timeout: .now() + 2) == .success else {
            store.allowSave.signal(); return XCTFail("Controlled save did not start")
        }
        defer { store.allowSave.signal() }
        broker.stop()
        let forgotten = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            broker.finishPersistence()
            try? store.delete(prefix: "")
            forgotten.signal()
        }
        XCTAssertEqual(forgotten.wait(timeout: .now() + 0.05), .timedOut,
                       "Forget must wait until the in-flight Keychain save has finished")
        store.allowSave.signal()
        XCTAssertEqual(saved.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(forgotten.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(broker.persistAfterAuthentication())
        XCTAssertEqual(store.count, 0, "A late frame must not re-save after forget")
    }

    func testKeychainSaveFailureDoesNotDiscardAuthenticationResponse() {
        let store = MemoryCredentials(failSaving: true)
        let broker = SSHAuthenticationBroker(configuration: configuration, store: store) { _ in .provide("synthetic", remember: true) }
        XCTAssertEqual(broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil)).value, "synthetic")
        XCTAssertFalse(broker.persistAfterAuthentication())
    }

    func testForcedReentryBypassesSavedCredentials() throws {
        let store = MemoryCredentials()
        var config = configuration
        let reference = SSHCredentialReference.make(config, prompt: "operator@example.invalid's password: ")
        try store.save("old-synthetic", reference: reference)
        config.useSavedCredentials = false
        let broker = SSHAuthenticationBroker(configuration: config, store: store) { _ in .provide("new-synthetic", remember: false) }
        XCTAssertEqual(broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil)).value, "new-synthetic")
    }

    func testCancellationRejectsWithoutPromptAndNewlineSecretIsRejected() {
        let broker = SSHAuthenticationBroker(configuration: configuration, store: MemoryCredentials()) { _ in .provide("bad\nsecret", remember: true) }
        XCTAssertNil(broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil)).value)
        broker.stop()
        XCTAssertNil(broker.handle(.init(token: "unused", prompt: "operator@example.invalid's password: ", hint: nil)).value)
    }

    func testArgumentsKeepHostValidationAndAuthenticationModes() throws {
        var config = configuration
        config.authentication = .password
        let arguments = SSHArguments.make(config)
        XCTAssertTrue(arguments.contains("BatchMode=no"))
        XCTAssertTrue(arguments.contains("StrictHostKeyChecking=ask"))
        XCTAssertTrue(arguments.contains("NumberOfPasswordPrompts=1"))
        XCTAssertEqual(Array(arguments.suffix(2)), ["example.invalid", "LC_ALL=C sh -s"])
        XCTAssertFalse(arguments.contains("synthetic-test-secret"))
        for host in ["-oProxyCommand=evil", "example.invalid;id", "$(id)", "host with spaces", "root@host"] {
            config.host = host
            XCTAssertThrowsError(try SSHArguments.validate(config))
        }
    }

    func testCredentialReferencesAreTargetAndPromptBound() {
        let first = SSHCredentialReference.make(configuration, prompt: "password")
        var other = configuration; other.username = "another"
        XCTAssertNotEqual(first, SSHCredentialReference.make(other, prompt: "password"))
        XCTAssertNotEqual(first, SSHCredentialReference.make(configuration, prompt: "otp"))
        XCTAssertFalse(first.contains("operator"))
        var isolated = configuration; isolated.usesSSHConfig = false
        XCTAssertNotEqual(first, SSHCredentialReference.make(isolated, prompt: "password"))
        let isolatedArgs = SSHArguments.make(isolated)
        XCTAssertTrue(isolatedArgs.contains("-F"))
        XCTAssertTrue(isolatedArgs.contains("/dev/null"))
    }

    func testForgetServerDeletesEveryContextAndLeavesOtherServerUntouched() async throws {
        let store = MemoryCredentials()
        let first = configuration
        var edited = first
        edited.username = "different-user"; edited.port = 2_222
        edited.authentication = .privateKey; edited.identityFile = "/tmp/synthetic-key"
        edited.usesSSHConfig = false
        var other = first; other.identifier = "another-server"
        let firstReference = SSHCredentialReference.make(first, prompt: "password")
        let editedReference = SSHCredentialReference.make(edited, prompt: "passphrase")
        let otherReference = SSHCredentialReference.make(other, prompt: "password")
        let legacyReference = SSHCredentialReference.legacyPrefix(first) + "legacy-prompt-hash"
        for reference in [firstReference, editedReference, otherReference, legacyReference] {
            try store.save("synthetic", reference: reference)
        }
        XCTAssertEqual(SSHCredentialReference.serverPrefix(first), SSHCredentialReference.serverPrefix(edited))
        XCTAssertNotEqual(SSHCredentialReference.prefix(first), SSHCredentialReference.prefix(edited))
        let coordinator = SSHCoordinator(helperURL: URL(fileURLWithPath: "/unused-test-helper"), credentialStore: store)
        try await coordinator.forgetSavedCredentials(configuration: first)
        XCTAssertNil(try store.read(reference: firstReference))
        XCTAssertNil(try store.read(reference: editedReference))
        XCTAssertNil(try store.read(reference: legacyReference))
        XCTAssertEqual(try store.read(reference: otherReference), "synthetic")
    }

    func testAutomaticRecoveryUsesQueryScopedNoUIWithoutChangingCredentialIdentity() throws {
        let manual = CredentialsStore(service: "synthetic-test-service")
        let automatic = CredentialsStore(service: "synthetic-test-service", allowInteraction: false)
        let manualQuery = manual.readQuery(reference: "synthetic-reference")
        let automaticQuery = automatic.readQuery(reference: "synthetic-reference")
        XCTAssertNil(manualQuery[kSecUseAuthenticationContext as String])
        XCTAssertNil(manualQuery[kSecUseAuthenticationUI as String])
        // The policy is enforced on the actual query, rather than assuming a
        // system LAContext service exists in a headless test process. A context
        // that cannot retain the no-UI setting must not be passed to Keychain.
        if let context = automaticQuery[kSecUseAuthenticationContext as String] as? LAContext {
            XCTAssertTrue(context.interactionNotAllowed)
            XCTAssertNil(automaticQuery[kSecUseAuthenticationUI as String])
        } else {
            XCTAssertEqual(automaticQuery[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
        }
        var automaticConfig = configuration
        automaticConfig.allowsAuthenticationInteraction = false
        XCTAssertEqual(SSHCredentialReference.make(configuration, prompt: "password"),
                       SSHCredentialReference.make(automaticConfig, prompt: "password"))
        let arguments = SSHArguments.make(automaticConfig)
        XCTAssertTrue(arguments.contains("UseKeychain=no"))
        XCTAssertTrue(arguments.contains("AddKeysToAgent=no"))
        XCTAssertFalse(SSHArguments.make(configuration).contains("UseKeychain=no"))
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

private final class CancellationReason: @unchecked Sendable {
    private let lock = NSLock()
    private var reason: SSHError?
    var value: SSHError? { lock.lock(); defer { lock.unlock() }; return reason }
    func set(_ value: SSHError) { lock.lock(); reason = value; lock.unlock() }
}

private final class MemoryCredentials: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [String: String] = [:]
    private let failSaving: Bool
    init(failSaving: Bool = false) { self.failSaving = failSaving }
    var count: Int { lock.lock(); defer { lock.unlock() }; return data.count }
    func read(reference: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return data[reference] }
    func save(_ secret: String, reference: String) throws {
        if failSaving { throw CredentialsError.keychain(-1) }
        lock.lock(); data[reference] = secret; lock.unlock()
    }
    func delete(reference: String) throws { lock.lock(); data.removeValue(forKey: reference); lock.unlock() }
    func delete(prefix: String) throws { lock.lock(); data = data.filter { !$0.key.hasPrefix(prefix) }; lock.unlock() }
}

private final class BlockingCredentials: CredentialsStoring, @unchecked Sendable {
    let saveStarted = DispatchSemaphore(value: 0)
    let allowSave = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var data: [String: String] = [:]
    var count: Int { lock.lock(); defer { lock.unlock() }; return data.count }
    func read(reference: String) throws -> String? { nil }
    func save(_ secret: String, reference: String) throws {
        saveStarted.signal()
        guard allowSave.wait(timeout: .now() + 3) == .success else { throw CredentialsError.keychain(-1) }
        lock.lock(); data[reference] = secret; lock.unlock()
    }
    func delete(reference: String) throws { lock.lock(); data.removeValue(forKey: reference); lock.unlock() }
    func delete(prefix: String) throws { lock.lock(); data = data.filter { !$0.key.hasPrefix(prefix) }; lock.unlock() }
}
