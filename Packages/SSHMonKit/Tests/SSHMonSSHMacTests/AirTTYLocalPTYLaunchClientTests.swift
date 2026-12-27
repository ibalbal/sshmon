import SSHMonShared
#if os(macOS)
import Darwin
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class AirTTYLocalPTYLaunchClientTests: XCTestCase {
    func testCreateLocalPTYSendsExactContractFieldsAndDecodesManagedPTYSessionInfo() async throws {
        let captured = CapturedPOSTBox()
        let sessionID = UUID()
        let server = MockUnixSocketPairServer { method, path, body in
            captured.record(method: method, path: path, body: body)
            let payload = """
            {"session":{"sessionId":"\(sessionID.uuidString)","cwd":"/tmp","command":"/bin/zsh","args":["-l","-i","-c","claude"],"cols":120,"rows":36,"ringCapacityBytes":2097152,"baseOffset":0,"currentOffset":0,"writeMode":"exclusive","attachmentCount":0,"exited":false,"createdAt":1765171200000}}
            """
            return .json(statusCode: 201, body: Data(payload.utf8))
        }
        let client = AirTTYLocalPTYClient(connectionProvider: { _ in try server.connectClientFD() })
        let request = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: "/tmp",
            command: "/bin/zsh",
            args: ["-l", "-i", "-c", "claude"],
            env: ["AIRTTY_WORKSPACE": "/tmp/repo"],
            injectHookEnv: true,
            term: "xterm-256color",
            size: TerminalSize(cols: 120, rows: 36),
            labels: ["tabId": sessionID.uuidString, "agentKind": "claude"]
        )

        let result = try await client.createLocalPTY(request)
        XCTAssertEqual(result, AirTTYLocalPTYLaunchResult(ptySessionID: sessionID.uuidString))
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.lastMethod, "POST")
        XCTAssertEqual(captured.lastPath, "/v1/agent/local-pty")

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: captured.lastBody) as? [String: Any])
        XCTAssertEqual(json["sessionId"] as? String, sessionID.uuidString)
        XCTAssertEqual(json["cwd"] as? String, "/tmp")
        XCTAssertEqual(json["command"] as? String, "/bin/zsh")
        XCTAssertEqual(json["args"] as? [String], ["-l", "-i", "-c", "claude"])
        XCTAssertEqual(json["env"] as? [String: String], ["AIRTTY_WORKSPACE": "/tmp/repo"])
        XCTAssertEqual(json["injectHookEnv"] as? Bool, true)
        XCTAssertEqual(json["term"] as? String, "xterm-256color")
        XCTAssertEqual(json["cols"] as? Int, 120)
        XCTAssertEqual(json["rows"] as? Int, 36)
        XCTAssertEqual(json["labels"] as? [String: String], ["tabId": sessionID.uuidString, "agentKind": "claude"])
    }

    func testSharedAirTTYLocalPTYClientNegotiatesConnHelloExactlyOnceAcrossMultipleCreates() async throws {
        let helloCount = OSAllocatedUnfairLock(initialState: 0)
        let createCount = OSAllocatedUnfairLock(initialState: 0)
        let client = AirTTYLocalPTYClient(connectionProvider: { _ in
            var pair: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw AirTTYSocketError.unavailable
            }
            let clientFD = pair[0]
            let serverFD = pair[1]
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(serverFD) }
                var buf = [UInt8](repeating: 0, count: 16384)
                let n = Darwin.recv(serverFD, &buf, buf.count, 0)
                let text = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
                let firstLine = text.components(separatedBy: "\r\n").first ?? ""
                let bodyData: Data
                let statusLine: String
                if firstLine == meshHelloRequest {
                    helloCount.withLock { $0 += 1 }
                    statusLine = "HTTP/1.1 200 OK"
                    bodyData = Data(meshHelloBody.utf8)
                } else {
                    createCount.withLock { $0 += 1 }
                    let parts = text.components(separatedBy: "\r\n\r\n")
                    let rawBody = Data(parts.dropFirst().joined(separator: "\r\n\r\n").utf8)
                    let sid: String
                    do {
                        let parsed = try JSONSerialization.jsonObject(with: rawBody) as? [String: Any]
                        sid = parsed?["sessionId"] as? String ?? "missing"
                    } catch {
                        XCTFail("Failed to decode local-pty request JSON: \(error)")
                        sid = "decode-error"
                    }
                    let payload = """
                    {"session":{"sessionId":"\(sid)","cwd":"/tmp","command":"/bin/zsh","args":[],"cols":80,"rows":24,"ringCapacityBytes":2097152,"baseOffset":0,"currentOffset":0,"writeMode":"exclusive","attachmentCount":0,"exited":false,"createdAt":1765171200000}}
                    """
                    statusLine = "HTTP/1.1 201 Created"
                    bodyData = Data(payload.utf8)
                }
                let head = "\(statusLine)\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var wire = Data(head.utf8)
                wire.append(bodyData)
                _ = wire.withUnsafeBytes { Darwin.send(serverFD, $0.baseAddress!, $0.count, 0) }
            }
            return clientFD
        })

        let id1 = UUID()
        let id2 = UUID()
        let r1 = try await client.createLocalPTY(AirTTYLocalPTYLaunchRequest(sessionID: id1, cwd: "/tmp", command: "/bin/zsh"))
        let r2 = try await client.createLocalPTY(AirTTYLocalPTYLaunchRequest(sessionID: id2, cwd: "/tmp", command: "/bin/zsh"))
        XCTAssertEqual(r1.ptySessionID, id1.uuidString)
        XCTAssertEqual(r2.ptySessionID, id2.uuidString)
        XCTAssertEqual(createCount.withLock { $0 }, 2)
        XCTAssertEqual(helloCount.withLock { $0 }, 1, "Reused AirTTYLocalPTYClient must negotiate /v1/conn/hello exactly once")
    }

    func testCreateLocalPTYMapsErrorCodesAndRejects409AndMalformedResponsesWithoutRetry() async throws {
        let sessionID = UUID()
        let baseRequest = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: "/tmp",
            command: "/bin/sh",
            args: ["-c", "echo hi"]
        )

        // 1. HTTP 409 Conflict -> .conflict (NEVER treated as success).
        do {
            let calls = CapturedPOSTBox()
            let server = MockUnixSocketPairServer { method, path, body in
                calls.record(method: method, path: path, body: body)
                return .json(statusCode: 409, body: Data(#"{"error":"pty session already exists"}"#.utf8))
            }
            let client = AirTTYLocalPTYClient(connectionProvider: { _ in try server.connectClientFD() })
            do {
                _ = try await client.createLocalPTY(baseRequest)
                XCTFail("Expected HTTP 409 conflict to throw")
            } catch let error as AirTTYLocalPTYLaunchError {
                guard case .conflict(let sid, let msg) = error else {
                    return XCTFail("Expected .conflict, got \(error)")
                }
                XCTAssertEqual(sid, sessionID.uuidString)
                XCTAssertTrue(msg.contains("already exists"))
            }
            XCTAssertEqual(calls.count, 1)
        }

        // 2. HTTP 403 Forbidden (MAS / sandbox mode) -> .policyDenied.
        do {
            let calls = CapturedPOSTBox()
            let server = MockUnixSocketPairServer { method, path, body in
                calls.record(method: method, path: path, body: body)
                return .json(statusCode: 403, body: Data(#"{"error":"local host PTY is disabled in sandbox mode"}"#.utf8))
            }
            let client = AirTTYLocalPTYClient(connectionProvider: { _ in try server.connectClientFD() })
            do {
                _ = try await client.createLocalPTY(baseRequest)
                XCTFail("Expected HTTP 403 to throw")
            } catch let error as AirTTYLocalPTYLaunchError {
                guard case .policyDenied(let msg) = error else {
                    return XCTFail("Expected .policyDenied, got \(error)")
                }
                XCTAssertTrue(msg.contains("sandbox"))
            }
            XCTAssertEqual(calls.count, 1)
        }

        // 3. HTTP 400 maxSessions -> .maxSessions.
        do {
            let server = MockUnixSocketPairServer { _, _, _ in
                .json(statusCode: 400, body: Data(#"{"error":"max concurrent persistent PTY sessions (64) reached"}"#.utf8))
            }
            let client = AirTTYLocalPTYClient(connectionProvider: { _ in try server.connectClientFD() })
            do {
                _ = try await client.createLocalPTY(baseRequest)
                XCTFail("Expected maxSessions to throw")
            } catch let error as AirTTYLocalPTYLaunchError {
                guard case .maxSessions = error else {
                    return XCTFail("Expected .maxSessions, got \(error)")
                }
            }
        }

        // 4. HTTP 503 -> .daemonUnavailable.
        do {
            let server = MockUnixSocketPairServer { _, _, _ in
                .json(statusCode: 503, body: Data(#"{"error":"pty manager unavailable"}"#.utf8))
            }
            let client = AirTTYLocalPTYClient(connectionProvider: { _ in try server.connectClientFD() })
            do {
                _ = try await client.createLocalPTY(baseRequest)
                XCTFail("Expected 503 to throw")
            } catch let error as AirTTYLocalPTYLaunchError {
                guard case .daemonUnavailable = error else {
                    return XCTFail("Expected .daemonUnavailable, got \(error)")
                }
            }
        }

        // 5. HTTP 412 upgradeRequired -> .upgradeRequired.
        do {
            let upgradeErr = AirTTYConnError(
                code: .upgradeRequired,
                message: "upgrade local netd",
                retryable: false,
                stage: .channel,
                upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
            )
            let server = MockUnixSocketPairServer(
                hello: .json(statusCode: 412, body: try AirTTYConnectionJSON.makeEncoder().encode(upgradeErr))
            ) { _, _, _ in
                XCTFail("POST must not run after 412 hello")
                return .json(statusCode: 500, body: Data())
            }
            let client = AirTTYLocalPTYClient(connectionProvider: { _ in try server.connectClientFD() })
            do {
                _ = try await client.createLocalPTY(baseRequest)
                XCTFail("Expected 412 upgradeRequired")
            } catch let error as AirTTYLocalPTYLaunchError {
                guard case .upgradeRequired(let connErr) = error else {
                    return XCTFail("Expected .upgradeRequired, got \(error)")
                }
                XCTAssertEqual(connErr.code, .upgradeRequired)
            }
        }

        // 6. Mismatched sessionId, empty sessionId, or wrong AirTTYPTYSessionInfo schema -> .invalidResponse.
        let invalidBodies = [
            #"{"session":{"sessionId":"other-session-id"}}"#,
            #"{"session":{"sessionId":"   "}}"#,
            #"{"ptySessionId":"\#(sessionID.uuidString)"}"#
        ]
        for badBody in invalidBodies {
            let server = MockUnixSocketPairServer { _, _, _ in
                .json(statusCode: 201, body: Data(badBody.utf8))
            }
            let client = AirTTYLocalPTYClient(connectionProvider: { _ in try server.connectClientFD() })
            do {
                _ = try await client.createLocalPTY(baseRequest)
                XCTFail("Expected invalidResponse for \(badBody)")
            } catch let error as AirTTYLocalPTYLaunchError {
                guard case .invalidResponse = error else {
                    return XCTFail("Expected .invalidResponse for \(badBody), got \(error)")
                }
            }
        }
    }

    func testCreateLocalPTYDropAfterWriteReturnsIndeterminateWithSingleAttempt() async throws {
        let sessionID = UUID()
        let postAttempts = OSAllocatedUnfairLock(initialState: 0)
        let client = AirTTYLocalPTYClient(connectionProvider: { _ in
            var pair: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw AirTTYSocketError.unavailable
            }
            let clientFD = pair[0]
            let serverFD = pair[1]
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(serverFD) }
                var buf = [UInt8](repeating: 0, count: 8192)
                let n = Darwin.recv(serverFD, &buf, buf.count, 0)
                let text = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
                let firstLine = text.components(separatedBy: "\r\n").first ?? ""
                if firstLine == meshHelloRequest {
                    let body = Data(meshHelloBody.utf8)
                    let head = "HTTP/1.1 200 OK\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    var wire = Data(head.utf8)
                    wire.append(body)
                    _ = wire.withUnsafeBytes { Darwin.send(serverFD, $0.baseAddress!, $0.count, 0) }
                } else {
                    // POST bytes arrived on server; drop connection immediately without writing any response.
                    postAttempts.withLock { $0 += 1 }
                }
            }
            return clientFD
        })

        let request = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: "/tmp",
            command: "/bin/sh",
            args: ["-c", "echo once"]
        )
        do {
            _ = try await client.createLocalPTY(request)
            XCTFail("Expected .indeterminate when socket drops after POST write")
        } catch let error as AirTTYLocalPTYLaunchError {
            guard case .indeterminate = error else {
                return XCTFail("Expected .indeterminate, got \(error)")
            }
        }
        XCTAssertEqual(postAttempts.withLock { $0 }, 1, "Indeterminate POST must NEVER be automatically retried")

        // Contrast: daemon unreachable BEFORE POST write returns .daemonUnavailable (not .indeterminate).
        let unavailableClient = AirTTYLocalPTYClient(connectionProvider: { _ in throw AirTTYSocketError.unavailable })
        do {
            _ = try await unavailableClient.createLocalPTY(request)
            XCTFail("Expected .daemonUnavailable")
        } catch let error as AirTTYLocalPTYLaunchError {
            guard case .daemonUnavailable = error else {
                return XCTFail("Expected .daemonUnavailable, got \(error)")
            }
        }
    }

    @MainActor
    func testRealNetdCreateLocalPTYAttachWriteDetachReattachAndTerminate() async throws {
        let fixture = try RealNetdLocalPTYFixture()
        addTeardownBlock { fixture.stop() }
        _ = try await fixture.startNetd()

        let connectionClient = fixture.makeConnectionClient()
        let launcher = fixture.makeLocalPTYClient()
        let checkpointStore = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let defaults = AirTTYPreferences()
        let appearance = TerminalAppearanceStore(defaults: defaults)

        let workDir = fixture.scratch.appendingPathComponent("workdir", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let resolvedWorkDir: String = {
            if let cPath = Darwin.realpath(workDir.path, nil) {
                defer { free(cPath) }
                return String(cString: cPath)
            }
            return workDir.path
        }()

        let sessionID = UUID()
        let controller = AirTTYLocalPTYSessionController(
            id: sessionID,
            displayName: "sh",
            appearanceStore: appearance,
            checkpoints: checkpointStore,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: connectionClient,
            launcher: launcher,
            initialSize: TerminalSize(cols: 100, rows: 30)
        )
        let request = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: resolvedWorkDir,
            command: "/bin/sh",
            args: ["-i"],
            env: ["AIRTTY_TEST_MARKER": "marker-05cb-ok"],
            injectHookEnv: true,
            term: "xterm-256color",
            size: TerminalSize(cols: 100, rows: 30),
            labels: ["tabId": sessionID.uuidString, "agentKind": "claude"]
        )
        controller.start(request: request)
        await controller.waitForLaunchSettlement()

        try await waitForState("real netd local PTY attaches and acquires control") {
            controller.isAttached && controller.state?.controlRole == .controller && controller.state?.canWrite == true
        }
        let ptyID = try XCTUnwrap(controller.hostedPTYSessionID)
        XCTAssertEqual(ptyID, sessionID.uuidString)

        // Write real commands verifying cwd, env override, and daemon-injected hook session ID.
        let core = try XCTUnwrap(controller.core)
        core.send(.text("printf 'CWD=%s ENV=%s HOOK=%s\\n' \"$PWD\" \"$AIRTTY_TEST_MARKER\" \"$AIRTTY_SESSION_ID\"\r"))
        try await waitForScreen(core, containing: "ENV=marker-05cb-ok")
        let screen1 = await core.screenText(range: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 29, endCol: 99))
        XCTAssertTrue(screen1.contains("CWD=\(resolvedWorkDir)"), screen1)
        XCTAssertTrue(screen1.contains("HOOK=\(sessionID.uuidString)"), screen1)

        // Detach keeps the hosted process alive in netd.
        await controller.detach()
        let listed = try await connectionClient.ptySessions.list(peerNodeID: nil)
        let alive = try XCTUnwrap(listed.first(where: { $0.ptySessionID == ptyID }))
        XCTAssertFalse(alive.exited)

        // Reattach to the exact same PTY stays observer until explicitly claiming control, then continues I/O.
        let reattached = AirTTYLocalPTYSessionController(
            id: UUID(),
            displayName: "sh",
            appearanceStore: appearance,
            checkpoints: checkpointStore,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: connectionClient,
            launcher: launcher,
            initialSize: TerminalSize(cols: 100, rows: 30)
        )
        reattached.attachExisting(ptySessionID: ptyID, resumeOffset: 0, labels: [:])
        try await waitForState("reattached local PTY attaches as observer") {
            reattached.isAttached && reattached.state?.controlState?.role == .observer
        }
        let claim = await reattached.requestControl()
        XCTAssertEqual(claim, .submitted)
        try await waitForState("explicit requestControl promotes reattached session to controller") {
            reattached.state?.controlRole == .controller && reattached.state?.canWrite == true
        }
        let reCore = try XCTUnwrap(reattached.core)
        reCore.send(.text("printf 'REATTACHED_OK_05CB\\n'\r"))
        try await waitForScreen(reCore, containing: "REATTACHED_OK_05CB")

        // Closing with terminating(expecting:) ends the hosted process cleanly.
        let reattachedIdentity = try XCTUnwrap(reattached.currentAttachmentIdentity)
        let outcome = await reattached.forget(.terminating(expecting: reattachedIdentity))
        XCTAssertEqual(outcome, .forgotten)
        let afterClose = try await connectionClient.ptySessions.list(peerNodeID: nil)
        if let residual = afterClose.first(where: { $0.ptySessionID == ptyID }) {
            XCTAssertTrue(residual.exited, "Terminated PTY must be exited or removed")
        }
        try await MeshIPCClient(socketPath: fixture.socketPath, stateDirectory: fixture.stateDirectory.path).shutdown(timeout: 3)
    }

    @MainActor
    func testRealNetdWorkspaceRootRestartKeepsHookUUIDReconcilesExitedAndEmitsQuotaChunk() async throws {
        let fixture = try RealNetdLocalPTYFixture()
        addTeardownBlock { fixture.stop() }
        _ = try await fixture.startNetd()

        let connectionClient = fixture.makeConnectionClient()
        let launcher = fixture.makeLocalPTYClient()
        let checkpointStore = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let defaults = AirTTYPreferences()
        let appearance = TerminalAppearanceStore(defaults: defaults)

        let workDir = fixture.scratch.appendingPathComponent("ws-root", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let resolvedWorkDir: String = {
            if let cPath = Darwin.realpath(workDir.path, nil) {
                defer { free(cPath) }
                return String(cString: cPath)
            }
            return workDir.path
        }()

        // 1. Create with AIRTTY_WORKSPACE_ROOT + injectHookEnv, verify quota output chunk, exit, then restart with SAME UUID.
        let sessionID = UUID()
        let controller = AirTTYLocalPTYSessionController(
            id: sessionID,
            displayName: "sh",
            appearanceStore: appearance,
            checkpoints: checkpointStore,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: connectionClient,
            launcher: launcher,
            initialSize: TerminalSize(cols: 100, rows: 30)
        )
        let (quotaStream, quotaContinuation) = AsyncStream<String>.makeStream()
        controller.onOutputChunk = { chunk in quotaContinuation.yield(chunk) }

        let run1Request = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: resolvedWorkDir,
            command: "/bin/sh",
            args: ["-i"],
            env: ["AIRTTY_WORKSPACE_ROOT": resolvedWorkDir],
            injectHookEnv: true,
            term: "xterm-256color",
            size: TerminalSize(cols: 100, rows: 30),
            labels: ["tabId": sessionID.uuidString, "agentKind": "claude"]
        )
        controller.start(request: run1Request)
        await controller.waitForLaunchSettlement()
        try await waitForState("run1 attaches as controller") {
            controller.isAttached && controller.state?.controlRole == .controller && controller.state?.canWrite == true
        }
        let core1 = try XCTUnwrap(controller.core)
        core1.send(.text("printf 'RUN1 HOOK=%s WS=%s\\nYou'\\''ve hit your limit · resets 4pm\\n' \"$AIRTTY_SESSION_ID\" \"$AIRTTY_WORKSPACE_ROOT\"\r"))
        try await waitForScreen(core1, containing: "WS=\(resolvedWorkDir)")
        let screen1 = await core1.screenText(range: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 29, endCol: 99))
        XCTAssertTrue(screen1.contains("HOOK=\(sessionID.uuidString)"), screen1)
        let matchedQuota = try await Self.withTimeout("real netd live quota output triggers onOutputChunk", seconds: 10) {
            for await chunk in quotaStream {
                if chunk.contains("hit your limit") { return chunk }
            }
            return ""
        }
        quotaContinuation.finish()
        XCTAssertTrue(matchedQuota.contains("hit your limit"), matchedQuota)

        // Exit process cleanly (leaves exited entry in netd 5-minute TTL table).
        core1.send(.text("exit 0\r"))
        try await waitForState("run1 exits cleanly") { controller.exitCode == 0 }

        // Restart using the EXACT SAME sessionID + AIRTTY_WORKSPACE_ROOT (must evict exited TTL entry, zero 409).
        controller.restart(request: run1Request)
        await controller.waitForLaunchSettlement()
        try await waitForState("run2 restarts and attaches as controller with same UUID") {
            controller.isAttached && controller.state?.controlRole == .controller && controller.state?.canWrite == true
        }
        XCTAssertEqual(controller.hostedPTYSessionID, sessionID.uuidString)
        let core2 = try XCTUnwrap(controller.core)
        core2.send(.text("printf 'RUN2 HOOK=%s WS=%s\\n' \"$AIRTTY_SESSION_ID\" \"$AIRTTY_WORKSPACE_ROOT\"\r"))
        try await waitForScreen(core2, containing: "RUN2 HOOK=\(sessionID.uuidString)")
        let screen2 = await core2.screenText(range: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 29, endCol: 99))
        XCTAssertTrue(screen2.contains("WS=\(resolvedWorkDir)"), screen2)
        let run2Identity = try XCTUnwrap(controller.currentAttachmentIdentity)
        let closed = await controller.forget(.terminating(expecting: run2Identity))
        XCTAssertEqual(closed, .forgotten)

        // 2. Reconcile indeterminate POST against a real netd session that already executed and exited with code 7.
        let exitedID = UUID()
        let exitedReq = AirTTYLocalPTYLaunchRequest(
            sessionID: exitedID,
            cwd: resolvedWorkDir,
            command: "/bin/sh",
            args: ["-c", "exit 7"],
            env: ["AIRTTY_WORKSPACE_ROOT": resolvedWorkDir],
            injectHookEnv: true,
            size: TerminalSize(cols: 80, rows: 24)
        )
        _ = try await launcher.createLocalPTY(exitedReq)
        try await Self.withTimeout("short-lived real netd session exits", seconds: 10) {
            let updates = await connectionClient.events.updates()
            for await state in updates {
                if state.ptySessions[exitedID.uuidString]?.exited == true { return }
            }
        }
        let indeterminateController = AirTTYLocalPTYSessionController(
            id: exitedID,
            displayName: "sh",
            appearanceStore: appearance,
            checkpoints: checkpointStore,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: connectionClient,
            launcher: FailingIndeterminateLauncher(),
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        indeterminateController.start(request: exitedReq)
        await indeterminateController.waitForLaunchSettlement()
        let foundExited = await indeterminateController.reconcileIndeterminateCreation()
        XCTAssertTrue(foundExited)
        XCTAssertNil(indeterminateController.createFailure)
        XCTAssertEqual(
            indeterminateController.reconciledExit,
            AirTTYLocalPTYReconciledExit(ptySessionID: exitedID.uuidString, exitCode: 7)
        )

        try await MeshIPCClient(socketPath: fixture.socketPath, stateDirectory: fixture.stateDirectory.path).shutdown(timeout: 3)
    }

    @MainActor
    private func waitForState(_ label: String, _ predicate: @escaping @MainActor () -> Bool) async throws {
        try await Self.withTimeout(label, seconds: 20) { @MainActor in
            while !predicate() {
                try Task.checkCancellation()
                let slot = OSAllocatedUnfairLock<(cont: CheckedContinuation<Void, Never>?, done: Bool)>(initialState: (nil, false))
                let wake: @Sendable () -> Void = {
                    let cont = slot.withLock { s -> CheckedContinuation<Void, Never>? in
                        guard !s.done else { return nil }
                        s.done = true; let c = s.cont; s.cont = nil; return c
                    }
                    cont?.resume()
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let already = slot.withLock { s -> Bool in
                            if s.done { return true }
                            s.cont = continuation; return false
                        }
                        if already { continuation.resume(); return }
                        withObservationTracking {
                            if predicate() { wake() }
                        } onChange: {
                            Task { @MainActor in wake() }
                        }
                    }
                } onCancel: { wake() }
            }
        }
    }

    @MainActor
    private func waitForScreen(_ core: TerminalSessionCore, containing needle: String) async throws {
        try await Self.withTimeout("screen text '\(needle)'", seconds: 20) { @MainActor in
            while true {
                await core.waitUntilParserIdle()
                let text = await core.screenText(range: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 29, endCol: 99))
                if text.contains(needle) { return }
                let observedOffset = core.metrics.parsedOffset
                try Task.checkCancellation()
                let slot = OSAllocatedUnfairLock<(cont: CheckedContinuation<Void, Never>?, done: Bool)>(initialState: (nil, false))
                let wake: @Sendable () -> Void = {
                    let cont = slot.withLock { s -> CheckedContinuation<Void, Never>? in
                        guard !s.done else { return nil }
                        s.done = true; let c = s.cont; s.cont = nil; return c
                    }
                    cont?.resume()
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let already = slot.withLock { s -> Bool in
                            if s.done { return true }
                            s.cont = continuation; return false
                        }
                        if already { continuation.resume(); return }
                        withObservationTracking {
                            if core.metrics.parsedOffset != observedOffset { wake() }
                        } onChange: {
                            Task { @MainActor in wake() }
                        }
                    }
                } onCancel: { wake() }
            }
        }
    }

    private static func withTimeout<T: Sendable>(
        _ label: String,
        seconds: Int,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                let state = OSAllocatedUnfairLock<(cont: CheckedContinuation<Void, Never>?, timer: DispatchSourceTimer?, done: Bool)>(
                    initialState: (nil, nil, false)
                )
                let finish: @Sendable () -> Void = {
                    let (cont, timer) = state.withLock { s -> (CheckedContinuation<Void, Never>?, DispatchSourceTimer?) in
                        guard !s.done else { return (nil, nil) }
                        s.done = true
                        let c = s.cont; let t = s.timer
                        s.cont = nil; s.timer = nil
                        return (c, t)
                    }
                    timer?.cancel()
                    cont?.resume()
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
                        timer.schedule(deadline: .now() + .seconds(seconds))
                        timer.setEventHandler { finish() }
                        let alreadyDone = state.withLock { s -> Bool in
                            if s.done { return true }
                            s.cont = cont
                            s.timer = timer
                            return false
                        }
                        if alreadyDone {
                            timer.cancel()
                            cont.resume()
                        } else {
                            timer.resume()
                        }
                    }
                } onCancel: {
                    finish()
                }
                try Task.checkCancellation()
                throw NSError(domain: "AirTTYLocalPTYLaunchClientTests", code: 99, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out after \(seconds)s waiting for \(label)"
                ])
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

private final class CapturedPOSTBox: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(method: String, path: String, body: Data)] = []

    var count: Int { lock.withLock { entries.count } }
    var lastMethod: String { lock.withLock { entries.last?.method ?? "" } }
    var lastPath: String { lock.withLock { entries.last?.path ?? "" } }
    var lastBody: Data { lock.withLock { entries.last?.body ?? Data() } }

    func record(method: String, path: String, body: Data) {
        lock.withLock { entries.append((method, path, body)) }
    }
}

private struct FailingIndeterminateLauncher: AirTTYLocalPTYLaunching {
    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        _ = request
        throw AirTTYLocalPTYLaunchError.indeterminate(message: "simulated socket drop after POST")
    }
}

private final class RealNetdLocalPTYFixture {
    let root: URL
    let scratch: URL
    let stateDirectory: URL
    let checkpointDirectory: URL
    let socketPath: String
    private var processes: [Process] = []

    init() throws {
        root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        scratch = URL(fileURLWithPath: "/tmp/airtty-05cb-\(String(UUID().uuidString.prefix(10)))")
        stateDirectory = scratch.appendingPathComponent("state", isDirectory: true)
        checkpointDirectory = scratch.appendingPathComponent("checkpoints", isDirectory: true)
        socketPath = scratch.appendingPathComponent("netd.sock").path
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: checkpointDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func makeConnectionClient() -> ConnectionClient {
        ConnectionClient(transport: UnixSocketTransport(socketPath: socketPath, stateDirectory: stateDirectory.path))
    }

    func makeLocalPTYClient() -> AirTTYLocalPTYClient {
        AirTTYLocalPTYClient(socketPath: socketPath, stateDirectory: stateDirectory.path)
    }

    func startNetd() async throws -> Process {
        let binary = try ensureNetdBinary()
        var env = ProcessInfo.processInfo.environment
        env["SHELL"] = "/bin/sh"
        env["HOME"] = scratch.path
        env["PS1"] = "$ "

        let logURL = scratch.appendingPathComponent("netd.log")
        try Data().write(to: logURL)
        let out = try FileHandle(forWritingTo: logURL)
        defer {
            do { try out.close() } catch { XCTFail("Failed to close netd log handle: \(error)") }
        }

        let dirFD = Darwin.open(scratch.path, O_EVTONLY | O_CLOEXEC)
        guard dirFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let (events, cont) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let socketPath = self.socketPath
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: dirFD, eventMask: .write, queue: .global())
        let check: @Sendable () -> Void = {
            if FileManager.default.fileExists(atPath: socketPath) { cont.yield(true) }
        }
        source.setRegistrationHandler(handler: check)
        source.setEventHandler(handler: check)
        source.setCancelHandler { @Sendable in _ = Darwin.close(dirFD) }
        source.activate()
        defer { source.cancel(); cont.finish() }

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["daemon", "--state-dir", stateDirectory.path, "--control-socket", socketPath]
        proc.currentDirectoryURL = scratch
        proc.environment = env
        proc.standardOutput = out
        proc.standardError = out
        proc.terminationHandler = { _ in cont.yield(false) }
        try proc.run()
        processes.append(proc)

        var iterator = events.makeAsyncIterator()
        guard let ready = await iterator.next(), ready, proc.isRunning else {
            let log: String
            do { log = try String(contentsOf: logURL, encoding: .utf8) } catch { log = "<unreadable: \(error)>" }
            throw NSError(domain: "RealNetdLocalPTYFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "netd failed to start:\n\(log)"])
        }
        return proc
    }

    func stop() {
        for process in processes.reversed() where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        do {
            if FileManager.default.fileExists(atPath: scratch.path) {
                try FileManager.default.removeItem(at: scratch)
            }
        } catch {
            XCTFail("Failed to remove scratch dir \(scratch.path): \(error)")
        }
    }

    private func ensureNetdBinary() throws -> URL {
        let fixtureDir = root.appendingPathComponent(".build/p2-05c-b-netd-fixture", isDirectory: true)
        let netdURL = fixtureDir.appendingPathComponent("sshmon-netd")
        if FileManager.default.isExecutableFile(atPath: netdURL.path) { return netdURL }
        try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)

        var env = ProcessInfo.processInfo.environment
        env["GOTOOLCHAIN"] = "local"
        env["GOSUMDB"] = env["GOSUMDB"] ?? "off"
        var candidates: [String] = []
        if let custom = env["SSHMON_GO_BIN"], !custom.isEmpty {
            candidates.append(URL(fileURLWithPath: custom).appendingPathComponent("go").path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/opt/go@1.25/bin/go",
            "/usr/local/opt/go@1.25/bin/go",
            "/opt/homebrew/bin/go",
            "/usr/local/go/bin/go",
            "/usr/bin/go"
        ])
        let goPath = candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/opt/go@1.25/bin/go"

        let buildLog = scratch.appendingPathComponent("build-netd.log")
        try Data().write(to: buildLog)
        let handle = try FileHandle(forWritingTo: buildLog)
        defer {
            do { try handle.close() } catch { XCTFail("Failed to close build log handle: \(error)") }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: goPath)
        proc.arguments = ["build", "-mod=readonly", "-o", netdURL.path, "./netd/cmd/sshmon-netd"]
        proc.currentDirectoryURL = root.appendingPathComponent("mesh", isDirectory: true)
        proc.environment = env
        proc.standardOutput = handle
        proc.standardError = handle
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            let log: String
            do { log = try String(contentsOf: buildLog, encoding: .utf8) } catch { log = "<unreadable: \(error)>" }
            throw NSError(domain: "RealNetdLocalPTYFixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "go build netd failed:\n\(log)"])
        }
        return netdURL
    }
}
#endif
