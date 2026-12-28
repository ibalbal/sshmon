import AppKit
import Foundation
import SSHMonShared
import SSHMonTestSupport
import SwiftUI
import Testing
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

@Suite("macOS Soul Copilot End-to-End Terminal & Workbench Integration")
@MainActor
struct MacCopilotIntegrationTests {
    func makeConnectedTwoHostFixture() async throws -> (
        model: AppModel,
        service: FakeConnectionService,
        sessionA: SSHTerminalSession,
        ptyA: FakePTYHandle,
        sessionB: SSHTerminalSession,
        ptyB: FakePTYHandle
    ) {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 4, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let serverA = ServerDefinition(name: "prod-mac-a", host: "198.51.100.10", username: "deploy")
        let serverB = ServerDefinition(name: "prod-mac-b", host: "198.51.100.11", username: "deploy")
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            initialServers: [serverA, serverB],
            connectionService: service
        )
        for srv in [serverA, serverB] {
            model.states[srv.id]?.snapshot = LinuxMetricsSnapshot(
                receivedAt: Date(),
                serverUptime: 100,
                sequence: 1,
                host: LinuxHostInfo(hostname: srv.name, operatingSystem: "macOS 15.4", kernel: "Darwin arm64", coreCount: 8),
                networks: [], disks: [], volumes: [], temperatures: [], processes: [], containers: [], modules: [:]
            )
        }

        let sessionA = try #require(model.terminalSession(for: serverA.id))
        sessionA.shellIntegrationAutoInject = false
        sessionA.start(focusOnConnect: false)
        let ptyA = try await connectFakeSession(sessionA, in: service, route: route)

        let sessionB = try #require(model.terminalSession(for: serverB.id))
        sessionB.shellIntegrationAutoInject = false
        sessionB.start(focusOnConnect: false)
        let ptyB = try await connectFakeSession(sessionB, in: service, route: route)

        return (model, service, sessionA, ptyA, sessionB, ptyB)
    }

    func connectFakeSession(
        _ pane: SSHTerminalSession,
        in service: FakeConnectionService,
        route: AirTTYRoute
    ) async throws -> FakePTYHandle {
        let pty: FakePTYHandle
        if let existing = service.openedPTYRequests.first(where: { $0.labels["paneId"] == pane.id.uuidString }),
           let handle = service.ptyHandles[existing.sessionID] {
            pty = handle
        } else {
            var matched: FakePTYHandle?
            while matched == nil {
                let candidate = try await nextAirTTYTestEvent(service.openedPTYHandles, "open PTY for \(pane.server.name)")
                if service.openedPTYRequests.contains(where: {
                    $0.sessionID == candidate.sessionID && $0.labels["paneId"] == pane.id.uuidString
                }) {
                    matched = candidate
                }
            }
            pty = try #require(matched)
        }
        await service.emitRouteUpdate(route, forSession: pty.sessionID)
        await service.emitStateUpdate(.connected, forSession: pty.sessionID)
        try await waitForAirTTYTerminalState("session connected and writable") {
            pane.status == .connected && pane.core?.state.canWrite == true && pane.writeTarget != nil
        }
        return pty
    }

    @Test("Live SwiftUI overlay observation evicts on password/TUI, retires old diagnosis on next command, and runs MAS deterministic completion + self-check")
    func liveSwiftUIOverlayEvictionAndMASDeterministicCompletion() async throws {
        let (model, _, session, pty, _, _) = try await makeConnectedTwoHostFixture()
        defer { Task { await model.shutdown() } }

        let fakeLLM = FakeAirTTYCopilotInferenceService { req in
            switch req.task {
            case .complete: return "git switch release/2.0"
            case .explain: return "原因：BSD sed 原地修改必须传入空备份后缀。\n修复：sed -i '' 's/old/new/g' cfg.txt"
            default: return AirTTYCopilotPacket.noneToken
            }
        }
        let coordinator = MacCopilotCoordinator(
            dataRoot: model.dataRoot, isDemo: false, sandboxPolicy: .directSubprocessAllowed, inferenceService: fakeLLM
        )
        model.workbenchApp.copilotCoordinator = coordinator
        let attachment = MacCopilotPaneAttachment.forRemote(session, hostState: model.states[session.server.id], tabID: session.tabID)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320), styleMask: [.borderless], backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: MacCopilotCanvasOverlaySlot(
            coordinator: coordinator, attachment: attachment, inputTick: 0, isSuppressedByBar: true, isDark: true
        ))
        window.contentView = hosting
        window.layoutIfNeeded()
        defer { window.close() }

        // 1. Trigger completion cue while Bar is suppressing pill visual (`isSuppressedByBar: true`), then emit `[sudo] password:`!
        pty.emitOutput("\u{1b}[2J\u{1b}[Hdeploy@prod-mac-a % git switch rel")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "git switch rel")
        coordinator.scheduleInputPerception(for: attachment)
        try await waitForAirTTYTerminalState("completion cue ready") {
            coordinator.activeCue(for: session.id) != nil
        }

        pty.emitOutput("\r\n[sudo] password for deploy: ")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "[sudo] password")
        hosting.rootView = MacCopilotCanvasOverlaySlot(
            coordinator: coordinator, attachment: attachment, inputTick: 0, isSuppressedByBar: false, isDark: true
        )
        window.layoutIfNeeded()
        try await waitForAirTTYTerminalState("SwiftUI observation chain evicts cue on password prompt") {
            coordinator.activeCue(for: session.id) == nil
        }

        // 2. OSC 133 failing command (`133;A` ... `133;B`) shows `.failedCommand`, and subsequent `exit 0` retires it!
        pty.emitOutput("\r\n\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}sed -i 's/old/new/g' cfg.txt\r\n\u{1b}]133;C\u{07}sed: 1: invalid command code\r\n\u{1b}]133;D;1\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("failedCommand card shown") {
            if case .failedCommand(_, _, _, let exp, let busy) = coordinator.activeCue(for: session.id) {
                return !busy && exp?.fixCommand != nil
            }
            return false
        }

        // R3 #7: Auto-submitted Command Palette diagnosis MUST ignore and clear any stale `barDraft`!
        let win = model.workbenchRouter.ensureWindow(focus: false)
        defer { win.window.close() }
        win.state.selectedNodeID = session.server.id
        win.state.selectedSessionID = session.tabID
        coordinator.barDraft = "stale unrelated draft from another host"
        model.toggleWorkbenchCopilotBar(mode: .explain, autoSubmit: true, in: win)
        #expect(coordinator.barDraft.isEmpty)
        try await waitForAirTTYTerminalState("live terminal failed block diagnosed instead of stale barDraft") {
            if case .explanation(let exp, _, _, _) = coordinator.barResult {
                return exp.fixCommand == "sed -i '' 's/old/new/g' cfg.txt"
            }
            return false
        }
        coordinator.clearBarOutput()

        pty.emitOutput("true\r\n\u{1b}]133;C\u{07}\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("next succeeded command retires old failedCommand card") {
            coordinator.activeCue(for: session.id) == nil
        }

        // 3. Real MAS sandbox coordinator delivers `<1ms` deterministic local completion AND passes model-free `runSelfCheck()`.
        let masCoordinator = MacCopilotCoordinator(
            dataRoot: AirTTYDataRoot.memory(), isDemo: false, sandboxPolicy: .appStoreSandboxRestricted
        )
        #expect(masCoordinator.inventory.availability == .masSandboxRestricted)
        await masCoordinator.runSelfCheck()
        #expect(masCoordinator.selfCheckReport?.passed == true)
        #expect(masCoordinator.selfCheckReport?.detail.contains("systemctl status nginx") == true)

        pty.emitOutput("\u{1b}[2J\u{1b}[Hdeploy@prod-mac-a % brew outd")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "brew outd")
        masCoordinator.scheduleInputPerception(for: attachment)
        try await waitForAirTTYTerminalState("MAS deterministic completion cue") {
            if case .completion(_, let full, let suffix, _) = masCoordinator.activeCue(for: session.id) {
                return full == "brew outdated" && suffix == "ated"
            }
            return false
        }
    }

    @Test("OSC 133 semantic empty-prompt proof, mixed-host split server ownership, forget_last count validation, and delivery revocation")
    func osc133PromptProofMixedHostSplitAndDeliveryRevocation() async throws {
        let (model, service, sessionA, ptyA, sessionB, ptyB) = try await makeConnectedTwoHostFixture()
        defer { Task { await model.shutdown() } }

        let fakeLLM = FakeAirTTYCopilotInferenceService { req in
            switch req.task {
            case .nl2cmd: return "lsof -nP -iTCP:8080 -sTCP:LISTEN"
            case .risk: return "<none>"
            default: return AirTTYCopilotPacket.noneToken
            }
        }
        let coordinator = MacCopilotCoordinator(
            dataRoot: model.dataRoot, isDemo: false, sandboxPolicy: .directSubprocessAllowed, inferenceService: fakeLLM
        )
        model.workbenchApp.copilotCoordinator = coordinator

        let attachA = MacCopilotPaneAttachment.forRemote(sessionA, hostState: model.states[sessionA.server.id], tabID: sessionA.tabID)
        let attachB = MacCopilotPaneAttachment.forRemote(sessionB, hostState: model.states[sessionB.server.id], tabID: sessionB.tabID)

        // 1. Master switch OFF blocks Bar toggle and Bar query.
        coordinator.updatePreferences { $0.isEnabled = false }
        let win = model.workbenchRouter.ensureWindow(focus: false)
        defer { win.window.close() }
        model.toggleWorkbenchCopilotBar(in: win)
        #expect(!win.state.copilotBarVisible)
        coordinator.submitBarQuery(attachment: attachA, model: model, ownerWindow: nil)
        #expect(coordinator.barErrorMessage?.contains("已关闭") == true)

        // Re-enable Copilot and emit authoritative OSC 133 `133;A ... 133;B` empty prompt on Host A.
        coordinator.updatePreferences { $0.isEnabled = true }
        ptyA.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        _ = try await waitForAirTTYTerminalOutput(sessionA, containing: "deploy@prod-mac-a %")
        let emptySnap = await sessionA.core!.activeScreenSnapshot()
        #expect(emptySnap.isProvenEmptyShellPrompt)

        // R4 #2 + R5 #2: Leave a historical `.running` block (`133;C` without `133;D`), advance PTY output generation,
        // and verify old generation is NOT proven empty AND does NOT veto a fresh generation's `133;A ... 133;B` empty prompt!
        ptyA.emitOutput("sleep 30\r\n\u{1b}]133;C\u{07}")
        try await waitForAirTTYTerminalState("historical running block") {
            sessionA.core!.state.semanticRevision > emptySnap.semanticRevision
        }
        sessionA.core!.driver.stateGuard.advanceSemanticOutputGeneration()
        let staleGenSnap = await sessionA.core!.activeScreenSnapshot()
        #expect(!staleGenSnap.hasRunningSemanticCommand)
        #expect(!staleGenSnap.hasSemanticCommandBoundary)
        #expect(!staleGenSnap.isProvenEmptyShellPrompt)

        ptyA.emitOutput("\r\n\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("fresh generation OSC 133 prompt after historical running block") {
            sessionA.core!.state.semanticRevision > staleGenSnap.semanticRevision
        }
        let restoredSnap = await sessionA.core!.activeScreenSnapshot()
        #expect(restoredSnap.isProvenEmptyShellPrompt)
        _ = ptyB

        // 2. Generate read-only command bound to Host A.
        coordinator.barMode = .commandAndAction
        coordinator.barDraft = "查看占用 8080 端口的进程"
        coordinator.submitBarQuery(attachment: attachA, model: model, ownerWindow: nil)
        try await waitForAirTTYTerminalState("nl2cmd bound to Host A") {
            if case .shellCommand(let cmd, let risk, let target, _) = coordinator.barResult {
                return cmd == "lsof -nP -iTCP:8080 -sTCP:LISTEN" && risk.allowsAutoExecution && target?.paneID == sessionA.id
            }
            return false
        }
        guard case .shellCommand(let cmd, let lowRisk, let targetA, _) = coordinator.barResult else {
            Issue.record("Expected shellCommand")
            return
        }

        // 3. R3 #4: Cross-server mixed-host split inside `sessionA.tabID`!
        // Root pane is Host A; companion pane `paneOnB` belongs to Host B (`sessionB.server`).
        // Splitting `paneOnB` via Copilot `session.split` MUST create the 3rd pane on Host B, NEVER root Host A!
        let paneOnB = try #require(sessionA.splitContainer.split(axis: .horizontal, from: sessionA.id, server: sessionB.server))
        paneOnB.shellIntegrationAutoInject = false
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 4, observedAt: .now)
        let ptyOnB = try await connectFakeSession(paneOnB, in: service, route: route)
        #expect(paneOnB.server.id == sessionB.server.id)

        let attachPaneOnB = MacCopilotPaneAttachment.forRemote(paneOnB, hostState: model.states[paneOnB.server.id], tabID: sessionA.tabID)
        let splitCall = AirTTYCopilotActionCall(action: "session.split", params: ["direction": .string("down")], confirm: false)

        // Cross-pane action generated on `targetA` refuses when active attachment is `attachB`.
        coordinator.executeActionCall(splitCall, boundTarget: targetA, activeAttachment: attachB, model: model, ownerWindow: nil)
        #expect(coordinator.barErrorMessage?.contains("跨窗格") == true)

        // Bound to `paneOnB` (Host B inside Tab A): new split pane MUST connect to Host B (`sessionB.server.id`)!
        let boundTargetOnB = MacCopilotBoundTarget(
            tabID: sessionA.tabID, paneID: paneOnB.id, sessionID: paneOnB.core!.instanceID,
            remoteServerID: paneOnB.server.id, writeTarget: attachPaneOnB.writeTarget(),
            hostScope: attachPaneOnB.hostScope, hostDisplayName: attachPaneOnB.hostDisplayName,
            workingDirectory: attachPaneOnB.workingDirectory, capturedFullPromptInput: "", capturedPromptProvenEmpty: false
        )
        let existingIDs = Set(sessionA.splitContainer.panes.map(\.id))
        coordinator.executeActionCall(splitCall, boundTarget: boundTargetOnB, activeAttachment: attachPaneOnB, model: model, ownerWindow: nil)
        let newPane = try #require(sessionA.splitContainer.panes.first(where: { !existingIDs.contains($0.id) }))
        #expect(newPane.server.id == sessionB.server.id)
        newPane.shellIntegrationAutoInject = false
        _ = try await connectFakeSession(newPane, in: service, route: route)
        sessionA.splitContainer.setBroadcastInputEnabled(true)

        // 4. R3 #6 + R5 cross-host delete guard: `memory.forget_last` rejects `count <= 0` AND blocks cross-host confirmation!
        coordinator.memoryStore.recordCompletedBlock(
            hostScope: attachA.hostScope, sessionID: sessionA.core!.instanceID,
            block: .init(blockID: 901, command: "ls -la", exitCode: 0, output: "")
        )
        coordinator.syncMemoryMetrics()
        #expect(coordinator.memoryEntryCount == 1)
        let zeroForget = AirTTYCopilotActionCall(action: "memory.forget_last", params: ["count": .int(0)], confirm: true)
        coordinator.executeActionCall(zeroForget, boundTarget: targetA, activeAttachment: attachA, model: model, ownerWindow: nil)
        #expect(coordinator.memoryEntryCount == 1)
        #expect(coordinator.barErrorMessage?.contains("正整数") == true)

        let validForget = AirTTYCopilotActionCall(action: "memory.forget_last", params: ["count": .int(1)], confirm: true)
        coordinator.executeActionCall(validForget, boundTarget: targetA, activeAttachment: attachB, model: model, ownerWindow: nil)
        #expect(coordinator.memoryEntryCount == 1)
        #expect(coordinator.barErrorMessage?.contains("跨窗格") == true)

        // 5. R3 #2: `user@host:~$ touch marker; echo % ` (both OSC 133 and non-OSC-133) + Ctrl+A MUST block Auto-Enter!
        let aBefore = ptyA.writtenData.count
        ptyA.emitOutput("touch marker; echo % ")
        _ = try await waitForAirTTYTerminalOutput(sessionA, containing: "touch marker; echo %")
        let spoofSnap = await sessionA.core!.activeScreenSnapshot()
        #expect(!spoofSnap.isProvenEmptyShellPrompt)
        #expect(spoofSnap.fullPromptCommandInput == "touch marker; echo % ")

        coordinator.barErrorMessage = nil
        coordinator.deliverBarCommand(cmd, risk: lowRisk, execute: true, boundTarget: targetA, activeAttachment: attachA, model: model)
        try await waitForAirTTYTerminalState("echo % spoof blocked") {
            coordinator.barErrorMessage?.contains("已有未提交内容") == true
        }
        #expect(ptyA.writtenData.count == aBefore)

        // Non-OSC-133 bare prompt (`ptyOnB` without `133;B`) ALSO refuses Auto-Enter (`isProvenEmptyShellPrompt == false`).
        ptyOnB.emitOutput("\u{1b}[2J\u{1b}[Huser@host:~$ ")
        _ = try await waitForAirTTYTerminalOutput(paneOnB, containing: "user@host:~$")
        let nonOscSnap = await paneOnB.core!.activeScreenSnapshot()
        #expect(!nonOscSnap.isProvenEmptyShellPrompt)

        // 6. R3 #9: Turning `preferences.isEnabled = false` synchronously cancels in-flight `deliverBarCommand` task!
        ptyA.emitOutput("\r\n\u{1b}]133;C\u{07}\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("fresh empty OSC 133 prompt") {
            coordinator.barErrorMessage != nil
        }
        let freshTargetA = MacCopilotBoundTarget(
            tabID: sessionA.tabID, paneID: sessionA.id, sessionID: sessionA.core!.instanceID,
            remoteServerID: sessionA.server.id, writeTarget: attachA.writeTarget(),
            hostScope: attachA.hostScope, hostDisplayName: attachA.hostDisplayName,
            workingDirectory: attachA.workingDirectory, capturedFullPromptInput: "", capturedPromptProvenEmpty: true
        )
        coordinator.deliverBarCommand(cmd, risk: lowRisk, execute: true, boundTarget: freshTargetA, activeAttachment: attachA, model: model)
        coordinator.updatePreferences { $0.isEnabled = false }
        try await Task.sleep(for: .milliseconds(50))
        #expect(ptyA.writtenData.count == aBefore)
    }

    @Test("Main Menu (⇧⌘L), Command Palette, and wired Action Schemas expose exact parameters")
    func menuBarCommandPaletteAndActionSchemaParity() async {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true, autoLaunchMeshDaemon: false)
        defer { Task { await model.shutdown() } }

        let delegate = ApplicationDelegate(keyWindowProvider: { nil })
        delegate.configureForTesting(model: model)

        let shellMenu = NSApp.mainMenu?.items.dropFirst().first?.submenu
        let copilotMenuItem = shellMenu?.items.first(where: { $0.action == #selector(ApplicationDelegate.toggleWorkbenchCopilotBar(_:)) })
        #expect(copilotMenuItem != nil)
        #expect(copilotMenuItem?.keyEquivalent == "l")
        #expect(copilotMenuItem?.keyEquivalentModifierMask == [.command, .shift])

        let palette = TerminalCommandPaletteController(snippetStore: TerminalSnippetStore(defaults: model.defaults))
        palette.context = .init(model: model)
        let ids = Set(palette.buildCatalogItems().map { $0.id })
        #expect(ids.contains("action.copilot.toggle"))
        #expect(ids.contains("action.copilot.explain"))
        #expect(ids.contains("action.copilot.translate"))
        #expect(ids.contains("action.copilot.summarize"))

        let headlessSchemas = model.copilotCoordinator.availableActionSchemas(boundTarget: nil, model: model)
        let headlessNames = Set(headlessSchemas.map(\.name))
        #expect(!headlessNames.contains("font.scale"))
        #expect(!headlessNames.contains("session.clear_scrollback"))
        #expect(!headlessNames.contains("sftp.open"))
        #expect(!headlessNames.contains("memory.forget_last"))
    }
}
