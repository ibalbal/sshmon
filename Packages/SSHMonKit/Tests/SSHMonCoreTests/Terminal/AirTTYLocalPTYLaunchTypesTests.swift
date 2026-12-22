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

        try await waitForCondition("plain local shell attaches") { controller.isAttached }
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

        try await waitForCondition("parameterized local PTY attaches") { controller.isAttached }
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
        try await waitForCondition("one-shot claim_control issued after first attach") {
            controller.isRequestingControl
        }
        // Host arbitrates controller role via real controlChanged event.
        handle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .controller,
            writeMode: "exclusive",
            controllerDeviceName: "This Mac",
            controlLease: "lease-1"
        )))
        try await waitForCondition("controller role reflected from real event") {
            controller.state?.controlRole == .controller && controller.state?.canWrite == true && !controller.isRequestingControl
        }
        // Losing control later to another device must NEVER auto-claim a second time.
        handle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .observer,
            writeMode: "exclusive",
            controllerDeviceName: "iPhone",
            controlLease: nil
        )))
        try await waitForCondition("loss of control stays observer without second auto-claim") {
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
        try await waitForCondition("cold restore attaches as observer") {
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

        try await waitForCondition("first attach fails") {
            if case .ended(_, let err) = controller.state?.link { return err != nil }
            return false
        }
        XCTAssertEqual(launcher.requests.count, 1)
        XCTAssertEqual(controller.createdPTYSessionID, ptyID)
        XCTAssertTrue(controller.canRetryAttachOnly)
        XCTAssertFalse(controller.isRunning)

        // Retry attach must reuse createdPTYSessionID and NEVER call createLocalPTY again.
        controller.retryAttach()
        try await waitForCondition("retry attach succeeds") { controller.isAttached }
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

    @MainActor
    func testReconcileIndeterminateFindsExistingPTYInTrustedListAndAttachesWithoutRePOST() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let sessionID = UUID()
        let ptyID = sessionID.uuidString
        let launcher = ScriptedLocalPTYLauncher(results: [
            .failure(.indeterminate(message: "socket dropped after POST write"))
        ])

        await service.fakePTYSessions.insert(
            AirTTYPTYSessionInfo(
                ptySessionID: ptyID,
                shellGeneration: 1,
                name: "This Mac",
                nameIsDefault: true,
                opener: .init(kind: .thisDevice, deviceName: "This Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil),
                route: Self.localRoute,
                serverID: nil,
                labels: nil,
                attachments: [],
                cols: 80,
                rows: 24,
                baseOffset: 0,
                currentOffset: 0,
                exited: false,
                exitCode: nil,
                createdAt: Date(),
                lastActivityAt: Date(),
                detachedAt: Date()
            )
        )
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
        XCTAssertEqual(controller.createFailure, .indeterminate(message: "socket dropped after POST write"))
        XCTAssertEqual(launcher.requests.count, 1)

        let reconciled = await controller.reconcileIndeterminateCreation()
        XCTAssertTrue(reconciled)
        try await waitForCondition("reconciled session attaches") { controller.isAttached }
        XCTAssertEqual(launcher.requests.count, 1, "Reconcile must attach via trusted list, never re-POST")
        XCTAssertEqual(controller.createdPTYSessionID, ptyID)
        await controller.detach()
    }

    @MainActor
    func testReconcileIndeterminateReportsExitedSessionWithoutPromptingRetry() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()

        for expectedExitCode in [Int32?(42), Int32?(nil)] {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let sessionID = UUID()
            let ptyID = sessionID.uuidString
            let launcher = ScriptedLocalPTYLauncher(results: [
                .failure(.indeterminate(message: "socket dropped after POST write"))
            ])
            await service.fakePTYSessions.insert(
                AirTTYPTYSessionInfo(
                    ptySessionID: ptyID,
                    shellGeneration: 1,
                    name: "This Mac",
                    nameIsDefault: true,
                    opener: .init(kind: .thisDevice, deviceName: "This Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil),
                    route: Self.localRoute,
                    serverID: nil,
                    labels: nil,
                    attachments: [],
                    cols: 80,
                    rows: 24,
                    baseOffset: 0,
                    currentOffset: 0,
                    exited: true,
                    exitCode: expectedExitCode,
                    createdAt: Date(),
                    lastActivityAt: Date(),
                    detachedAt: Date()
                )
            )
            let controller = AirTTYLocalPTYSessionController(
                id: sessionID,
                displayName: "sh",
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
                command: "/bin/sh",
                args: ["-c", "exit 42"]
            ))
            await controller.waitForLaunchSettlement()

            let reconciled = await controller.reconcileIndeterminateCreation()
            XCTAssertTrue(reconciled)
            XCTAssertNil(controller.createFailure, "Already-exited session must NOT be reported as missing/retryable")
            XCTAssertEqual(
                controller.reconciledExit,
                AirTTYLocalPTYReconciledExit(ptySessionID: ptyID, exitCode: expectedExitCode)
            )
            XCTAssertEqual(controller.exitCode, expectedExitCode)
            XCTAssertFalse(controller.canRetryAttachOnly)
            XCTAssertEqual(launcher.requests.count, 1)
            XCTAssertEqual(service.openedPTYRequests.count, 0)

            // Closing a tab whose session is already confirmed exited settles cleanly.
            let closeOutcome = await controller.closeUnattachedTab()
            XCTAssertEqual(closeOutcome, .forgotten)
        }
    }

    @MainActor
    func testForgetTerminatingWhileCreatingOrIndeterminateReturnsUnconfirmedAndKeepsTab() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()

        // 1. Closing while POST /v1/agent/local-pty is still in flight MUST NOT return .forgotten.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let sessionID = UUID()
            let gate = AsyncLaunchGate()
            let launcher = GatedLocalPTYLauncher(gate: gate, result: .failure(.indeterminate(message: "dropped")))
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
            await gate.waitUntilEntered()
            XCTAssertTrue(controller.isCreating)

            let outcome = await controller.closeUnattachedTab()
            XCTAssertEqual(outcome, .terminationUnconfirmed(error: nil))
            guard case .terminationUnconfirmed(let message) = controller.lastLifecycleNotice else {
                return XCTFail("Expected .terminationUnconfirmed notice, got \(String(describing: controller.lastLifecycleNotice))")
            }
            XCTAssertTrue(message.contains("后台会话列表"), message)

            await gate.release()
            await controller.waitForLaunchSettlement()
        }

        // 2. Closing while creation result is .indeterminate MUST NOT return .forgotten.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let sessionID = UUID()
            let launcher = ScriptedLocalPTYLauncher(results: [
                .failure(.indeterminate(message: "socket lost after write"))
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
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(
                sessionID: sessionID,
                cwd: "/tmp",
                command: "/bin/zsh",
                args: ["-l", "-i", "-c", "claude"]
            ))
            await controller.waitForLaunchSettlement()

            let outcome = await controller.closeUnattachedTab()
            XCTAssertEqual(outcome, .terminationUnconfirmed(error: nil))
            guard case .terminationUnconfirmed(let message) = controller.lastLifecycleNotice else {
                return XCTFail("Expected .terminationUnconfirmed notice, got \(String(describing: controller.lastLifecycleNotice))")
            }
            XCTAssertTrue(message.contains("后台会话列表"), message)

            // Clicking "检查后台会话" after an unconfirmed close must clear the stale lifecycle notice
            // AND keep `.indeterminate` when absent from ptySessions.list() (05C-B leftover #1),
            // blocking `restart(request:)` from creating a duplicate process.
            let found = await controller.reconcileIndeterminateCreation()
            XCTAssertFalse(found)
            XCTAssertNil(controller.lastLifecycleNotice, "Reconciling after unconfirmed close must clear stale lifecycle notice")
            guard case .indeterminate = controller.createFailure else {
                return XCTFail("Expected .indeterminate to remain when absent from list, got \(String(describing: controller.createFailure))")
            }
            controller.restart(request: AirTTYLocalPTYLaunchRequest(
                sessionID: sessionID,
                cwd: "/tmp",
                command: "/bin/zsh",
                args: ["-l", "-i", "-c", "claude"]
            ))
            await controller.waitForLaunchSettlement()
            XCTAssertEqual(launcher.requests.count, 1, "Restart MUST be blocked while creation remains .indeterminate")

            // Only explicit abandon exits `.indeterminate` and unlocks closing or starting fresh.
            controller.abandonIndeterminateCreation()
            XCTAssertNil(controller.createFailure)
            XCTAssertTrue(controller.isCreationAbandoned)
            let abandonedClose = await controller.closeUnattachedTab()
            XCTAssertEqual(abandonedClose, .forgotten)
        }
    }

    @MainActor
    func testPlainShellOpenFailureExposesLinkErrorAndAllowsRetryWithoutManagedPOST() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let expectedError = AirTTYConnError(
            code: .internal,
            message: "local PTY open failed",
            retryable: false,
            stage: .channel
        )
        service.enqueueError(expectedError, for: .openPTY)
        let launcher = ScriptedLocalPTYLauncher(results: [])

        let controller = AirTTYLocalPTYSessionController(
            id: UUID(),
            displayName: "zsh",
            appearanceStore: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service,
            launcher: launcher,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        let plainReq = AirTTYLocalPTYLaunchRequest(sessionID: controller.id)
        controller.start(request: plainReq)
        try await waitForCondition("plain shell surfaces link error") {
            controller.linkError == expectedError
        }
        XCTAssertFalse(controller.canRetryAttachOnly)
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(launcher.requests.count, 0)

        controller.restart(request: plainReq)
        try await waitForCondition("restarted plain shell attaches cleanly") { controller.isAttached }
        XCTAssertNil(controller.linkError)
        XCTAssertEqual(launcher.requests.count, 0)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        await controller.detach()
    }

    @MainActor
    func testPlainShellUnconfirmedExitDoesNotReturnForgottenWithoutCheckpointing() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()

        // 1. Plain shell already ended with transport error (no host exitCode) -> .terminationUnconfirmed.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let controller = AirTTYLocalPTYSessionController(
                id: UUID(),
                displayName: "zsh",
                appearanceStore: appearance,
                checkpoints: store,
                checkpointing: nil,
                hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: service,
                launcher: ScriptedLocalPTYLauncher(results: []),
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: controller.id))
            try await waitForCondition("plain shell attaches") { controller.isAttached }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            let dropError = AirTTYConnError(code: .timedOut, message: "stream dropped")
            handle.interruptTransport(dropError)
            try await waitForCondition("plain shell ends with error") {
                if case .ended(nil, let err) = controller.state?.link { return err != nil }
                return false
            }
            let outcome = await controller.closeUnattachedTab()
            XCTAssertEqual(outcome, .terminationUnconfirmed(error: dropError))
        }

        // 2. Active close denied by host -> .denied; unconfirmed EOF -> .terminationUnconfirmed; confirmed exit -> .forgotten.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: "plain-deny-pty",
                    resumed: false,
                    replayFrom: 0,
                    replayUntil: 0,
                    shellGeneration: 1,
                    control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPhone", controlLease: nil),
                    accessScope: .owner
                )
            ])
            let controller = AirTTYLocalPTYSessionController(
                id: UUID(),
                displayName: "zsh",
                appearanceStore: appearance,
                checkpoints: store,
                checkpointing: nil,
                hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: service,
                launcher: ScriptedLocalPTYLauncher(results: []),
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: controller.id))
            try await waitForCondition("observer plain shell attaches") {
                controller.isAttached && controller.state?.controlRole == .observer
            }
            let identity = try XCTUnwrap(controller.currentAttachmentIdentity)
            let deniedOutcome = await controller.forget(.terminating(expecting: identity))
            guard case .denied = deniedOutcome else {
                return XCTFail("Expected .denied when observer closes, got \(deniedOutcome)")
            }
            await controller.detach()
        }

        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let controller = AirTTYLocalPTYSessionController(
                id: UUID(),
                displayName: "zsh",
                appearanceStore: appearance,
                checkpoints: store,
                checkpointing: nil,
                hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: service,
                launcher: ScriptedLocalPTYLauncher(results: []),
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: controller.id))
            try await waitForCondition("plain shell attaches for unconfirmed close") { controller.isAttached }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.scriptExitCode(nil)
            let identity = try XCTUnwrap(controller.currentAttachmentIdentity)
            let eofOutcome = await controller.forget(.terminating(expecting: identity))
            XCTAssertEqual(eofOutcome, .terminationUnconfirmed(error: nil))
        }

        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let controller = AirTTYLocalPTYSessionController(
                id: UUID(),
                displayName: "zsh",
                appearanceStore: appearance,
                checkpoints: store,
                checkpointing: nil,
                hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: service,
                launcher: ScriptedLocalPTYLauncher(results: []),
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: controller.id))
            try await waitForCondition("plain shell attaches for confirmed non-zero exit") { controller.isAttached }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.scriptExitCode(130)
            let identity = try XCTUnwrap(controller.currentAttachmentIdentity)
            let okOutcome = await controller.forget(.terminating(expecting: identity))
            XCTAssertEqual(okOutcome, .forgotten)
        }

        // 3. Stale attachment identity after shell replacement returns .targetChanged and leaves replacement alive.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let controller = AirTTYLocalPTYSessionController(
                id: UUID(),
                displayName: "zsh",
                appearanceStore: appearance,
                checkpoints: store,
                checkpointing: nil,
                hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: service,
                launcher: ScriptedLocalPTYLauncher(results: []),
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: controller.id))
            try await waitForCondition("plain shell attaches for targetChanged check") { controller.isAttached }
            let staleIdentity = try XCTUnwrap(controller.currentAttachmentIdentity)
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.emitEvent(.shellReplaced(generation: staleIdentity.generation + 1))
            try await waitForCondition("shell generation advances") {
                controller.currentAttachmentIdentity?.generation == staleIdentity.generation + 1
            }
            let staleOutcome = await controller.forget(.terminating(expecting: staleIdentity))
            XCTAssertEqual(staleOutcome, .targetChanged)
            XCTAssertEqual(controller.lastLifecycleNotice, .targetChanged)
            XCTAssertTrue(controller.isAttached, "Replacement shell must remain alive after .targetChanged")
            await controller.detach()
        }
    }

    @MainActor
    func testRestartEvictsExitedEntryOnlyAndPreservesSessionID() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let sessionID = UUID()
        let ptyID = sessionID.uuidString
        let launcher = ScriptedLocalPTYLauncher(results: [
            .success(AirTTYLocalPTYLaunchResult(ptySessionID: ptyID)),
            .success(AirTTYLocalPTYLaunchResult(ptySessionID: ptyID))
        ])
        service.scriptPTYMetadata([
            .init(
                ptySessionID: ptyID,
                resumed: true,
                replayFrom: 0,
                replayUntil: 0,
                shellGeneration: 1,
                control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive"),
                accessScope: .owner
            ),
            .init(
                ptySessionID: ptyID,
                resumed: true,
                replayFrom: 0,
                replayUntil: 0,
                shellGeneration: 1,
                control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive"),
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
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        let req = AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID,
            cwd: "/tmp",
            command: "/bin/zsh",
            args: ["-l", "-i", "-c", "claude"],
            env: ["AIRTTY_WORKSPACE_ROOT": "/tmp"],
            injectHookEnv: true
        )
        controller.start(request: req)
        await controller.waitForLaunchSettlement()
        try await waitForCondition("initial launch attaches") { controller.isAttached }

        // Simulate natural exit leaving an exited entry in netd's 5-minute TTL table.
        await service.fakePTYSessions.insert(
            AirTTYPTYSessionInfo(
                ptySessionID: ptyID,
                shellGeneration: 1,
                name: "This Mac",
                nameIsDefault: true,
                opener: .init(kind: .thisDevice, deviceName: "This Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil),
                route: Self.localRoute,
                serverID: nil,
                labels: nil,
                attachments: [],
                cols: 80,
                rows: 24,
                baseOffset: 0,
                currentOffset: 0,
                exited: true,
                exitCode: 0,
                createdAt: Date(),
                lastActivityAt: Date(),
                detachedAt: Date()
            )
        )

        controller.restart(request: req)
        await controller.waitForLaunchSettlement()
        try await waitForCondition("restarted session attaches") { controller.isAttached }

        XCTAssertEqual(launcher.requests.count, 2)
        XCTAssertEqual(launcher.requests[0].sessionID, sessionID)
        XCTAssertEqual(launcher.requests[1].sessionID, sessionID, "Restart MUST preserve exact pane/hook UUID")
        XCTAssertEqual(launcher.requests[1].env["AIRTTY_WORKSPACE_ROOT"], "/tmp")
        await controller.detach()
    }

    @MainActor
    func testCoreQuotaHintEmitsOnOutputChunkForLiveOutputOnly() async throws {
        let store = try makeTempCheckpointStore()
        let appearance = makeIsolatedAppearanceStore()
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let replayBytes = Data("You've hit your limit · resets 4pm\r\n".utf8)
        service.scriptPTYMetadata([
            .init(
                ptySessionID: "quota-pty",
                resumed: true,
                replayFrom: 0,
                replayUntil: UInt64(replayBytes.count),
                shellGeneration: 1,
                control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive"),
                accessScope: .owner
            )
        ])

        let controller = AirTTYLocalPTYSessionController(
            id: UUID(),
            displayName: "claude",
            appearanceStore: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service,
            launcher: ScriptedLocalPTYLauncher(results: []),
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        let (chunkStream, chunkContinuation) = AsyncStream<String>.makeStream()
        let recordedChunks = OSAllocatedUnfairLock(initialState: [String]())
        controller.onOutputChunk = { chunk in
            recordedChunks.withLock { $0.append(chunk) }
            chunkContinuation.yield(chunk)
        }

        controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: controller.id))
        try await waitForCondition("quota test attaches") { controller.isAttached }
        let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])

        // Replay output must NOT fire onOutputChunk.
        handle.emitOutput(replayBytes)
        await controller.core?.waitUntilParserIdle()
        XCTAssertTrue(recordedChunks.withLock { $0.isEmpty }, "Replay quota text must not fire onOutputChunk")

        // Live multi-line /usage output MUST trigger Core quotaHint -> onOutputChunk with full parseable context.
        handle.emitOutput("\u{1b}[2J\u{1b}[HCurrent session\r\n62% left\r\nResets in 2h 14m\r\n")
        let matchedChunk: String = try await withAirTTYTestDeadline("live quota hint triggers onOutputChunk", timeout: .seconds(5)) {
            for await chunk in chunkStream {
                if chunk.contains("62% left") { return chunk }
            }
            return ""
        }
        chunkContinuation.finish()
        let parsed = AgentQuotaTextParser.parse(agentKind: .claude, text: matchedChunk)
        XCTAssertEqual(parsed?.fiveHour?.remainingPercent, 62)
        await controller.detach()
    }

    // MARK: - Helpers

    private static let localRoute = AirTTYRoute(
        kind: .local,
        engine: nil,
        via: nil,
        rttMs: 0,
        bypassTUN: false,
        interface: nil,
        peerService: nil,
        observedAt: Date(timeIntervalSince1970: 1_765_171_200)
    )

    private func makeTempCheckpointStore() throws -> TerminalCheckpointStore {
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
    private func makeIsolatedAppearanceStore() -> TerminalAppearanceStore {
        let suite = "com.airtty.tests.localpty.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return TerminalAppearanceStore(defaults: defaults)
    }

    @MainActor
    private func waitForCondition(
        _ label: String,
        timeout: Duration = .seconds(5),
        _ predicate: @escaping @MainActor () -> Bool
    ) async throws {
        try await withAirTTYTestDeadline(label, timeout: timeout) { @MainActor in
            while !predicate() {
                try Task.checkCancellation()
                let resumed = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
                let settled = OSAllocatedUnfairLock(initialState: false)
                let wake: @Sendable () -> Void = {
                    let cont: CheckedContinuation<Void, Never>? = resumed.withLock { slot in
                        settled.withLock { $0 = true }
                        let pending = slot
                        slot = nil
                        return pending
                    }
                    cont?.resume()
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let shouldResumeNow = resumed.withLock { slot -> Bool in
                            if settled.withLock({ $0 }) { return true }
                            slot = continuation
                            return false
                        }
                        if shouldResumeNow {
                            continuation.resume()
                            return
                        }
                        withObservationTracking {
                            if predicate() { wake() }
                        } onChange: {
                            Task { @MainActor in wake() }
                        }
                    }
                } onCancel: {
                    wake()
                }
            }
        }
    }
}

private final class ScriptedLocalPTYLauncher: AirTTYLocalPTYLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>]
    private var recorded: [AirTTYLocalPTYLaunchRequest] = []

    init(results: [Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>]) {
        self.queued = results
    }

    var requests: [AirTTYLocalPTYLaunchRequest] { lock.withLock { recorded } }

    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        let next: Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError> = lock.withLock {
            recorded.append(request)
            if !queued.isEmpty { return queued.removeFirst() }
            return .failure(.daemonUnavailable(message: "no scripted result"))
        }
        return try next.get()
    }
}

private actor AsyncLaunchGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiters = enterWaiters
        enterWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enterWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private final class GatedLocalPTYLauncher: AirTTYLocalPTYLaunching, @unchecked Sendable {
    private let gate: AsyncLaunchGate
    private let result: Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>

    init(gate: AsyncLaunchGate, result: Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>) {
        self.gate = gate
        self.result = result
    }

    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        _ = request
        await gate.enterAndWait()
        return try result.get()
    }
}
