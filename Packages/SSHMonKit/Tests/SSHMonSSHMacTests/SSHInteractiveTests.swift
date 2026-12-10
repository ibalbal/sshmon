import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHInteractiveTests: XCTestCase {
    func testMissingSFTPMasterFailsClosedWithoutDirectNetworkConnection() throws {
        let process = Process(), error = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-vv"] + SSHArguments.sftpSubsystem(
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

    func testSSHConfigHardeningPreventsForkAndRemoteCommandConflict() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("sshmon-cfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sshConfigFile = tempDir.appendingPathComponent("ssh_config")
        try """
        Host *
            ForkAfterAuthentication yes
            RemoteCommand tmux attach
        """.write(to: sshConfigFile, atomically: true, encoding: .utf8)

        let config = SSHConnectionConfiguration(host: "example.invalid", username: "deploy", usesSSHConfig: true)
        let monitorArgs = SSHArguments.monitorSession(config, controlPath: "/tmp/sshmon-rc-monitor")
        XCTAssertTrue(monitorArgs.contains("ForkAfterAuthentication=no"))
        XCTAssertTrue(monitorArgs.contains("RemoteCommand=none"))

        for args in [SSHArguments.make(config), monitorArgs] {
            let proc = Process(), out = Pipe(), err = Pipe()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = ["-G", "-F", sshConfigFile.path] + args
            proc.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            proc.standardInput = FileHandle.nullDevice; proc.standardOutput = out; proc.standardError = err
            try proc.run()
            let stdoutText = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let stderrText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, stderrText)
            XCTAssertTrue(stdoutText.contains("forkafterauthentication no"), stdoutText)
        }
    }

    func testAskpassStopAcceptingPreservesMuxDirectoryAndBrokerClearsTransientSecrets() throws {
        let server = try SSHAskpassServer(helperURL: URL(fileURLWithPath: "/usr/bin/true")) { _ in .init(value: nil) }
        defer { server.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.socketPath))

        server.start(sshPID: getpid())
        let ownerFile = server.directory.appendingPathComponent("owner.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownerFile.path))

        server.stopAccepting()
        server.stopAccepting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.socketPath), "auth.sock must be removed right after authentication")
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.directory.path), "mux/terminal directory must remain valid while session runs")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownerFile.path))

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.directory.path), "stop() must remove directory even after stopAccepting()")

        let store = TransientSecretTestCredentials()
        let config = SSHConnectionConfiguration(identifier: "transient-test", host: "example.invalid", username: "deploy")
        let broker = SSHAuthenticationBroker(configuration: config, store: store) { _ in
            .provide("ephemeral-secret-42", remember: true)
        }
        XCTAssertEqual(broker.handle(.init(token: "t", prompt: "deploy@example.invalid's password: ", hint: nil)).value, "ephemeral-secret-42")
        XCTAssertFalse(broker.redact("leaked ephemeral-secret-42").contains("ephemeral-secret-42"))
        XCTAssertTrue(broker.persistAfterAuthentication())
        broker.clearTransientSecrets()
        XCTAssertEqual(broker.redact("ephemeral-secret-42"), "ephemeral-secret-42")
    }

    func testTerminalWidthBudgetPreservesResizedWindowWidthsWithoutJump() {
        let screen = CGSize(width: 1440, height: 900)
        XCTAssertEqual(ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, screen: screen).width, 961)
        XCTAssertEqual(ServerDetailLayout.terminalWidthBudget(windowWidth: 660, monitorWidth: 320), 339)

        for width in 641...961 {
            let budget = ServerDetailLayout.terminalWidthBudget(windowWidth: CGFloat(width), monitorWidth: 320)
            let resized = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, terminalWidth: budget, screen: screen)
            XCTAssertEqual(resized.width, CGFloat(width), "Window width \(width) must not jump")
        }

        let clampedBudget = ServerDetailLayout.terminalWidthBudget(windowWidth: 500, monitorWidth: 320)
        XCTAssertEqual(ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, terminalWidth: clampedBudget, screen: screen).width, 641)
    }
}

private final class TransientSecretTestCredentials: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    func read(reference: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return items[reference] }
    func save(_ secret: String, reference: String) throws { lock.lock(); items[reference] = secret; lock.unlock() }
    func delete(reference: String) throws { lock.lock(); items.removeValue(forKey: reference); lock.unlock() }
    func delete(prefix: String) throws { lock.lock(); items = items.filter { !$0.key.hasPrefix(prefix) }; lock.unlock() }
}
