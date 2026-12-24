import SSHMonShared
import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

extension AirTTYLocalPTYLaunchTypesTests {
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
        try await waitForAirTTYTerminalState("plain shell surfaces link error") {
            controller.linkError == expectedError
        }
        XCTAssertFalse(controller.canRetryAttachOnly)
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(launcher.requests.count, 0)

        controller.restart(request: plainReq)
        try await waitForAirTTYTerminalState("restarted plain shell attaches cleanly") { controller.isAttached }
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
            try await waitForAirTTYTerminalState("plain shell attaches") { controller.isAttached }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            let dropError = AirTTYConnError(code: .timedOut, message: "stream dropped")
            handle.interruptTransport(dropError)
            try await waitForAirTTYTerminalState("plain shell ends with error") {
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
            try await waitForAirTTYTerminalState("observer plain shell attaches") {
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
            try await waitForAirTTYTerminalState("plain shell attaches for unconfirmed close") { controller.isAttached }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.scriptExitCode(nil)
            let identity = try XCTUnwrap(controller.currentAttachmentIdentity)
            let eofOutcome = await controller.forget(.terminating(expecting: identity))
            guard case .terminationUnconfirmed(let failure?) = eofOutcome else {
                return XCTFail("Bare EOF after a host close must report the missing verdict, got \(eofOutcome)")
            }
            XCTAssertEqual(failure.code, .daemonUnavailable)
            XCTAssertEqual(failure.stage, .channel)
            XCTAssertFalse(failure.retryable)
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
            try await waitForAirTTYTerminalState("plain shell attaches for confirmed non-zero exit") { controller.isAttached }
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
            try await waitForAirTTYTerminalState("plain shell attaches for targetChanged check") { controller.isAttached }
            let staleIdentity = try XCTUnwrap(controller.currentAttachmentIdentity)
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.emitEvent(.shellReplaced(generation: staleIdentity.generation + 1))
            try await waitForAirTTYTerminalState("shell generation advances") {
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
        try await waitForAirTTYTerminalState("initial launch attaches") { controller.isAttached }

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
        try await waitForAirTTYTerminalState("restarted session attaches") { controller.isAttached }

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
        try await waitForAirTTYTerminalState("quota test attaches") { controller.isAttached }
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
}
