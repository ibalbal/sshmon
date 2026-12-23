import SSHMonShared
import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

extension AirTTYLocalPTYLaunchTypesTests {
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
        try await waitForAirTTYTerminalState("reconciled session attaches") { controller.isAttached }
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
}
