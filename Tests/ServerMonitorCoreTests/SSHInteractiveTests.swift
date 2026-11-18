import Foundation
import XCTest
@testable import ServerMonitorCore

final class SSHInteractiveTests: XCTestCase {
    func testInteractiveShellRequestsPTYAndHasNoRemoteCollectorCommand() throws {
        let config = SSHConnectionConfiguration(host: "example.invalid", username: "deploy", usesSSHConfig: false)
        let arguments = SSHArguments.interactiveSession(config, controlPath: "/tmp/sshmon-terminal-test")
        XCTAssertEqual(arguments.last, "example.invalid")
        XCTAssertFalse(arguments.contains("LC_ALL=C sh -s"))
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G"] + arguments
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let settings = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(settings.contains("requesttty force"), settings)
        XCTAssertTrue(settings.contains("batchmode yes"), settings)
        XCTAssertTrue(settings.contains("controlpath /tmp/sshmon-terminal-test"), settings)
        XCTAssertTrue(settings.contains("proxycommand /usr/bin/false"), settings)
        XCTAssertTrue(settings.contains("forwardagent no") || settings.contains("forwardagent false"), settings)
    }

    func testMissingInteractiveMasterFailsClosedWithoutDirectNetworkConnection() throws {
        let process = Process(), error = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-vv"] + SSHArguments.interactiveSession(
            SSHConnectionConfiguration(host: "example.invalid", usesSSHConfig: false),
            controlPath: "/tmp/sshmon-missing-\(UUID().uuidString)")
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = error
        try process.run()
        let detail = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 255)
        XCTAssertTrue(detail.contains("Executing proxy command: exec /usr/bin/false"), detail)
        XCTAssertFalse(detail.contains("Connecting to example.invalid"), detail)
    }

    func testMonitoringAndTerminalUseIdenticalCredentialIdentity() {
        let server = ServerDefinition(name: "production", host: "my-host-alias", username: "deploy", authentication: .privateKey,
                                      privateKeyPath: "~/.ssh/id_ed25519", connectionTimeoutSeconds: 45)
        let configuration = server.sshConfiguration()
        XCTAssertEqual(configuration.identifier, server.id.uuidString)
        XCTAssertNil(configuration.port)
        XCTAssertEqual(configuration.identityFile, "~/.ssh/id_ed25519")
        XCTAssertEqual(configuration.authentication, .privateKey)
        XCTAssertEqual(configuration.connectionTimeoutSeconds, 45)
    }
}
