import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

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

    func testSSHConfigHardeningPreventsForkAndRemoteCommandConflictAndStripsLocaleEnv() throws {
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
        let interactiveArgs = SSHArguments.interactiveSession(config, controlPath: "/tmp/sshmon-rc-interactive")
        XCTAssertTrue(interactiveArgs.contains("ForkAfterAuthentication=no"))
        XCTAssertTrue(interactiveArgs.contains("SendEnv=-LC_*"))
        XCTAssertTrue(interactiveArgs.contains("SendEnv=-LANG"), "Default unprobed SSH session must not blindly overwrite remote /etc/default/locale (e.g. C.UTF-8)")
        XCTAssertFalse(interactiveArgs.contains("LC_ALL=C sh -s"))
        XCTAssertFalse(interactiveArgs.contains("RemoteCommand=none"))

        let negotiatedArgs = SSHArguments.interactiveSession(config, controlPath: "/tmp/sshmon-rc-interactive", remoteUTF8Locale: "C.UTF-8")
        XCTAssertTrue(negotiatedArgs.contains("SendEnv=-LC_*"))
        XCTAssertTrue(negotiatedArgs.contains("SendEnv=LANG"), "Verified remote fallback locale must forward LANG")
        XCTAssertEqual(negotiatedArgs.last, "example.invalid")

        let bootstrapArgs = SSHArguments.interactiveSession(
            config,
            controlPath: "/tmp/sshmon-rc-interactive",
            remoteUTF8Locale: "en_US.UTF-8",
            bootstrapLoginShell: true
        )
        XCTAssertTrue(bootstrapArgs.contains("RemoteCommand=none"))
        XCTAssertEqual(bootstrapArgs.last, "sh -c 'LANG=en_US.UTF-8; export LANG; unset LC_ALL; exec \"${SHELL:-/bin/sh}\" -l'")

        let invalidLocaleArgs = SSHArguments.interactiveSession(config, controlPath: "/tmp/sshmon-rc-interactive", remoteUTF8Locale: "bad locale;rm", bootstrapLoginShell: true)
        XCTAssertTrue(invalidLocaleArgs.contains("SendEnv=-LANG"))
        XCTAssertEqual(invalidLocaleArgs.last, "example.invalid")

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

        let interactiveProc = Process(), interactiveOut = Pipe()
        interactiveProc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        interactiveProc.arguments = ["-G", "-F", sshConfigFile.path] + interactiveArgs
        interactiveProc.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        interactiveProc.standardInput = FileHandle.nullDevice; interactiveProc.standardOutput = interactiveOut; interactiveProc.standardError = FileHandle.nullDevice
        try interactiveProc.run()
        let interactiveSettings = String(decoding: interactiveOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        interactiveProc.waitUntilExit()
        XCTAssertEqual(interactiveProc.terminationStatus, 0)
        XCTAssertTrue(interactiveSettings.contains("forkafterauthentication no"), interactiveSettings)
        XCTAssertTrue(interactiveSettings.contains("remotecommand tmux attach"), interactiveSettings)

        let env = SSHInteractiveConnection.sanitizedInteractiveEnvironment([
            "PATH": "/usr/bin:/bin",
            "LANG": "C",
            "LC_ALL": "zh_CN.UTF-8",
            "LC_CTYPE": "UTF-8",
            "SSH_ASKPASS": "/tmp/helper",
            "SSHMON_ASKPASS_TOKEN": "token"
        ], preferredLang: "C.UTF-8")
        XCTAssertFalse(env.contains { $0.hasPrefix("LC_") || $0.hasPrefix("SSH_ASKPASS=") || $0.hasPrefix("SSHMON_ASKPASS_") })
        XCTAssertTrue(env.contains("LANG=C.UTF-8"), "Interactive terminal must export verified UTF-8 LANG")
        XCTAssertTrue(env.contains("TERM=xterm-256color"))
        XCTAssertTrue(env.contains("COLORTERM=truecolor"))
        XCTAssertTrue(env.contains("SSH_ASKPASS_REQUIRE=never"))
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

    func testUnconnectedInteractiveConnectionCheckAliveReturnsFalse() async throws {
        let connection = try SSHInteractiveConnection(
            configuration: SSHConnectionConfiguration(host: "example.invalid", usesSSHConfig: false),
            helperURL: URL(fileURLWithPath: "/usr/bin/true")
        ) { _ in .cancel }
        let beforeCancel = await connection.checkAlive()
        XCTAssertFalse(beforeCancel)
        connection.cancel()
        let afterCancel = await connection.checkAlive()
        XCTAssertFalse(afterCancel)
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
