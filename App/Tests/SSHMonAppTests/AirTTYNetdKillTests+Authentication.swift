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
    func testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce() async throws {
        try await withLoopbackService("remember", trustFixture: false) { service, endpoint, _, _ in
            let evidence = ProcessInfo.processInfo.environment["AIRTTY_C1_EVIDENCE_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
            let result = try await AirTTYConcurrentAuthenticationScenario.run(
                service, port: endpoint.port, evidence: evidence, platform: "macOS direct App test host with real netd"
            )
            print(result)
        }
        try await withLoopbackService("auth", traceAuthentication: true) { service, endpoint, scratch, daemon in
            let registry = AirTTYCredentialBindingRegistry()
            let server = loopbackServer(endpoint)
            registry.syncSnapshot(servers: [server], jumps: [])
            let store = R2CountingMacStore()
            observeSharedPresentation(service, credentialStore: store, bindingRegistry: registry)
            let trace = scratch.appendingPathComponent("fixture-home/auth.trace")
            try await verifyMacCallers(service, server, registry, store, trace, daemon.daemonLogURL, cancel: true)
            try await verifyMacCallers(service, server, registry, store, trace, daemon.daemonLogURL, cancel: false)
            let config = server.sshConfiguration()
            let target = try config.connectionTarget()
            let credentialSource = config.credentialSource(target: target, registry: registry, credentialStore: store)
            try await verifyForward(service, target: target, credentialSource: credentialSource, echoPort: endpoint.echoPort)
            XCTAssertEqual(store.passwordReads, 2)
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8).filter { $0 == "A" }.count, 1)
            print("C.1 independent macOS monitor/PTY/SFTP plus forward, one cancelled round then one accepted password")
        }
    }

    func testRealQuickConnectAcrossChannelsAndEpoch() async throws {
        try await withLoopbackService("quick", traceAuthentication: true) { service, endpoint, scratch, daemon in
            let trace = scratch.appendingPathComponent("fixture-home/auth.trace")
            let server = loopbackServer(endpoint)
            let (target, source) = try loopbackTarget(server)
            let registry = AirTTYCredentialBindingRegistry()
            let store = R2CountingMacStore()
            observeSharedPresentation(service, credentialStore: store, bindingRegistry: registry)
            let epoch = try await daemonEpoch(in: service)
            let events = await recordAuthorizationEvents(service)
            // A single temporary action spans three actual wire protocols.
            try await verifySFTPAndMonitor(service, target: target, credentialSource: source, in: scratch)
            let ssh = terminal(server, service: service)
            ssh.start(target: target, credentialSource: source, focusOnConnect: false)
            try await waitForAirTTYTerminalState("temporary PTY attached") { ssh.status == .connected }
            try await sendSSHMarker("quick", in: ssh)
            await ssh.shutdown()
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "SA")
            XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty })
            guard let spawned = daemon.spawnedDaemon, spawned.isRunning, spawned.pid > 1 else {
                return XCTFail("isolated netd exited before restart")
            }
            XCTAssertEqual(Darwin.kill(spawned.pid, SIGKILL), 0)
            _ = try await daemonEpoch(in: service, after: epoch)
            let presentation = AirTTYConnectionPresentation.shared
            let probe = Task {
                try await service.maintenance.test(target, timeoutSeconds: nil, interactive: true,
                    credentialSource: source, requestContext: .init(source: .foreground))
            }
            defer { probe.cancel() }
            try await waitForAirTTYTerminalState("consumed temporary password must prompt after epoch change") {
                presentation.presentation.current?.prompt.kind == .password
            }
            let item = try XCTUnwrap(presentation.presentation.current)
            try await verifyDirectedPassword(item, service: service)
            presentation.answer(.init(accepted: true, secret: "loopback-fixture-password", remember: false), for: item)
            let report = try await probe.value
            XCTAssertTrue(report.authenticated)
            let borrowed = try await service.openSFTP(target, interactive: false, credentialSource: source,
                                                     requestContext: .init(source: .background))
            await borrowed.close()
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "SASA")
            XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty }, "Directed prompts must never enter the public event history")
            XCTAssertTrue(store.isEmpty)
            print("C.1 temporary SFTP/monitor/PTY authenticated once, new epoch prompted once then borrowed")
        }
    }

    private func verifyDirectedPassword(_ item: AirTTYPromptPresenter.Item, service: ConnectionClient) async throws {
        let state = await service.events.current
        XCTAssertEqual(Set(state.prompts.keys), [item.prompt.id])
        let request = try XCTUnwrap(state.directedRequests[item.prompt.id])
        XCTAssertEqual(request.snapshot, item.snapshot)
        XCTAssertNotNil(request.context.confirmation)
    }

    // Observe the unbuffered applied SSE events. netd publishes one connecting state per
    // issued ticket (connsvc/tickets.go). Exclude snapshot replay and never retain secrets.
    private struct AuthorizationEvents: Sendable {
        var tickets: Set<String> = []
        var publicPrompts: Set<String> = []
    }

    private func recordAuthorizationEvents(_ service: ConnectionClient, onTicket: @escaping @Sendable (Int) -> Void = { _ in }) async -> OSAllocatedUnfairLock<AuthorizationEvents> {
        let recorder = OSAllocatedUnfairLock(initialState: AuthorizationEvents())
        await service.events.observeAppliedEvents { event in
            guard event.cursor.sequence != 0 else { return }
            let count = recorder.withLock { events -> Int? in
                switch event.payload {
                case .state(let state) where state.state == .connecting:
                    events.tickets.insert(state.sessionID)
                    return events.tickets.count
                case .prompt(let prompt):
                    events.publicPrompts.insert(prompt.id)
                default: break
                }
                return nil
            }
            if let count { onTicket(count) }
        }
        return recorder
    }

    func testRealSavedCredentialsAcrossEpoch() async throws {
        try await withLoopbackService("saved", traceAuthentication: true) { service, endpoint, scratch, daemon in
            let registry = AirTTYCredentialBindingRegistry()
            let server = loopbackServer(endpoint)
            registry.syncSnapshot(servers: [server], jumps: [])
            let store = R2CountingMacStore()
            try store.save(password: "loopback-fixture-password", for: .server(server.id))
            observeSharedPresentation(service, credentialStore: store, bindingRegistry: registry)
            let trace = scratch.appendingPathComponent("fixture-home/auth.trace")
            let epoch = try await daemonEpoch(in: service)
            for round in 1...2 {
                if round == 2 {
                    guard let spawned = daemon.spawnedDaemon, spawned.isRunning, spawned.pid > 1 else {
                        return XCTFail("isolated netd exited before restart")
                    }
                    XCTAssertEqual(Darwin.kill(spawned.pid, SIGKILL), 0)
                    let replacement = try await daemonEpoch(in: service, after: epoch)
                    XCTAssertNotEqual(epoch, replacement)
                }
                let events = await recordAuthorizationEvents(service)
                let state = HostState(server: server, defaults: .init())
                state.useSavedCredentials = true
                let fleet = ConnectionController(model: state, service: service, credentialBindingRegistry: registry, credentialStore: store)
                let ssh = terminal(server, service: service)
                let files = SSHSFTPSession(defaults: .init(), server: server, isDemo: false, connectionService: service, useSavedCredentials: { false })
                XCTAssertEqual(store.passwordReads, round - 1)
                fleet.connect()
                try await waitForAirTTYTerminalState("explicit saved Fleet authorization") {
                    state.snapshot?.serverUptime == 42
                }
                XCTAssertEqual(store.passwordReads, round)
                let afterRead = store.readCount
                let expected = String(repeating: "SA", count: round)
                XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), expected)
                ssh.start()
                files.start()
                try await waitForAirTTYTerminalState("saved PTY and SFTP borrow", timeout: airTTYRealProcessTestHangLimit) {
                    ssh.status == .connected && files.status == .connected
                }
                try await sendSSHMarker("saved-\(round)", in: ssh)
                let client = try XCTUnwrap(files.client)
                _ = try await client.realPath(".")
                XCTAssertEqual(store.readCount, afterRead)
                XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), expected)
                XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty })
                print("C.1 saved round=\(round) passwordReads=\(store.passwordReads) trace=\(expected)")
                files.stop()
                await ssh.shutdown()
                await fleet.shutdown()
            }
        }
    }

    private func verifyMacCallers(
        _ service: ConnectionClient, _ server: ServerDefinition, _ registry: AirTTYCredentialBindingRegistry,
        _ store: R2CountingMacStore, _ trace: URL, _ log: URL, cancel: Bool
    ) async throws {
        let state = HostState(server: server, defaults: .init())
        state.useSavedCredentials = true
        let fleet = ConnectionController(model: state, service: service, credentialBindingRegistry: registry, credentialStore: store)
        let ssh = terminal(server, service: service)
        let files = SSHSFTPSession(defaults: .init(), server: server, isDemo: false, connectionService: service, useSavedCredentials: { false })
        addTeardownBlock { @MainActor in
            files.stop()
            await ssh.shutdown()
            await fleet.shutdown()
        }
        let presentation = AirTTYConnectionPresentation.shared
        let (tickets, issued) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { issued.finish() }
        let events = await recordAuthorizationEvents(service) { issued.yield($0) }
        let priorTrace = FileManager.default.fileExists(atPath: trace.path) ? try String(contentsOf: trace, encoding: .utf8) : ""
        let reads = store.passwordReads
        let offset = try Data(contentsOf: log).count
        fleet.connect()
        try await waitForAirTTYTerminalState("Fleet broker password", timeout: airTTYRealProcessTestHangLimit) {
            presentation.presentation.current?.prompt.kind == .password
        }
        let item = try XCTUnwrap(presentation.presentation.current)
        ssh.start()
        files.start()
        try await nextAirTTYTestEvent(tickets, "three connecting tickets", timeout: airTTYRealProcessTestHangLimit) { $0 >= 3 }
        // Ticket issuance precedes stream upgrade. Only the pool knows when both
        // followers are actually waiting on the leader's authentication result.
        try await waitForSharedDial(log, after: offset)
        let duringPrompt = events.withLock { $0 }
        XCTAssertEqual(duringPrompt.tickets.count, 3)
        XCTAssertTrue(duringPrompt.publicPrompts.isEmpty)
        try await verifyDirectedPassword(item, service: service)
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), priorTrace + "S")
        XCTAssertEqual(store.passwordReads - reads, 1)
        let materialReads = store.readCount
        let diagnostics: @MainActor () -> String = {
            "Fleet connecting=\(state.connecting) monitoring=\(state.isMonitoring), PTY=\(ssh.status), SFTP=\(files.status)"
        }
        if cancel {
            presentation.answer(.init(accepted: false, reason: .cancelled), for: item)
            try await waitForAirTTYTerminalState("leader cancellation reaches both followers", timeout: airTTYRealProcessTestHangLimit, diagnostics: diagnostics) {
                !state.connecting && !state.isMonitoring && ssh.status != .connecting && files.status != .connecting
            }
            XCTAssertNotEqual(ssh.status, .connected)
            XCTAssertNotEqual(files.status, .connected)
        } else {
            presentation.answer(.init(accepted: true, secret: "loopback-fixture-password", remember: false), for: item)
            try await waitForAirTTYTerminalState("three production channels ready", timeout: airTTYRealProcessTestHangLimit, diagnostics: diagnostics) {
                ssh.status == .connected && files.status == .connected && state.snapshot?.serverUptime == 42
            }
            try await sendSSHMarker("mac-concurrent", in: ssh)
            let client = try XCTUnwrap(files.client)
            let root = try await client.realPath(".")
            _ = try await client.listDirectory(root)
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8).filter { $0 == "A" }.count, 1)
        }
        XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty }, "Directed prompts must never enter the public event history")
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), priorTrace + (cancel ? "S" : "SA"))
        XCTAssertEqual(store.readCount, materialReads)
        XCTAssertEqual(store.passwordReads - reads, 1)
        XCTAssertTrue(store.isEmpty)
        print("C.1 cancel=\(cancel) tickets=\(duringPrompt.tickets.count) passwordReads=\(store.passwordReads - reads)")
    }


    private func waitForSharedDial(_ log: URL, after offset: Int) async throws {
        let fd = Darwin.open(log.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .global())
        source.setRegistrationHandler { @Sendable in continuation.yield(()) }
        source.setEventHandler { @Sendable in continuation.yield(()) }
        source.setCancelHandler { @Sendable in _ = Darwin.close(fd) }
        source.activate()
        defer { source.cancel(); continuation.finish() }
        try await withAirTTYTestDeadline("shared dial with three participants after netd.log byte \(offset)",
                                        timeout: airTTYRealProcessTestHangLimit) {
            for await _ in changes {
                let round = try Data(contentsOf: log).dropFirst(offset)
                if String(decoding: round, as: UTF8.self).contains("sshcore: shared dial participants=3\n") { return }
            }
            throw CancellationError()
        }
    }
}
#endif
