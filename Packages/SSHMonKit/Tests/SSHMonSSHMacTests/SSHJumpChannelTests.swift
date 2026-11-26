import XCTest
import Foundation
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHJumpChannelTests: XCTestCase {
    private var jump: SSHJumpChannel { SSHJumpChannel(name: "Company", host: "jump.example.invalid", port: 2222, username: "relay") }
    private func target(_ jump: SSHJumpChannel) -> SSHConnectionConfiguration {
        var value = SSHConnectionConfiguration(identifier: "target", host: "10.0.0.2", username: "operator", port: 2200, usesSSHConfig: true)
        value.jumpChannelID = jump.id; value.jumpHost = jump
        return value
    }
    func testMissingOrMismatchedChannelNeverDialsDirectly() throws {
        var value = target(jump)
        XCTAssertNoThrow(try SSHArguments.validate(value))
        XCTAssertTrue(SSHArguments.make(value).contains("ProxyCommand=/usr/bin/false"))
        value.jumpHost = nil
        XCTAssertThrowsError(try SSHArguments.validate(value))
        value.jumpHost = jump
        XCTAssertThrowsError(try SSHArguments.validate(value))
    }
    func testActualOpenSSHKeepsMuxFallbackClosedEvenWithPreparedJump() throws {
        var value = target(jump)
        value.jumpProxyCommand = "must-never-run"
        let auth = try effective(SSHArguments.monitorMaster(value, controlPath: "/tmp/test-target-master"))
        XCTAssertEqual(auth["proxycommand"], "must-never-run")
        let monitor = try effective(SSHArguments.monitorSession(value, controlPath: "/tmp/test-target-master"))
        let terminal = try effective(SSHArguments.interactiveSession(value, controlPath: "/tmp/test-terminal-master"))
        XCTAssertEqual(monitor["proxycommand"], "/usr/bin/false")
        XCTAssertEqual(terminal["proxycommand"], "/usr/bin/false")
        XCTAssertNotEqual(monitor["controlpath"], terminal["controlpath"])
    }
    func testActualForwardingCommandQuotesSocketAndCannotAuthenticateAgain() throws {
        let channel = jump
        let value = target(channel)
        let path = "/tmp/jump socket'percent%test"
        let command = SSHArguments.jumpForwardingCommand(jump: channel.configuration(), controlPath: path, target: value)
        // OpenSSH expands %% before passing ProxyCommand to the shell.
        let inspect = command.replacingOccurrences(of: "'/usr/bin/ssh'", with: "'/usr/bin/ssh' '-G'")
            .replacingOccurrences(of: "%%", with: "%")
        let output = try run("/bin/sh", ["-c", inspect])
        let result = parse(output)
        XCTAssertEqual(result["hostname"], channel.host)
        XCTAssertEqual(result["user"], "relay")
        XCTAssertEqual(result["port"], "2222")
        XCTAssertEqual(result["controlpath"], path)
        XCTAssertEqual(result["proxycommand"], "/usr/bin/false")
        XCTAssertEqual(result["batchmode"], "yes")
        // -G validates the -W syntax but does not print its destination.
        XCTAssertTrue(command.contains("'-W' '[10.0.0.2]:2200'"))
        XCTAssertEqual(result["exitonforwardfailure"], "yes")
    }
    func testSameInnerAddressHasDifferentTrustAndCredentialScopes() throws {
        let first = target(jump), second = target(jump)
        let one = try effective(SSHArguments.make(first)), two = try effective(SSHArguments.make(second))
        XCTAssertNotEqual(one["hostkeyalias"], two["hostkeyalias"])
        XCTAssertNotEqual(SSHCredentialReference.make(first, prompt: "password"), SSHCredentialReference.make(second, prompt: "password"))
        let jumpConfig = first.jumpHost!.configuration()
        XCTAssertNotEqual(SSHCredentialReference.make(first, prompt: "password"), SSHCredentialReference.make(jumpConfig, prompt: "password"))
        XCTAssertFalse(SSHArguments.make(first).contains("ForwardAgent=yes"))
    }
    func testEditingEndpointDoesNotReusePreviousHostsTrustAlias() throws {
        let original = target(jump)
        var address = original; address.host = "10.0.0.3"
        var port = original; port.port = 2222
        XCTAssertNotEqual(SSHArguments.hostKeyAlias(original), SSHArguments.hostKeyAlias(address))
        XCTAssertNotEqual(SSHArguments.hostKeyAlias(original), SSHArguments.hostKeyAlias(port))
        XCTAssertEqual(SSHArguments.hostKeyAlias(original), SSHArguments.hostKeyAlias(original))
    }

    func testTargetFormPasswordIsNotConsumedOrSentToJumpEvenAtSameAddress() {
        let submission = PasswordSubmission(host: "10.0.0.2", username: "operator", password: "synthetic", remember: false)
        let prompt = "operator@10.0.0.2's password: "
        XCTAssertNil(submission.response(for: .init(kind: .password, prompt: prompt, isJumpHost: true)))
        XCTAssertNotNil(submission.response(for: .init(kind: .password, prompt: prompt)))
    }
    func testOldServerDataDecodesAsDirectAndChannelMetadataRoundTrips() throws {
        let server = try JSONDecoder().decode(ServerDefinition.self, from: Data("{\"id\":\"11111111-1111-1111-1111-111111111111\",\"host\":\"host.test\"}".utf8))
        XCTAssertNil(server.jumpChannelID)
        let channel = jump
        XCTAssertEqual(try JSONDecoder().decode(SSHJumpChannel.self, from: JSONEncoder().encode(channel)), channel)
        for invalid in ["-bad", "host;id", "host with space", "$(id)"] {
            var edited = channel; edited.host = invalid
            XCTAssertNotNil(edited.validationMessage)
        }
    }
    func testTrustAliasPromptStillMatchesTargetFormPassword() {
        let value = target(jump)
        let submission = PasswordSubmission(host: value.host, username: "operator", password: "synthetic", remember: false)
        let broker = SSHAuthenticationBroker(configuration: value, store: JumpTestCredentials()) { request in
            XCTAssertEqual(request.prompt, "operator@10.0.0.2's password: ")
            XCTAssertFalse(request.isJumpHost)
            return submission.response(for: request) ?? .cancel
        }
        let alias = SSHArguments.hostKeyAlias(value)!
        XCTAssertEqual(broker.handle(.init(token: "test", prompt: "operator@\(alias)'s password: ", hint: nil)).value, "synthetic")
    }
    func testMultipleJumpChannelsWithOverlappingTargetsIsolateTrustAndCredentialCleanup() async throws {
        let channelA = SSHJumpChannel(name: "Office-A", host: "jump-a.example.invalid", port: 22, username: "relay")
        let channelB = SSHJumpChannel(name: "Office-B", host: "jump-b.example.invalid", port: 22, username: "relay")
        var serverA = SSHConnectionConfiguration(identifier: "server-a", host: "10.0.0.10", username: "ubuntu", port: 22, usesSSHConfig: false)
        serverA.jumpChannelID = channelA.id; serverA.jumpHost = channelA
        var serverB = SSHConnectionConfiguration(identifier: "server-b", host: "10.0.0.10", username: "ubuntu", port: 22, usesSSHConfig: false)
        serverB.jumpChannelID = channelB.id; serverB.jumpHost = channelB

        // Identical inner IP/port across two channels never share HostKeyAlias.
        XCTAssertNotEqual(SSHArguments.hostKeyAlias(serverA), SSHArguments.hostKeyAlias(serverB))
        XCTAssertNotEqual(SSHArguments.hostKeyAlias(channelA.configuration()), SSHArguments.hostKeyAlias(channelB.configuration()))

        let store = InMemoryJumpCredentials()
        let refJumpA = SSHCredentialReference.make(channelA.configuration(), prompt: "relay@jump-a's password: ")
        let refJumpB = SSHCredentialReference.make(channelB.configuration(), prompt: "relay@jump-b's password: ")
        let refTargetA = SSHCredentialReference.make(serverA, prompt: "ubuntu@10.0.0.10's password: ")
        try store.save("secret-jump-a", reference: refJumpA)
        var editedChannelA = channelA; editedChannelA.host = "jump-a2.example.invalid"; editedChannelA.port = 2222
        let refEditedJumpA = SSHCredentialReference.make(editedChannelA.configuration(), prompt: "relay@jump-a2's password: ")
        try store.save("secret-jump-a2", reference: refEditedJumpA)
        try store.save("secret-jump-b", reference: refJumpB)
        try store.save("secret-target-a", reference: refTargetA)

        let coordinator = SSHCoordinator(helperURL: URL(fileURLWithPath: "/usr/bin/true"), credentialStore: store)
        try await coordinator.forgetSavedCredentials(configuration: editedChannelA.configuration(useSavedCredentials: false))

        XCTAssertNil(try store.read(reference: refJumpA))
        XCTAssertNil(try store.read(reference: refEditedJumpA))
        XCTAssertEqual(try store.read(reference: refJumpB), "secret-jump-b")
        XCTAssertEqual(try store.read(reference: refTargetA), "secret-target-a")

        let invalidTarget = ServerDefinition(host: "10.0.0.10", port: 22, username: "", authentication: .password, usesSSHConfig: false, jumpChannelID: channelA.id)
        XCTAssertEqual(invalidTarget.validationMessage, "通过跳板连接时请输入目标服务器用户名。")
    }
    private func effective(_ arguments: [String]) throws -> [String: String] { parse(try run("/usr/bin/ssh", ["-G"] + arguments)) }
    private func parse(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let pair = line.split(separator: " ", maxSplits: 1)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
        return result
    }
    private func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: path); process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }
}

private struct JumpTestCredentials: CredentialsStoring {
    func read(reference: String) throws -> String? { nil }
    func save(_ secret: String, reference: String) throws {}
    func delete(reference: String) throws {}
    func delete(prefix: String) throws {}
}

private final class InMemoryJumpCredentials: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: String] = [:]
    func read(reference: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return entries[reference] }
    func save(_ secret: String, reference: String) throws { lock.lock(); defer { lock.unlock() }; entries[reference] = secret }
    func delete(reference: String) throws { lock.lock(); defer { lock.unlock() }; entries.removeValue(forKey: reference) }
    func delete(prefix: String) throws {
        lock.lock(); defer { lock.unlock() }
        for key in entries.keys where key.hasPrefix(prefix) { entries.removeValue(forKey: key) }
    }
}
