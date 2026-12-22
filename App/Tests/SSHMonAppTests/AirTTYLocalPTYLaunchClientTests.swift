import AppKit
import Foundation
import os
@testable import SSHMonCore
import SSHMonSSHMac
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class AirTTYLocalPTYLaunchClientTests: XCTestCase {
    func testLocalPTYLaunchSpecNormalizesCommandArgvAndMinimalEnvWithoutLeakingSecrets() throws {
        let sessionID = UUID()
        let request = WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "/tmp",
            preset: .claudeCode,
            customCommand: ""
        )
        let built = LocalPTYLaunchSpec.buildRequest(
            sessionID: sessionID,
            launchRequest: request,
            environment: ["SHELL": "/bin/zsh", "HTTP_PROXY": "http://127.0.0.1:7890", "SECRET_APP_VAR": "never-copy"],
            additionalEnv: [
                "AIRTTY_WORKSPACE": "/tmp",
                "AIRTTY_HOOK_TOKEN": "must-strip-token",
                "HTTP_PROXY": "http://evil.invalid:9999",
                "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib"
            ],
            injectHookEnv: true,
            size: TerminalSize(cols: 100, rows: 30)
        )

        XCTAssertTrue(built.requiresManagedCreate)
        XCTAssertEqual(built.sessionID, sessionID)
        XCTAssertEqual(built.cwd, LocalPTYLaunchSpec.resolveWorkingDirectory("/tmp"))
        XCTAssertEqual(built.command, "/bin/zsh")
        XCTAssertEqual(built.args, ["-l", "-i", "-c", "claude"])
        XCTAssertTrue(built.injectHookEnv)
        XCTAssertEqual(built.env["AIRTTY_WORKSPACE"], "/tmp")
        XCTAssertEqual(built.env["AIRTTY_WORKSPACE_ROOT"], LocalPTYLaunchSpec.resolveWorkingDirectory("/tmp"))
        XCTAssertNil(built.env["SECRET_APP_VAR"])
        XCTAssertNil(built.env["AIRTTY_HOOK_TOKEN"])
        XCTAssertNil(built.env["HTTP_PROXY"])
        XCTAssertNil(built.env["DYLD_INSERT_LIBRARIES"])
        XCTAssertEqual(built.labels["agentKind"], "claude")
        XCTAssertNil(built.labels["AIRTTY_HOOK_TOKEN"])

        // Plain default login shell has requiresManagedCreate == false and omits AIRTTY_WORKSPACE_ROOT.
        let plain = LocalPTYLaunchSpec.buildRequest(
            sessionID: UUID(),
            launchRequest: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "~",
                preset: .loginShell,
                customCommand: ""
            ),
            environment: ["SHELL": "/bin/zsh"],
            additionalEnv: [:],
            injectHookEnv: false,
            size: TerminalSize(cols: 80, rows: 24)
        )
        XCTAssertFalse(plain.requiresManagedCreate)
        XCTAssertNil(plain.cwd)
        XCTAssertNil(plain.command)
        XCTAssertTrue(plain.args.isEmpty)
        XCTAssertNil(plain.env["AIRTTY_WORKSPACE_ROOT"])

        // Explicit executable + argv preserves exact argument boundaries without shell wrapping.
        let explicit = LocalPTYLaunchSpec.buildExecutableRequest(
            sessionID: UUID(),
            cwd: "/tmp",
            executablePath: "/usr/bin/env",
            args: ["FOO=bar baz", "echo", "hello world"],
            additionalEnv: [:],
            injectHookEnv: false,
            size: TerminalSize(cols: 80, rows: 24)
        )
        XCTAssertEqual(explicit.command, "/usr/bin/env")
        XCTAssertEqual(explicit.args, ["FOO=bar baz", "echo", "hello world"])
    }

    func testLaunchWorkbenchSessionNeverCreatesProductionFakeScaffoldWhenSpawnFails() async {
        _ = NSApplication.shared
        let model = AppModel(isDemo: false, autoLaunchMeshDaemon: false, initialServers: [])
        defer { Task { @MainActor in await model.shutdown() } }

        model.workbenchState.defaultHooksInstalled = true
        model.workbenchState.onSpawnLocalPTYSession = { _ in nil }

        let request = WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "/tmp",
            preset: .claudeCode,
            customCommand: ""
        )
        model.launchWorkbenchSession(request)

        XCTAssertTrue(model.workbenchState.localSessions.isEmpty, "Failed production launch must NEVER insert a fake scaffold session")
        XCTAssertTrue(model.workbenchState.localPTYSessions.isEmpty)
        let notice = model.workbenchState.lastLaunchNotice ?? ""
        XCTAssertFalse(notice.contains("本地终端已就绪"), "Must never display fake readiness notice: \(notice)")
        XCTAssertFalse(notice.isEmpty, "Must surface a real launch failure notice")
    }

    func testLocalPTYSessionDemoModeRunsThroughTerminalSessionCoreWithoutSpawningProcess() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-app-demo-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }

        let request = WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "~",
            preset: .claudeCode,
            customCommand: ""
        )
        let session = LocalPTYSession(
            request: request,
            isDemo: true,
            isDark: true,
            appearanceStore: makeTestAppearanceStore(),
            connectionService: nil,
            localPTYLauncher: nil,
            checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        session.start()
        await session.waitForLaunchSettlement()

        XCTAssertFalse(session.isRunning, "Demo preview must never claim a running local shell")
        XCTAssertTrue(session.isDemo)
        let item = session.toSessionItem()
        XCTAssertTrue(item.isDemoPreview)
        let core = try XCTUnwrap(session.core)
        try await waitForAirTTYTerminalState("demo output rendered") {
            core.metrics.totalParsedBytes > 0
        }
        await core.waitUntilParserIdle()
        let screen = await core.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 23, endCol: 79))
        XCTAssertTrue(screen.contains("AirTTY Demo"), screen)
        await session.detach()
    }

    func testLocalPTYSessionStartAndRestartPreservePaneHookUUIDAndWorkspaceRoot() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-app-restart-uuid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }

        let paneID = UUID()
        let service = FakeConnectionService(defaultRoute: AirTTYRoute(
            kind: .local, engine: nil, via: nil, rttMs: 0, bypassTUN: false,
            interface: nil, peerService: nil, observedAt: Date()
        ))
        let launcher = RecordingLocalPTYLauncher()
        let session = LocalPTYSession(
            id: paneID,
            request: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "/tmp",
                preset: .claudeCode,
                customCommand: ""
            ),
            isDemo: false,
            isDark: true,
            appearanceStore: makeTestAppearanceStore(),
            connectionService: service,
            localPTYLauncher: launcher,
            checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        let expectedRoot = LocalPTYSession.resolveWorkingDirectory("/tmp")

        session.start(additionalEnv: ["AIRTTY_WORKSPACE_ROOT": expectedRoot], injectHookEnv: true)
        await session.waitForLaunchSettlement()
        session.restart(additionalEnv: ["AIRTTY_WORKSPACE_ROOT": expectedRoot], injectHookEnv: true)
        await session.waitForLaunchSettlement()

        #if SSHMON_MAS
        XCTAssertTrue(launcher.requests.isEmpty, "MAS sandbox must never invoke local PTY launcher")
        guard case .policyDenied = session.createFailure else {
            return XCTFail("Expected MAS .policyDenied createFailure, got \(String(describing: session.createFailure))")
        }
        #else
        XCTAssertEqual(launcher.requests.count, 2)
        XCTAssertEqual(launcher.requests[0].sessionID, paneID)
        XCTAssertEqual(launcher.requests[1].sessionID, paneID, "Hook UUID must stay identical to pane ID across restart")
        XCTAssertEqual(launcher.requests[0].env["AIRTTY_WORKSPACE_ROOT"], expectedRoot)
        XCTAssertEqual(launcher.requests[1].env["AIRTTY_WORKSPACE_ROOT"], expectedRoot)
        #endif
        await session.detach()
    }

    func testLocalPTYSessionRestartUsesCurrentSurfaceLayoutDimensions() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-app-restart-size-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }

        let service = FakeConnectionService(defaultRoute: AirTTYRoute(
            kind: .local, engine: nil, via: nil, rttMs: 0, bypassTUN: false,
            interface: nil, peerService: nil, observedAt: Date()
        ))
        let launcher = RecordingLocalPTYLauncher()
        let session = LocalPTYSession(
            request: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "/tmp",
                preset: .claudeCode,
                customCommand: ""
            ),
            isDemo: false,
            isDark: true,
            appearanceStore: makeTestAppearanceStore(),
            connectionService: service,
            localPTYLauncher: launcher,
            checkpoints: TerminalCheckpointStore(directory: tempDir),
            initialSize: TerminalSize(cols: 80, rows: 24)
        )

        let initialCols = session.columns
        let initialRows = session.rows
        XCTAssertEqual(initialCols, session.surfaceView.currentLayoutSnapshot.columns)
        XCTAssertEqual(initialRows, session.surfaceView.currentLayoutSnapshot.rows)

        session.start(injectHookEnv: false)
        await session.waitForLaunchSettlement()

        // Resize the terminal view directly (simulating a window resize when sizeChanged does not fire).
        session.terminal.frame = NSRect(x: 0, y: 0, width: 1200, height: 720)
        session.terminal.layoutSubtreeIfNeeded()
        let resizedLayout = session.surfaceView.currentLayoutSnapshot
        XCTAssertGreaterThan(resizedLayout.columns, initialCols)
        XCTAssertGreaterThan(resizedLayout.rows, initialRows)
        XCTAssertEqual(session.columns, resizedLayout.columns)
        XCTAssertEqual(session.rows, resizedLayout.rows)

        session.restart(injectHookEnv: false)
        await session.waitForLaunchSettlement()

        #if SSHMON_MAS
        XCTAssertTrue(launcher.requests.isEmpty, "MAS sandbox must never invoke local PTY launcher")
        guard case .policyDenied = session.createFailure else {
            return XCTFail("Expected MAS .policyDenied createFailure, got \(String(describing: session.createFailure))")
        }
        #else
        XCTAssertEqual(launcher.requests.count, 2)
        XCTAssertEqual(launcher.requests[0].size, TerminalSize(cols: initialCols, rows: initialRows))
        XCTAssertEqual(
            launcher.requests[1].size,
            TerminalSize(cols: resizedLayout.columns, rows: resizedLayout.rows),
            "Restart must use the live surface layout snapshot dimensions, not stale initial size"
        )
        #endif
        await session.detach()
    }

    func testWorkbenchLocalTerminalPaneSurfacesPlainShellLinkFailureWithRetryBanner() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-app-pane-banner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }

        let service = FakeConnectionService(defaultRoute: AirTTYRoute(
            kind: .local, engine: nil, via: nil, rttMs: 0, bypassTUN: false,
            interface: nil, peerService: nil, observedAt: Date()
        ))
        let expectedError = AirTTYConnError(code: .internal, message: "local PTY open failed", retryable: false, stage: .channel)
        service.enqueueError(expectedError, for: .openPTY)

        let session = LocalPTYSession(
            request: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "~",
                preset: .loginShell,
                customCommand: ""
            ),
            isDemo: false,
            isDark: true,
            appearanceStore: makeTestAppearanceStore(),
            connectionService: service,
            localPTYLauncher: RecordingLocalPTYLauncher(),
            checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        session.start(injectHookEnv: false)
        await session.waitForLaunchSettlement()

        let pane = WorkbenchLocalTerminalPane(activeSession: session, onRestartSession: {})
        #if SSHMON_MAS
        guard case .createFailed(.policyDenied) = pane.primaryBanner else {
            return XCTFail("Expected MAS .policyDenied banner, got \(String(describing: pane.primaryBanner))")
        }
        XCTAssertTrue(service.openedPTYRequests.isEmpty)
        #else
        try await waitForCondition("plain shell link failure surfaces banner") {
            session.linkError == expectedError
        }
        XCTAssertEqual(pane.primaryBanner, .linkFailed(expectedError))

        // Retrying plain shell succeeds and natural exit surfaces .exited(0) banner.
        session.restart(injectHookEnv: false)
        try await waitForCondition("restarted plain shell attaches") { session.isConnected }
        XCTAssertNil(pane.primaryBanner)
        let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[1].sessionID])
        handle.scriptExitCode(0)
        handle.finishOutput()
        try await waitForCondition("exited plain shell surfaces exited banner") {
            pane.primaryBanner == .exited(0)
        }
        #endif
    }

    func testWorkbenchLocalTerminalPaneSurfacesReconciledExitWithoutRetryAndUnconfirmedClose() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-app-pane-reconcile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }

        let paneID = UUID()
        let route = AirTTYRoute(
            kind: .local, engine: nil, via: nil, rttMs: 0, bypassTUN: false,
            interface: nil, peerService: nil, observedAt: Date()
        )
        let service = FakeConnectionService(defaultRoute: route)
        await service.fakePTYSessions.insert(
            AirTTYPTYSessionInfo(
                ptySessionID: paneID.uuidString,
                shellGeneration: 1,
                name: "This Mac",
                nameIsDefault: true,
                opener: .init(kind: .thisDevice, deviceName: "This Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil),
                route: route,
                serverID: nil,
                labels: nil,
                attachments: [],
                cols: 80,
                rows: 24,
                baseOffset: 0,
                currentOffset: 0,
                exited: true,
                exitCode: 9,
                createdAt: Date(),
                lastActivityAt: Date(),
                detachedAt: Date()
            )
        )
        let session = LocalPTYSession(
            id: paneID,
            request: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "/tmp",
                preset: .claudeCode,
                customCommand: ""
            ),
            isDemo: false,
            isDark: true,
            appearanceStore: makeTestAppearanceStore(),
            connectionService: service,
            localPTYLauncher: FailingAppLocalPTYLauncher(),
            checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        session.start(injectHookEnv: true)
        await session.waitForLaunchSettlement()

        let pane = WorkbenchLocalTerminalPane(activeSession: session, onRestartSession: {})
        #if SSHMON_MAS
        guard case .createFailed(.policyDenied) = pane.primaryBanner else {
            return XCTFail("Expected MAS .policyDenied banner, got \(String(describing: pane.primaryBanner))")
        }
        #else
        // Closing while creation result is indeterminate keeps tab and shows background-list prompt.
        let closeOutcome = await session.closeUnattachedTab()
        XCTAssertEqual(closeOutcome, .terminationUnconfirmed(error: nil))
        guard case .lifecycle(.terminationUnconfirmed(let msg)) = pane.primaryBanner else {
            return XCTFail("Expected terminationUnconfirmed banner, got \(String(describing: pane.primaryBanner))")
        }
        XCTAssertTrue(msg.contains("后台会话列表"), msg)

        // Reconciling finds exited session (code 9) and surfaces .reconciledExited(9) without retry prompt.
        let reconciled = await session.reconcileIndeterminateCreation()
        XCTAssertTrue(reconciled)
        XCTAssertEqual(pane.primaryBanner, .reconciledExited(9))
        XCTAssertNil(session.createFailure)
        #endif
    }

    func testLocalPTYSessionForwardsCoreQuotaHintToOnOutputChunkAndQuotaCoordinator() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-app-quota-chunk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }

        let service = FakeConnectionService(defaultRoute: AirTTYRoute(
            kind: .local, engine: nil, via: nil, rttMs: 0, bypassTUN: false,
            interface: nil, peerService: nil, observedAt: Date()
        ))
        let session = LocalPTYSession(
            request: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "~",
                preset: .loginShell,
                customCommand: ""
            ),
            isDemo: false,
            isDark: true,
            appearanceStore: makeTestAppearanceStore(),
            connectionService: service,
            localPTYLauncher: RecordingLocalPTYLauncher(),
            checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        let quotaCoordinator = WorkbenchQuotaCoordinator(isDemo: false)
        var capturedChunk: String?
        session.onOutputChunk = { text in
            capturedChunk = text
            quotaCoordinator.ingestTerminalText(text, agentKind: .claude, nodeID: "local", sessionID: session.id, immediate: true)
        }
        session.start(injectHookEnv: false)
        #if SSHMON_MAS
        await session.waitForLaunchSettlement()
        guard case .policyDenied = session.createFailure else {
            return XCTFail("Expected MAS .policyDenied failure, got \(String(describing: session.createFailure))")
        }
        XCTAssertTrue(service.openedPTYRequests.isEmpty)
        #else
        try await waitForCondition("local session attaches") { session.isConnected }
        let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
        handle.emitOutput("Current session\r\n45% left\r\nResets in 1h 30m\r\n")
        try await waitForCondition("quota coordinator receives passive terminal snapshot") {
            quotaCoordinator.snapshotsByAgent[.claude]?.fiveHour?.remainingPercent == 45
        }
        XCTAssertTrue(capturedChunk?.contains("45% left") == true)
        #endif
        await session.detach()
    }

    private func waitForCondition(
        _ label: String,
        timeout: Duration = .seconds(5),
        _ predicate: @escaping @MainActor () -> Bool
    ) async throws {
        try await withAirTTYTestDeadline(label, timeout: timeout) { @MainActor in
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
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let already = slot.withLock { s -> Bool in
                            if s.done { return true }
                            s.cont = cont; return false
                        }
                        if already { cont.resume(); return }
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
}

private struct FailingAppLocalPTYLauncher: AirTTYLocalPTYLaunching {
    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        _ = request
        throw AirTTYLocalPTYLaunchError.indeterminate(message: "socket dropped after write")
    }
}

private final class RecordingLocalPTYLauncher: AirTTYLocalPTYLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [AirTTYLocalPTYLaunchRequest] = []
    var requests: [AirTTYLocalPTYLaunchRequest] { lock.withLock { _requests } }

    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        lock.withLock { _requests.append(request) }
        return AirTTYLocalPTYLaunchResult(ptySessionID: request.sessionID.uuidString)
    }
}
