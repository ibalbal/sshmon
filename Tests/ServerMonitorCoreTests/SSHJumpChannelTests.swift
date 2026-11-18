import XCTest
import Foundation
@testable import ServerMonitorCore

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
