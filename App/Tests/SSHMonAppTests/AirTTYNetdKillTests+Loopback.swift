import SSHMonShared
#if !SSHMON_MAS
import Darwin
import Dispatch
import Foundation
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
import os
@testable import SSHMonApp
@testable import SSHMonCore

extension AirTTYNetdKillTests {
    func withLoopbackService(
        _ scenario: String,
        trustFixture: Bool = true,
        traceAuthentication: Bool = false,
        run: (ConnectionClient, SSHEndpoint, URL, MeshDaemonController) async throws -> Void
    ) async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["AIRTTY_NETD_KILL_FIXTURE_DIR"] else {
            throw XCTSkip("Set AIRTTY_NETD_KILL_FIXTURE_DIR to run the isolated real-netd \(scenario) test.")
        }
        let fixtures = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let netd = fixtures.appendingPathComponent("sshmon-netd")
        let scratch = URL(fileURLWithPath: "/tmp/airtty-\(scenario)-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: scratch) }
        let process = Process()
        if traceAuthentication { process.environment = ["AIRTTY_R2_FIXTURE_AUTH_TRACE": "1"] }
        let endpoint = try await startSSH(process, executable: fixtures.appendingPathComponent("connection-ssh"), in: scratch)

        let defaults = AirTTYPreferences()
        addTeardownBlock { @MainActor in
        }
        let daemon = MeshDaemonController(
            isDemo: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: scratch.appendingPathComponent("netd.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            defaults: defaults,
            netdURLProvider: { netd }
        )
        addTeardownBlock { @MainActor in
            await daemon.shutdown(stopBackgroundDaemon: true)
        }
        let service = ConnectionClient(transport: UnixSocketTransport(
            socketPath: daemon.controlSocketPath, stateDirectory: daemon.stateDirectory.path
        ))
        daemon.startObservingDaemonLink { await service.events.updates() }
        _ = try await daemonEpoch(in: service)
        if trustFixture {
            try await service.trust.accept(host: "127.0.0.1", port: endpoint.port, publicKey: endpoint.publicKey, replace: false)
        }
        try await run(service, endpoint, scratch, daemon)
    }

    func verifySFTPAndMonitor(
        _ service: ConnectionClient,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)?,
        in scratch: URL
    ) async throws {
        let handle = try await service.openSFTP(
            target, interactive: false, credentialSource: credentialSource, requestContext: .init(source: .background)
        )
        let sftp = SFTPStreamClient(handle: handle)
        defer { sftp.close() }
        try await sftp.performHandshake()
        let root = try await sftp.realPath(".")
        let initial = try await sftp.listDirectory(root)
        XCTAssertTrue(initial.isEmpty)
        let remoteDirectory = SFTPPath.join(root, "uploads")
        try await sftp.makeDirectory(remoteDirectory)
        let directories = try await sftp.listDirectory(root)
        XCTAssertEqual(directories.map(\.name), ["uploads"])
        XCTAssertTrue(directories.first?.navigatesAsDirectory == true)
        let data = Data((0..<196_608).map { UInt8(truncatingIfNeeded: $0) })
        let source = scratch.appendingPathComponent("source.bin")
        let destination = scratch.appendingPathComponent("download.bin")
        let remote = SFTPPath.join(remoteDirectory, "roundtrip.bin")
        try data.write(to: source)
        try await sftp.uploadFile(localURL: source, remotePath: remote)
        let uploaded = try await sftp.listDirectory(remoteDirectory)
        XCTAssertEqual(uploaded.map(\.name), ["roundtrip.bin"])
        XCTAssertEqual(uploaded.first?.size, UInt64(data.count))
        try await sftp.downloadFile(remotePath: remote, expectedSize: UInt64(data.count), localURL: destination)
        XCTAssertEqual(try Data(contentsOf: destination), data)

        let monitor = try await service.openMonitor(
            target, options: AirTTYMonitorOptions(basicScript: "airtty fixture monitor"), interactive: false,
            credentialSource: credentialSource,
            requestContext: .init(source: .background)
        )
        let line: String
        do {
            var lines = monitor.lines.makeAsyncIterator()
            let first = try await lines.next()
            line = try XCTUnwrap(first)
            await monitor.close()
            let end = try await lines.next()
            XCTAssertNil(end)
        } catch {
            await monitor.close()
            throw error
        }
        var decoder = LinuxFrameDecoder()
        var processor = LinuxMetricsProcessor()
        let frames = try decoder.append(Data((line + "\n").utf8))
        let snapshot = try XCTUnwrap(frames.compactMap { processor.process($0, slowHibernated: true) }.first)
        XCTAssertEqual(snapshot.host?.hostname, "loopback-fixture")
        XCTAssertEqual(snapshot.cpu?.overallPercent, 17)
        print("P1-05 5c-1 real netd: SFTP list/upload/download matched \(data.count) bytes; monitor parsed loopback-fixture.")
    }

    func loopbackServer(_ endpoint: SSHEndpoint) -> ServerDefinition {
        ServerDefinition(
            host: "127.0.0.1", port: endpoint.port, username: "fixture", authentication: .password,
            identityAgent: "none", usesSSHConfig: false
        )
    }

    /// A single temporary action provides the initial password across all three channels.
    func loopbackTarget(_ server: ServerDefinition) throws -> (
        target: AirTTYConnectionTarget,
        credentialSource: any AirTTYCredentialSource
    ) {
        let configuration = server.sshConfiguration(useSavedCredentials: false, allowsAuthenticationInteraction: false)
        let target = try configuration.connectionTarget { _ in
            AirTTYTargetIdentityMetadata(identityAgent: "none")
        }
        let source = AirTTYQuickConnectCredentialSource(
            target: target, oneTimeTarget: AirTTYEndpointCredentials(password: "loopback-fixture-password")
        )
        return (target, source)
    }

    /// Production saved-server path: the platform source reads the saved password from an isolated Keychain service
    /// each time netd actually authenticates the saved server.
    func savedPasswordLoopbackTarget(_ server: ServerDefinition) throws -> (
        target: AirTTYConnectionTarget,
        credentialSource: any AirTTYCredentialSource
    ) {
        let store = CredentialsStore(service: "com.airtty.tests.netd-kill.\(server.id.uuidString)", allowInteraction: false)
        guard store.isAvailable else { throw XCTSkip("Fixture Keychain is unavailable") }
        let configuration = server.sshConfiguration(useSavedCredentials: true, allowsAuthenticationInteraction: false)
        let reference = try XCTUnwrap(configuration.credentialRef)
        try store.save(password: "loopback-fixture-password", for: reference)
        addTeardownBlock { try? store.deletePassword(for: reference) }
        let target = try configuration.connectionTarget(credentialStore: store)
        let source = configuration.credentialSource(target: target, registry: nil, credentialStore: store)
        return (target, source)
    }

    func daemonEpoch(in service: ConnectionClient, after previous: String? = nil) async throws -> String {
        let updates = await service.events.updates()
        let label = previous == nil ? "initial daemon SSE epoch" : "replacement daemon SSE epoch"
        return try await nextAirTTYTestEvent(updates, label, timeout: airTTYRealProcessTestHangLimit) { state in
            guard case .up(let epoch) = state.link, epoch != previous else { return nil }
            return epoch
        }
    }

    func startSSH(_ process: Process, executable: URL, in scratch: URL) async throws -> SSHEndpoint {
        let ready = scratch.appendingPathComponent("ssh.json")
        let directory = Darwin.open(scratch.path, O_EVTONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(.EIO) }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directory, eventMask: .write, queue: .global())
        let checkReadiness: @Sendable () -> Void = {
            if FileManager.default.fileExists(atPath: ready.path) { continuation.yield(()) }
        }
        source.setRegistrationHandler(handler: checkReadiness)
        source.setEventHandler(handler: checkReadiness)
        source.setCancelHandler { @Sendable in _ = Darwin.close(directory) }
        source.activate()
        defer {
            source.cancel()
            continuation.finish()
        }
        process.executableURL = executable
        process.arguments = [ready.path]
        let (exits, didExit) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { @Sendable _ in
            continuation.finish()
            didExit.yield(())
            didExit.finish()
        }
        try process.run()
        addTeardownBlock {
            if process.isRunning { process.terminate() }
            try await nextAirTTYTestEvent(exits, "loopback SSH teardown", timeout: airTTYRealProcessTestHangLimit)
        }
        try await nextAirTTYTestEvent(events, "loopback SSH readiness file", timeout: airTTYRealProcessTestHangLimit)
        return try JSONDecoder().decode(SSHEndpoint.self, from: Data(contentsOf: ready))
    }

    func terminal(_ server: ServerDefinition, service: ConnectionClient) -> SSHTerminalSession {
        let session = SSHTerminalSession(
            server: server, isDemo: false,
            useSavedCredentials: { false }, connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        session.persistentSessionMode = .off
        return session
    }
}
#endif
