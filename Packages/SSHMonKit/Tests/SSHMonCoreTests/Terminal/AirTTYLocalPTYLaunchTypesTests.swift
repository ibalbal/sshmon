import SSHMonShared
import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

final class AirTTYLocalPTYLaunchTypesTests: XCTestCase {
    func testRequestRequiresManagedCreateAndValidatesFieldBoundaries() throws {
        let plain = AirTTYLocalPTYLaunchRequest(sessionID: UUID())
        XCTAssertFalse(plain.requiresManagedCreate)
        XCTAssertNoThrow(try plain.validate())

        let withCwd = AirTTYLocalPTYLaunchRequest(sessionID: UUID(), cwd: "/tmp")
        XCTAssertTrue(withCwd.requiresManagedCreate)
        XCTAssertNoThrow(try withCwd.validate())

        let withCommandAndArgs = AirTTYLocalPTYLaunchRequest(
            sessionID: UUID(),
            cwd: "/tmp",
            command: "/bin/zsh",
            args: ["-l", "-i", "-c", "claude --version"],
            env: ["AIRTTY_WORKSPACE": "/tmp/ws"],
            injectHookEnv: true,
            term: "xterm-256color",
            size: TerminalSize(cols: 120, rows: 36),
            labels: ["tabId": "tab-1", "agentKind": "claude"]
        )
        XCTAssertTrue(withCommandAndArgs.requiresManagedCreate)
        XCTAssertNoThrow(try withCommandAndArgs.validate())
        // Args remain distinct argv entries and are never concatenated into command.
        XCTAssertEqual(withCommandAndArgs.command, "/bin/zsh")
        XCTAssertEqual(withCommandAndArgs.args, ["-l", "-i", "-c", "claude --version"])

        // Args without explicit command must be rejected.
        let argsWithoutCommand = AirTTYLocalPTYLaunchRequest(sessionID: UUID(), args: ["-l"])
        XCTAssertThrowsError(try argsWithoutCommand.validate()) { error in
            guard case AirTTYLocalPTYLaunchError.invalidRequest = error else {
                return XCTFail("Expected .invalidRequest, got \(error)")
            }
        }

        // Relative cwd must be rejected.
        let relativeCwd = AirTTYLocalPTYLaunchRequest(sessionID: UUID(), cwd: "relative/dir")
        XCTAssertThrowsError(try relativeCwd.validate()) { error in
            guard case AirTTYLocalPTYLaunchError.invalidRequest = error else {
                return XCTFail("Expected .invalidRequest, got \(error)")
            }
        }

        // Forbidden loader/shell injection env keys must be rejected.
        for forbiddenKey in ["PATH", "SHELL", "ZDOTDIR", "DYLD_INSERT_LIBRARIES", "LD_PRELOAD", "BASH_FUNC_evil"] {
            let badEnv = AirTTYLocalPTYLaunchRequest(sessionID: UUID(), env: [forbiddenKey: "value"])
            XCTAssertThrowsError(try badEnv.validate(), "Expected forbidden key \(forbiddenKey) to fail") { error in
                guard case AirTTYLocalPTYLaunchError.invalidRequest = error else {
                    return XCTFail("Expected .invalidRequest for \(forbiddenKey), got \(error)")
                }
            }
        }

        // Oversized label key/value or count must be rejected.
        let longValue = String(repeating: "a", count: 257)
        let badLabel = AirTTYLocalPTYLaunchRequest(sessionID: UUID(), labels: ["k": longValue])
        XCTAssertThrowsError(try badLabel.validate()) { error in
            guard case AirTTYLocalPTYLaunchError.invalidRequest = error else {
                return XCTFail("Expected .invalidRequest for oversized label, got \(error)")
            }
        }

        // Secret-bearing keys must never be accepted in labels.
        let secretLabel = AirTTYLocalPTYLaunchRequest(sessionID: UUID(), labels: ["AIRTTY_HOOK_TOKEN": "tok-123"])
        XCTAssertThrowsError(try secretLabel.validate()) { error in
            guard case AirTTYLocalPTYLaunchError.invalidRequest = error else {
                return XCTFail("Expected .invalidRequest for secret label key, got \(error)")
            }
        }

        // Invalid dimensions must be rejected.
        let tinySize = AirTTYLocalPTYLaunchRequest(sessionID: UUID(), size: TerminalSize(cols: 1, rows: 0))
        XCTAssertThrowsError(try tinySize.validate()) { error in
            guard case AirTTYLocalPTYLaunchError.invalidRequest = error else {
                return XCTFail("Expected .invalidRequest for tiny size, got \(error)")
            }
        }
    }

    @MainActor
    func testPlainShellOpensViaStandardAttachmentWithoutCallingCreateLocalPTY() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let launcher = ScriptedLocalPTYLauncher(results: [])

        let sessionID = UUID()
        let controller = AirTTYLocalPTYSessionController(
            id: sessionID,
            displayName: "zsh",
            appearanceStore: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service,
            launcher: launcher,
            initialSize: TerminalSize(cols: 100, rows: 30)
        )

        let plainRequest = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            term: "xterm-256color",
            size: TerminalSize(cols: 100, rows: 30),
            labels: ["node": "local"]
        )
        controller.start(request: plainRequest)
        await controller.waitForLaunchSettlement()

        try await waitForAirTTYTerminalState("plain local shell attaches") { controller.isAttached }
        XCTAssertEqual(launcher.requests.count, 0, "Plain shell must use standard openPTY(.new), never POST /v1/agent/local-pty")
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        XCTAssertTrue(service.openedPTYRequests[0].target.local)
        XCTAssertNil(service.openedPTYRequests[0].resume)
        XCTAssertTrue(controller.isRunning)
        await controller.detach()
    }

    @MainActor
    func testParameterizedCreateAttachesObserveAndClaimsControlOnceOnlyNotOnColdRestore() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let sessionID = UUID()
        let ptyID = sessionID.uuidString
        let launcher = ScriptedLocalPTYLauncher(results: [
            .success(AirTTYLocalPTYLaunchResult(ptySessionID: ptyID))
        ])

        // First attach comes back as observer (matching .observe attachIntent).
        service.scriptPTYMetadata([
            .init(
                ptySessionID: ptyID,
                resumed: true,
                replayFrom: 0,
                replayUntil: 0,
                shellGeneration: 1,
                control: AirTTYPTYControlState(
                    role: .observer,
                    writeMode: "exclusive",
                    controllerDeviceName: nil,
                    controlLease: nil
                ),
                accessScope: .owner
            )
        ])

        let controller = AirTTYLocalPTYSessionController(
            id: sessionID,
            displayName: "claude",
            appearanceStore: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service,
            launcher: launcher,
            initialSize: TerminalSize(cols: 100, rows: 30)
        )

        let paramRequest = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: "/tmp",
            command: "/bin/zsh",
            args: ["-l", "-i", "-c", "claude"],
            injectHookEnv: true,
            term: "xterm-256color",
            size: TerminalSize(cols: 100, rows: 30),
            labels: ["agentKind": "claude"]
        )
        controller.start(request: paramRequest)
        await controller.waitForLaunchSettlement()

        try await waitForAirTTYTerminalState("parameterized local PTY attaches") { controller.isAttached }
        XCTAssertEqual(launcher.requests.count, 1)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        let openReq = service.openedPTYRequests[0]
        XCTAssertTrue(openReq.target.local)
        XCTAssertEqual(openReq.resume, AirTTYPTYResume(
            ptySessionID: ptyID,
            resumeOffset: 0,
            attachIntent: .observe,
            controlLease: nil
        ))

        let handle = try XCTUnwrap(service.ptyHandles[openReq.sessionID])
        try await waitForAirTTYTerminalState("one-shot claim_control issued after first attach") {
            controller.isRequestingControl
        }
        // Host arbitrates controller role via real controlChanged event.
        handle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .controller,
            writeMode: "exclusive",
            controllerDeviceName: "This Mac",
            controlLease: "lease-1"
        )))
        try await waitForAirTTYTerminalState("controller role reflected from real event") {
            controller.state?.controlRole == .controller && controller.state?.canWrite == true && !controller.isRequestingControl
        }
        // Losing control later to another device must NEVER auto-claim a second time.
        handle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .observer,
            writeMode: "exclusive",
            controllerDeviceName: "iPhone",
            controlLease: nil
        )))
        try await waitForAirTTYTerminalState("loss of control stays observer without second auto-claim") {
            controller.state?.controlRole == .observer && controller.state?.controllerDeviceName == "iPhone"
        }
        await controller.core?.waitUntilParserIdle()
        XCTAssertFalse(controller.isRequestingControl, "Auto-claim must be strictly one-shot")
        await controller.detach()

        // Subsequent cold restore of the same hosted PTY must NOT auto-claim control.
        service.scriptPTYMetadata([
            .init(
                ptySessionID: ptyID,
                resumed: true,
                replayFrom: 0,
                replayUntil: 0,
                shellGeneration: 1,
                control: AirTTYPTYControlState(
                    role: .observer,
                    writeMode: "exclusive",
                    controllerDeviceName: "Other Mac",
                    controlLease: nil
                ),
                accessScope: .owner
            )
        ])
        let coldController = AirTTYLocalPTYSessionController(
            id: UUID(),
            displayName: "claude",
            appearanceStore: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service,
            launcher: launcher,
            initialSize: TerminalSize(cols: 100, rows: 30)
        )
        coldController.attachExisting(ptySessionID: ptyID, resumeOffset: 0, labels: [:])
        try await waitForAirTTYTerminalState("cold restore attaches as observer") {
            coldController.isAttached && coldController.state?.controlState?.role == .observer
        }
        await coldController.core?.waitUntilParserIdle()
        XCTAssertFalse(coldController.isRequestingControl, "Cold restore must never auto-claim control")
        XCTAssertEqual(launcher.requests.count, 1, "Cold restore must never POST create")
        await coldController.detach()
    }

    @MainActor
    func testAttachFailureAfterCreateRetainsPTYIDAndRetryOnlyReattachesWithoutRePOST() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let sessionID = UUID()
        let ptyID = sessionID.uuidString
        let launcher = ScriptedLocalPTYLauncher(results: [
            .success(AirTTYLocalPTYLaunchResult(ptySessionID: ptyID))
        ])

        // First openPTY attempt fails with non-retryable channel error so attachment terminates cleanly.
        service.enqueueError(
            AirTTYConnError(code: .internal, message: "simulated attach failure", retryable: false, stage: .channel),
            for: .openPTY
        )
        // Second openPTY attempt succeeds on retry.
        service.scriptPTYMetadata([
            .init(
                ptySessionID: ptyID,
                resumed: true,
                replayFrom: 0,
                replayUntil: 0,
                shellGeneration: 1,
                control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil, controlLease: nil),
                accessScope: .owner
            )
        ])

        let controller = AirTTYLocalPTYSessionController(
            id: sessionID,
            displayName: "codex",
            appearanceStore: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service,
            launcher: launcher,
            initialSize: TerminalSize(cols: 90, rows: 28)
        )
        let req = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: "/tmp",
            command: "/bin/zsh",
            args: ["-l", "-i", "-c", "codex"],
            size: TerminalSize(cols: 90, rows: 28)
        )
        controller.start(request: req)
        await controller.waitForLaunchSettlement()

        try await waitForAirTTYTerminalState("first attach fails") {
            if case .ended(_, let err) = controller.state?.link { return err != nil }
            return false
        }
        XCTAssertEqual(launcher.requests.count, 1)
        XCTAssertEqual(controller.createdPTYSessionID, ptyID)
        XCTAssertTrue(controller.canRetryAttachOnly)
        XCTAssertFalse(controller.isRunning)

        // Retry attach must reuse createdPTYSessionID and NEVER call createLocalPTY again.
        controller.retryAttach()
        try await waitForAirTTYTerminalState("retry attach succeeds") { controller.isAttached }
        XCTAssertEqual(launcher.requests.count, 1, "Retry after attach failure must NEVER re-POST createLocalPTY")
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertEqual(service.openedPTYRequests[1].resume, AirTTYPTYResume(
            ptySessionID: ptyID,
            resumeOffset: 0,
            attachIntent: .observe,
            controlLease: nil
        ))
        await controller.detach()
    }

    @MainActor
    func testCreateErrorsPreserveRealSemanticsAndNeverAutoRetryOrFallback() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()

        let errorCases: [AirTTYLocalPTYLaunchError] = [
            .conflict(sessionID: "dup", message: "already exists"),
            .policyDenied(message: "local host PTY is disabled in sandbox mode"),
            .indeterminate(message: "connection lost after write")
        ]

        for expected in errorCases {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let launcher = ScriptedLocalPTYLauncher(results: [.failure(expected)])
            let sessionID = UUID()
            let controller = AirTTYLocalPTYSessionController(
                id: sessionID,
                displayName: "claude",
                appearanceStore: appearance,
                checkpoints: store,
                checkpointing: nil,
                hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: service,
                launcher: launcher,
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(
                sessionID: sessionID,
                cwd: "/tmp",
                command: "/bin/zsh",
                args: ["-l", "-i", "-c", "claude"]
            ))
            await controller.waitForLaunchSettlement()

            XCTAssertEqual(launcher.requests.count, 1, "Must never auto-retry POST for \(expected)")
            XCTAssertEqual(service.openedPTYRequests.count, 0, "Must never silently fall back to plain shell for \(expected)")
            XCTAssertEqual(controller.createFailure, expected)
            XCTAssertFalse(controller.isRunning)
            XCTAssertFalse(controller.isAttached)
        }
    }

    // MARK: - Helpers

    static let localRoute = AirTTYRoute(
        kind: .local,
        engine: nil,
        via: nil,
        rttMs: 0,
        bypassTUN: false,
        interface: nil,
        peerService: nil,
        observedAt: Date(timeIntervalSince1970: 1_765_171_200)
    )

    func makeTempCheckpointStore() throws -> TerminalCheckpointStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-localpty-types-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: dir.path) {
                    try FileManager.default.removeItem(at: dir)
                }
            } catch {
                XCTFail("Failed to remove temp checkpoint dir: \(error)")
            }
        }
        return TerminalCheckpointStore(directory: dir)
    }

    @MainActor
    func makeIsolatedAppearanceStore() -> TerminalAppearanceStore {
        let defaults = AirTTYPreferences()
        addTeardownBlock {
        }
        return TerminalAppearanceStore(defaults: defaults)
    }
}
