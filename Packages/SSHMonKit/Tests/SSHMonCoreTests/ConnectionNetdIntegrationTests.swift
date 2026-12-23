#if os(macOS)
import Darwin
import Dispatch
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

// Real subprocesses contend with the test runner and the Go linker in CI. This
// limit guards against a hang; assertions verify the round trip and its results.
private let netdTestOperationSeconds = Int(airTTYRealProcessTestHangLimit.components.seconds)

@MainActor
final class ConnectionNetdIntegrationTests: XCTestCase {
    func testPlanPTYRoundTripAndExecAgainstRealNetd() async throws {
        let fixture = try NetdIntegrationFixture()
        defer { fixture.stop() }
        let start = ContinuousClock.now
        let trace: @Sendable (String) -> Void = {
            print("Real netd +\(start.duration(to: .now)): \($0)")
        }
        do {
            try await verifyRoundTrip(fixture, trace: trace)
        } catch {
            XCTFail("Real netd: \(String(reflecting: error)); test cancelled=\(Task.isCancelled)\n\(fixture.diagnostics())")
        }
    }

    private func verifyRoundTrip(
        _ fixture: NetdIntegrationFixture, trace: @escaping @Sendable (String) -> Void
    ) async throws {
        let endpoint = try await fixture.start(trace: trace)
        let client = ConnectionClient(transport: UnixSocketTransport(
            socketPath: fixture.socketPath,
            stateDirectory: fixture.stateDirectory.path
        ))
        let target = AirTTYConnectionTarget(
            serverID: "swift-netd-integration",
            host: "127.0.0.1",
            port: endpoint.port,
            username: "fixture",
            authMethod: "password",
            identityAgent: "none",
            timeoutSeconds: netdTestOperationSeconds,
            bypassOverride: .off
        )
        let targetCredentials = AirTTYEndpointCredentials(password: "loopback-fixture-password")

        trace("trust.accept started")
        try await withAirTTYTestDeadline("netd trust accept", timeout: airTTYRealProcessTestHangLimit) {
            try await client.trust.accept(
                host: target.host, port: target.port, publicKey: endpoint.publicKey, replace: false
            )
        }
        trace("trust.accept completed; plan started")
        let plan = try await withAirTTYTestDeadline("netd plan", timeout: airTTYRealProcessTestHangLimit) {
            try await client.plan(target)
        }
        trace("plan completed; openPTY started")
        XCTAssertEqual(plan.target.host, target.host)
        XCTAssertEqual(plan.target.port, target.port)
        XCTAssertEqual(plan.candidates.first?.engine, .sshcore)

        let pty = try await withAirTTYTestDeadline("netd openPTY handshake", timeout: airTTYRealProcessTestHangLimit) {
            try await client.openPTY(
                target, size: TerminalSize(cols: 100, rows: 30), term: "xterm",
                name: "loopback", labels: ["airtty.workspaceId": "swift-fixture"], interactive: false,
                credentialSource: fixedSource(targetCredentials, target: target),
                requestContext: .init(source: .background)
            )
        }
        trace("openPTY completed; awaiting first frame")
        XCTAssertEqual(pty.route.engine, .sshcore)
        XCTAssertFalse(pty.resumed)
        let marker = UUID().uuidString.lowercased()
        let ready = Data("pty-ready\n".utf8)
        let reply = Data(("pty-reply:" + marker + "\n").utf8)
        let output = try await withAirTTYTestDeadline("netd PTY first frame and echo", timeout: airTTYRealProcessTestHangLimit) {
            var data = Data()
            var wroteMarker = false
            for await part in pty.output {
                if data.isEmpty { trace("first PTY frame") }
                data.append(part)
                if !wroteMarker, data.range(of: ready) != nil {
                    let state = await client.events.current.sessions[pty.sessionID]
                    trace("starting pty.write, SSE phase=\(String(describing: state?.state.phase)), route present=\(state?.route != nil)")
                    do {
                        try await pty.write(Data((marker + "\n").utf8))
                        trace("pty.write returned")
                    } catch {
                        trace("pty.write threw \(error), operation child cancelled=\(Task.isCancelled)")
                        throw error
                    }
                    wroteMarker = true
                }
                if data.range(of: reply) != nil { trace("PTY reply"); return data }
            }
            trace("PTY stream ended, operation child cancelled=\(Task.isCancelled)")
            return data
        }
        XCTAssertNotNil(output.range(of: reply), "netd PTY output: \(String(decoding: output, as: UTF8.self))")
        let id = try XCTUnwrap(pty.ptySessionID)
        let sessions = try await client.ptySessions.list()
        let hosted = try XCTUnwrap(sessions.first(where: { $0.ptySessionID == id }))
        XCTAssertEqual(hosted.name, "loopback")
        XCTAssertTrue(hosted.nameIsDefault)
        XCTAssertEqual(hosted.labels, ["airtty.workspaceId": "swift-fixture"])
        XCTAssertEqual(hosted.route.engine, .sshcore)
        XCTAssertEqual(hosted.currentOffset, UInt64(output.count))
        XCTAssertEqual(hosted.attachments.map(\.isController), [true])
        let renamed = try await client.ptySessions.rename(ptySessionID: id, name: "Swift SSH")
        XCTAssertFalse(renamed.nameIsDefault)
        XCTAssertEqual(renamed.name, "Swift SSH")
        try await nextAirTTYTestEvent(
            await client.events.updates(), "netd hosted PTY rename", timeout: airTTYRealProcessTestHangLimit,
            where: { $0.ptySessions[id]?.name == renamed.name }
        )
        trace("pty.close started")
        await pty.close()
        trace("pty.close returned")
        try await nextAirTTYTestEvent(
            await client.events.session(pty.sessionID), "netd PTY closed event", timeout: airTTYRealProcessTestHangLimit,
            where: { $0?.state.phase == .closed }
        )

        try await nextAirTTYTestEvent(
            await client.events.updates(), "netd hosted PTY removed", timeout: airTTYRealProcessTestHangLimit,
            where: { $0.ptySessions[id] == nil }
        )
        trace("closed SSE observed; openExec started")
        let exec = try await withAirTTYTestDeadline("netd openExec handshake", timeout: airTTYRealProcessTestHangLimit) {
            try await client.openExec(
                target, command: "echo \(marker)", timeoutSeconds: netdTestOperationSeconds, interactive: false,
                credentialSource: fixedSource(targetCredentials, target: target),
                requestContext: .init(source: .background)
            )
        }
        trace("openExec completed")
        XCTAssertEqual(exec.route.engine, .sshcore)
        let stdout = try await withAirTTYTestDeadline("netd exec stdout EOF", timeout: airTTYRealProcessTestHangLimit) {
            var data = Data()
            for await part in exec.stdout { data.append(part) }
            return data
        }
        trace("stdout finished; waitExit started")
        let exitCode = try await withAirTTYTestDeadline("netd exec exit status", timeout: airTTYRealProcessTestHangLimit) {
            try await exec.waitExit()
        }
        XCTAssertEqual(stdout, Data((marker + "\n").utf8))
        trace("waitExit completed")
        XCTAssertEqual(exitCode, 0)
        await exec.close()

        let invalidCredentialsTarget = AirTTYConnectionTarget(
            serverID: "swift-netd-integration-bad-auth",
            host: target.host,
            port: target.port,
            username: "unauthorized",
            authMethod: "password",
            identityAgent: "none",
            timeoutSeconds: netdTestOperationSeconds,
            bypassOverride: .off
        )
        let wrongCredentials = AirTTYEndpointCredentials(password: "wrong-fixture-password")
        do {
            trace("invalid credentials openPTY started")
            _ = try await withAirTTYTestDeadline("netd PTY authentication rejection", timeout: airTTYRealProcessTestHangLimit) {
                try await client.openPTY(
                    invalidCredentialsTarget, size: connectionTestSize, term: "xterm", interactive: false,
                    credentialSource: fixedSource(wrongCredentials, target: invalidCredentialsTarget),
                    requestContext: .init(source: .background)
                )
            }
            XCTFail("Expected the daemon to write an authentication error before PTY session metadata")
        } catch let error as AirTTYConnError {
            trace("invalid credentials openPTY threw \(error.code)")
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
    private var processes: [(Process, DispatchSemaphore)] = []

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

    func start(trace: @Sendable (String) -> Void) async throws -> Endpoint {
        trace("building loopback SSH fixture")
        let ssh = try build("connection-ssh", "./../Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go")
        trace("loopback SSH fixture built; building netd")
        let netd = try build("sshmon-netd", "./netd/cmd/sshmon-netd")
        trace("netd built; starting loopback SSH fixture")
        let ready = scratch.appendingPathComponent("ssh.json")
        try await launchReady(ssh, arguments: [ready.path], log: "ssh", readyPath: ready.path)
        let endpoint = try JSONDecoder().decode(Endpoint.self, from: Data(contentsOf: ready))
        // Provider registration needs a nonempty account scope, even with a local fixture.
        let session = stateDirectory.appendingPathComponent("session.json")
        try Data(#"{"loggedIn":false,"user":{"id":"swift-loopback"}}"#.utf8).write(to: session)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: session.path)
        trace("loopback SSH fixture ready; starting netd")

        try await launchReady(
            netd,
            arguments: ["daemon", "--state-dir", stateDirectory.path, "--control-socket", socketPath],
            log: "netd", readyPath: socketPath
        )
        trace("netd ready")
        return endpoint
    }

    private func launchReady(_ binary: URL, arguments: [String], log: String, readyPath: String) async throws {
        let directory = Darwin.open(scratch.path, O_EVTONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directory, eventMask: .write, queue: .global())
        let checkReadiness: @Sendable () -> Void = {
            if FileManager.default.fileExists(atPath: readyPath) { continuation.yield(()) }
        }
        source.setRegistrationHandler(handler: checkReadiness)
        source.setEventHandler(handler: checkReadiness)
        source.setCancelHandler { @Sendable in _ = Darwin.close(directory) }
        source.activate()
        defer {
            source.cancel()
            continuation.finish()
        }
        let process = try launch(binary, arguments: arguments, log: log) { _ in continuation.finish() }
        do {
            try await nextAirTTYTestEvent(events, "\(log) readiness at \(readyPath)", timeout: airTTYRealProcessTestHangLimit)
        } catch AirTTYTestWaitError.streamFinished {
            throw launchFailure(log)
        }
        guard process.isRunning else { throw launchFailure(log) }
    }

    func stop() {
        for (process, exited) in processes.reversed() where process.isRunning {
            process.terminate()
            if exited.wait(timeout: .now() + .seconds(90)) == .timedOut, process.isRunning {
                XCTFail("Fixture PID \(process.processIdentifier) still running after TERM in \(scratch.path)")
                kill(process.processIdentifier, SIGKILL)
            }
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
        environment: [String: String]? = nil, onExit: (@Sendable (Process) -> Void)? = nil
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
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { child in
            exited.signal()
            onExit?(child)
        }
        try process.run()
        processes.append((process, exited))
        return process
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
