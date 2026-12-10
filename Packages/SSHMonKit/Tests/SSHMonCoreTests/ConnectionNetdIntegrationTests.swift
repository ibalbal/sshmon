#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionNetdIntegrationTests: XCTestCase {
    func testPlanPTYRoundTripAndExecAgainstRealNetd() async throws {
        let fixture = try NetdIntegrationFixture()
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let client = ConnectionClient(transport: UnixSocketTransport(
            socketPath: fixture.socketPath,
            stateDirectory: fixture.stateDirectory.path
        ))
        let target = AirTTYTarget(
            serverID: "swift-netd-integration",
            host: "127.0.0.1",
            port: endpoint.port,
            username: "fixture",
            authMethod: "password",
            password: "loopback-fixture-password",
            identityAgent: "none",
            timeoutSeconds: 5,
            bypassOverride: .off
        )

        try await client.trust.accept(
            host: target.host, port: target.port, publicKey: endpoint.publicKey, replace: false
        )
        let plan = try await client.plan(target)
        XCTAssertEqual(plan.target.host, target.host)
        XCTAssertEqual(plan.target.port, target.port)
        XCTAssertEqual(plan.candidates.first?.engine, .sshcore)

        let pty: any PTYHandle
        do {
            pty = try await client.openPTY(
                target, size: TerminalSize(cols: 100, rows: 30), term: "xterm", interactive: false
            )
        } catch {
            let sessions = await client.events.current.sessions
            XCTFail("PTY open: \(error) cancelled=\(Task.isCancelled) sessions=\(sessions) \(fixture.diagnostics())")
            return
        }
        XCTAssertEqual(pty.route.engine, .sshcore)
        XCTAssertFalse(pty.resumed)
        let marker = UUID().uuidString.lowercased()
        let ready = Data("pty-ready\n".utf8)
        let reply = Data(("pty-reply:" + marker + "\n").utf8)
        let output = try await connectionTestDeadline(.seconds(5)) {
            var data = Data()
            var wroteMarker = false
            for await part in pty.output {
                data.append(part)
                if !wroteMarker, data.range(of: ready) != nil {
                    try await pty.write(Data((marker + "\n").utf8))
                    wroteMarker = true
                }
                if data.range(of: reply) != nil { return data }
            }
            return data
        }
        XCTAssertNotNil(output.range(of: reply), "netd PTY output: \(String(decoding: output, as: UTF8.self))")
        await pty.close()
        try await connectionTestEventually {
            await client.events.current.sessions[pty.sessionID]?.state.phase == .closed
        }

        let exec = try await client.openExec(
            target, command: "echo \(marker)", timeoutSeconds: 5, interactive: false
        )
        XCTAssertEqual(exec.route.engine, .sshcore)
        let stdout = try await connectionTestDeadline {
            var data = Data()
            for await part in exec.stdout { data.append(part) }
            return data
        }
        let exitCode = try await connectionTestDeadline { try await exec.waitExit() }
        XCTAssertEqual(stdout, Data((marker + "\n").utf8))
        XCTAssertEqual(exitCode, 0)
        await exec.close()

        let invalidCredentials = AirTTYTarget(
            serverID: "swift-netd-integration-bad-auth",
            host: target.host,
            port: target.port,
            username: "unauthorized",
            authMethod: "password",
            password: "wrong-fixture-password",
            identityAgent: "none",
            timeoutSeconds: 5,
            bypassOverride: .off
        )
        do {
            _ = try await client.openPTY(
                invalidCredentials, size: connectionTestSize, term: "xterm", interactive: false
            )
            XCTFail("Expected the daemon to write an authentication error before PTY session metadata")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .authFailed)
            XCTAssertEqual(error.stage, .auth)
            XCTAssertFalse(error.retryable)
        }
    }
}

@MainActor
private final class NetdIntegrationFixture {
    struct Endpoint: Decodable {
        var port: Int
        var publicKey: String
    }

    let stateDirectory: URL
    let socketPath: String
    private let root: URL
    private let scratch: URL
    private let go: URL
    private var processes: [Process] = []

    init() throws {
        let env = ProcessInfo.processInfo.environment
        let goPaths = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let tool = goPaths.map({ URL(fileURLWithPath: $0).appendingPathComponent("go") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("Go toolchain is unavailable. The integration test builds netd and its SSH fixture.")
        }
        go = tool
        root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        scratch = URL(fileURLWithPath: "/tmp/airtty-swift-\(String(UUID().uuidString.prefix(12)))")
        stateDirectory = scratch.appendingPathComponent("state")
        socketPath = scratch.appendingPathComponent("netd.sock").path
        try FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    func start() async throws -> Endpoint {
        let ssh = try build("connection-ssh", "./../Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go")
        let netd = try build("sshmon-netd", "./netd/cmd/sshmon-netd")
        let ready = scratch.appendingPathComponent("ssh.json")
        let sshProcess = try launch(ssh, arguments: [ready.path], log: "ssh")
        try await waitUntilReady(ready.path, process: sshProcess, log: "ssh")
        let endpoint = try JSONDecoder().decode(Endpoint.self, from: Data(contentsOf: ready))

        let daemon = try launch(
            netd,
            arguments: ["daemon", "--state-dir", stateDirectory.path, "--control-socket", socketPath],
            log: "netd"
        )
        try await waitUntilReady(socketPath, process: daemon, log: "netd")
        return endpoint
    }

    func stop() {
        for process in processes.reversed() where process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: scratch)
    }

    private func build(_ name: String, _ source: String) throws -> URL {
        let binary = scratch.appendingPathComponent(name)
        let cache = root.appendingPathComponent(".build")
        var env = ProcessInfo.processInfo.environment
        env["GOTOOLCHAIN"] = env["GOTOOLCHAIN"] ?? "local"
        env["GOSUMDB"] = env["GOSUMDB"] ?? "off"
        env["GOPATH"] = env["GOPATH"] ?? cache.appendingPathComponent("gopath").path
        env["GOCACHE"] = env["GOCACHE"] ?? cache.appendingPathComponent("gocache").path
        let process = try launch(
            go, arguments: ["build", "-o", binary.path, source], log: "build-\(name)",
            directory: root.appendingPathComponent("mesh"), environment: env
        )
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw launchFailure("build-\(name)")
        }
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("Go build did not produce the required executable \(name).")
        }
        return binary
    }

    private func launch(
        _ binary: URL, arguments: [String], log: String, directory: URL? = nil,
        environment: [String: String]? = nil
    ) throws -> Process {
        let logFile = scratch.appendingPathComponent(log + ".log")
        try Data().write(to: logFile)
        let output = try FileHandle(forWritingTo: logFile)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.currentDirectoryURL = directory ?? scratch
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        processes.append(process)
        return process
    }

    private func waitUntilReady(_ path: String, process: Process, log: String) async throws {
        let until = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < until && process.isRunning {
            if FileManager.default.fileExists(atPath: path) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw launchFailure(log)
    }

    func diagnostics() -> String {
        ["ssh", "netd"].map { name in
            (try? String(contentsOf: scratch.appendingPathComponent(name + ".log"), encoding: .utf8)) ?? ""
        }.joined(separator: "\n")
    }

    private func launchFailure(_ log: String) -> NSError {
        let output = (try? String(contentsOf: scratch.appendingPathComponent(log + ".log"), encoding: .utf8)) ?? ""
        return NSError(
            domain: "ConnectionNetdIntegrationTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "\(log) failed: \(output)"]
        )
    }
}
#endif
