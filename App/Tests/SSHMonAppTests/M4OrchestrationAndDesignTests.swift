import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class M4OrchestrationAndDesignTests: XCTestCase {
    private static let fixedNowMs: Int64 = 1_765_000_000_000

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "com.sshmon.tests.m4orch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    // MARK: - N4 Entry Placement Persistence

    @MainActor
    func testEntryPlacementDefaultsToSidebarBottomCollapsedAndPersistsToggle() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrchestrationWorkbenchStore(
            backend: .demo(nowProvider: { Self.fixedNowMs }),
            defaults: defaults,
            nowMs: { Self.fixedNowMs }
        ).makePanel()
        XCTAssertEqual(store.entryPlacement, .sidebarBottomCollapsed)
        XCTAssertFalse(store.sidebarSectionExpanded, "N4 requires collapsed sidebar section by default")
        XCTAssertFalse(store.topbarPopoverPresented)

        store.toggleEntryPlacement()
        XCTAssertEqual(store.entryPlacement, .topbarPopover)
        XCTAssertEqual(
            defaults.string(forKey: OrchestrationPanelState.entryPlacementDefaultsKey),
            OrchestrationEntryPlacement.topbarPopover.rawValue
        )

        let reloaded = OrchestrationWorkbenchStore(
            backend: .demo(nowProvider: { Self.fixedNowMs }),
            defaults: defaults,
            nowMs: { Self.fixedNowMs }
        ).makePanel()
        XCTAssertEqual(reloaded.entryPlacement, .topbarPopover)

        reloaded.topbarPopoverPresented = true
        reloaded.toggleEntryPlacement()
        XCTAssertEqual(reloaded.entryPlacement, .sidebarBottomCollapsed)
        XCTAssertFalse(reloaded.topbarPopoverPresented, "Switching back to sidebar closes any open topbar popover")
    }

    // MARK: - 5-Node Cross-Machine DAG Layout & Worktree Lineage

    @MainActor
    func testFiveNodeCrossMachineDAGLayoutAndLineageOrdering() throws {
        let store = OrchestrationWorkbenchStore(
            backend: .demo(nowProvider: { Self.fixedNowMs }),
            defaults: nil,
            nowMs: { Self.fixedNowMs }
        ).makePanel()
        let run = try XCTUnwrap(store.selectedRun)
        XCTAssertEqual(run.nodes.count, 5)

        let layout = try store.currentLayout.get()
        XCTAssertEqual(layout.waves.count, 4, "plan -> (build-go, gpu-bench) -> staging-migrate -> accept")
        XCTAssertEqual(layout.waves[0], ["n-plan"])
        XCTAssertEqual(Set(layout.waves[1]), ["n-build-go", "n-gpu-bench"])
        XCTAssertEqual(layout.waves[2], ["n-staging-migrate"])
        XCTAssertEqual(layout.waves[3], ["n-accept"])
        XCTAssertEqual(layout.edges.count, 5)
        XCTAssertGreaterThan(layout.contentSize.width, 0)
        XCTAssertGreaterThan(layout.contentSize.height, 0)

        let lineage = store.orderedLineage(for: run)
        XCTAssertEqual(lineage.count, 4)
        XCTAssertEqual(lineage.first?.workspaceId, "ws-root")
        let parentIndex = try XCTUnwrap(lineage.firstIndex { $0.workspaceId == "ws-child-go" })
        let childIndex = try XCTUnwrap(lineage.firstIndex { $0.workspaceId == "ws-child-stage" })
        XCTAssertLessThan(parentIndex, childIndex, "Parent worktree must precede child in lineage tree")
    }

    // MARK: - DecisionGate Signing, Double-Submit, Expiry, 409 & 410 Handling

    @MainActor
    func testDecisionGateSigningApprovalAndValidationErrors() async throws {
        final class Box: @unchecked Sendable {
            var signedPayload: String?
            var resolvedRequest: M4ResolveDecisionGateRequest?
        }
        let box = Box()
        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        backend.signPayload = { data in
            box.signedPayload = String(decoding: data, as: UTF8.self)
            return ("mac-test-device", "sig_base64url_ok")
        }
        backend.resolveDecisionGate = { req in
            box.resolvedRequest = req
            return DecisionGateRecord(
                id: req.gateId, runId: "run-m4-release", nodeId: "n-staging-migrate",
                question: "proceed?", nonce: "nonce-demo-m4-7a91c2",
                status: req.allow ? .approved : .rejected,
                selectedOption: req.selectedOption, reason: req.reason,
                createdAtUnixMs: Self.fixedNowMs - 10_000,
                expiresAtUnixMs: Self.fixedNowMs + 60_000,
                decidedAtUnixMs: req.decidedAtUnixMs,
                actorDeviceId: req.actorDeviceId,
                decisionSignature: req.decisionSignature
            )
        }

        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        let gate = try XCTUnwrap(store.pendingGates.first)

        // Control character / newline framing injection is caught cleanly via throwing canonicalSigningPayload.
        let badOk = await store.resolveGate(gate, allow: true, selectedOption: "opt\ninjected")
        XCTAssertFalse(badOk)
        XCTAssertNotNil(store.lastError)
        XCTAssertNil(box.resolvedRequest)

        // Valid approval signs canonical "airtty-gate-v1:\n..." format and transitions gate/node state.
        let ok = await store.resolveGate(gate, allow: true, selectedOption: "并发建索引 (推荐)", reason: "staging safe")
        XCTAssertTrue(ok)
        let expectedPayload = try gate.canonicalSigningPayload(
            allow: true, selectedOption: "并发建索引 (推荐)", timestampUnixMs: Self.fixedNowMs
        )
        XCTAssertEqual(box.signedPayload, expectedPayload)
        XCTAssertEqual(box.resolvedRequest?.decisionSignature, "sig_base64url_ok")
        XCTAssertTrue(store.pendingGates.isEmpty)
        XCTAssertEqual(store.selectedRun?.nodes.first(where: { $0.id == "n-staging-migrate" })?.status, .running)
    }

    @MainActor
    func testDecisionGateRejects409Conflict410GoneAndLocalExpiryAndDoubleSubmit() async throws {
        var backend409 = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend409.isMASBuild = false
        backend409.resolveDecisionGate = { _ in
            throw MeshIPCError.apiError(statusCode: 409, message: "already decided")
        }
        let store409 = OrchestrationWorkbenchStore(backend: backend409, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        let gate409 = try XCTUnwrap(store409.pendingGates.first)
        let ok409 = await store409.resolveGate(gate409, allow: true, selectedOption: "并发建索引 (推荐)")
        XCTAssertFalse(ok409)
        XCTAssertTrue(store409.lastError?.contains("409") == true)
        XCTAssertNotEqual(store409.selectedRun?.gates.first?.status, .approved, "409 must not fabricate .approved")

        var backend410 = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend410.isMASBuild = false
        backend410.resolveDecisionGate = { _ in
            throw MeshIPCError.apiError(statusCode: 410, message: "expired")
        }
        let store410 = OrchestrationWorkbenchStore(backend: backend410, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        let gate410 = try XCTUnwrap(store410.pendingGates.first)
        let ok410 = await store410.resolveGate(gate410, allow: true, selectedOption: "并发建索引 (推荐)")
        XCTAssertFalse(ok410)
        XCTAssertTrue(store410.lastError?.contains("410") == true)
        XCTAssertEqual(store410.selectedRun?.gates.first?.status, .expired)

        // Double-submit guard rejects re-entrant submission for an in-flight gate ID.
        var backendClean = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backendClean.isMASBuild = false
        let storeDup = OrchestrationWorkbenchStore(backend: backendClean, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        let gateDup = try XCTUnwrap(storeDup.pendingGates.first)
        storeDup.data.resolvingGateIDs.insert(gateDup.id)
        let dupResult = await storeDup.resolveGate(gateDup, allow: true)
        XCTAssertFalse(dupResult)
        storeDup.data.resolvingGateIDs.remove(gateDup.id)

        // Local expiry gate fails before hitting network.
        let expiredGate = DecisionGateRecord(
            id: "g-expired", runId: "r1", question: "q", nonce: "n-1",
            status: .pending, createdAtUnixMs: Self.fixedNowMs - 2_000,
            expiresAtUnixMs: Self.fixedNowMs - 1
        )
        let expiredOk = await storeDup.resolveGate(expiredGate, allow: true)
        XCTAssertFalse(expiredOk)
        XCTAssertTrue(storeDup.lastError?.contains("410") == true)
    }

    // MARK: - NodeDispatchScore Ranking, --gpu Toggle & 30s Pressure Banner

    @MainActor
    func testNodeDispatchScoreRankingWithGpuToggleAndPressureWarning() async throws {
        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()

        // Default weights rank eligible nodes by CPU/RAM/Disk/GPU/RTT; low-disk archive node rejected.
        let lowDisk = try XCTUnwrap(store.rankedScores.first { $0.nodeId == "archive-edge-04" })
        XCTAssertFalse(lowDisk.eligible)
        XCTAssertTrue(lowDisk.rejectReasons.contains("low_disk"))

        // 30s sustained pressure warning surfaced on staging-arm-03 (45s, 3 active worktrees -> sleep_idle_worktree).
        let pressure = try XCTUnwrap(store.activePressureWarnings.first { $0.node.nodeId == "staging-arm-03" })
        XCTAssertEqual(pressure.warning.recommendedAction, NodePressureWarning.actionSleepIdleWorktree)

        // Toggling --gpu promotes gpu-box-01 to #1 and rejects CPU-only build-linux-02 with gpu_required.
        await store.setRequireGpu(true)
        XCTAssertEqual(store.rankedScores.first?.nodeId, "gpu-box-01")
        XCTAssertEqual(store.rankedScores.first?.eligible, true)
        let cpuOnly = try XCTUnwrap(store.rankedScores.first { $0.nodeId == "build-linux-02" })
        XCTAssertFalse(cpuOnly.eligible)
        XCTAssertTrue(cpuOnly.rejectReasons.contains("gpu_required"))

        // Dismissing pressure warning removes banner without mutating score input.
        store.dismissPressureWarning(for: "staging-arm-03")
        XCTAssertFalse(store.activePressureWarnings.contains { $0.node.nodeId == "staging-arm-03" })
    }

    // MARK: - Hot Handoff Triggers & Safe Allowlist Env Hints

    @MainActor
    func testHandoffSuggestionBatteryAndLongTaskAndEnvHintFiltering() async throws {
        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()

        // Plugged in at 15% and < 30m -> no suggestion.
        store.batteryPercent = 15
        store.onACPower = true
        store.activeRunMinutes = 12
        XCTAssertNil(store.handoffSuggestion)

        // Unplugged at 15% -> lowBattery Tier 3 recommendation.
        store.onACPower = false
        let lowBatt = try XCTUnwrap(store.handoffSuggestion)
        XCTAssertEqual(lowBatt.reason, .lowBattery)
        XCTAssertTrue(["build-linux-02", "gpu-box-01"].contains(lowBatt.recommendedNodeId))

        // On AC power but >= 30m active run -> longRunningTask recommendation.
        store.onACPower = true
        store.batteryPercent = 85
        store.activeRunMinutes = 35
        XCTAssertEqual(store.handoffSuggestion?.reason, .longRunningTask)

        // Env hint allowlist strips secrets and KEY=VALUE assignments.
        let pkg = await store.prepareHandoff(
            repoRoot: "/tmp/demo-repo",
            targetNodeId: "gpu-box-01",
            envHintKeys: ["NODE_ENV", "OPENAI_API_KEY", "GOFLAGS=evil", "AWS_SECRET_ACCESS_KEY", "TZ"]
        )
        XCTAssertEqual(pkg?.envHints, ["NODE_ENV", "TZ"])
    }

    // MARK: - AIOps Dual-Gate, Read-Only Validator & Fix Ed25519 Approval Gate

    @MainActor
    func testAIOpsDualGateBlocksPolicyOffAndUnsafeCommands() async {
        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()

        // Default allowReadOnlyTriageAgent is false (fail-closed 403).
        XCTAssertFalse(store.allowReadOnlyTriageAgent)
        let denied = await store.triggerManualTriage(bot: nil, nodeId: "staging-arm-03", commands: ["df -h"])
        XCTAssertNil(denied)
        XCTAssertTrue(store.lastError?.contains("403") == true)

        // Enable policy; every unsafe / secret-leaking / chaining command is still rejected locally!
        store.allowReadOnlyTriageAgent = true
        for forbidden in ["ps ef", "rm -rf /", "systemctl restart nginx", "free -h && id", "df -h | cat"] {
            let card = await store.triggerManualTriage(bot: nil, nodeId: "staging-arm-03", commands: [forbidden])
            XCTAssertNil(card, "Must reject forbidden command: \(forbidden)")
            XCTAssertNotNil(store.lastError)
        }

        // Clean read-only commands pass and produce a structured diagnostic card.
        let allowed = await store.triggerManualTriage(
            bot: store.bots.first,
            nodeId: "staging-arm-03",
            commands: ["ps aux", "df -h", "journalctl -n 50 --no-pager"]
        )
        XCTAssertNotNil(allowed)
        XCTAssertTrue(store.bots.allSatisfy { !$0.autoTriggerEnabled }, "All default bots keep auto-trigger OFF")
    }

    @MainActor
    func testAIOpsFixCommandAlwaysRequiresEd25519AndNeverAutoExecutes() async throws {
        let (core, _, _, _, tempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }
        let target = try XCTUnwrap(core.writeTarget)
        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        var pastedCommands: [String] = []
        store.captureActiveWriteTarget = { target }
        store.onPasteFixToBoundTarget = { cmd, boundTarget in
            XCTAssertEqual(boundTarget, target)
            pastedCommands.append(cmd)
            return .written(bytes: cmd.utf8.count)
        }

        let card = try XCTUnwrap(store.diagnosticCards.first)
        let fix = try XCTUnwrap(card.suggestedFixCommands.first)
        XCTAssertTrue(fix.requiresEd25519Approval)
        XCTAssertFalse(fix.executed)

        // Requesting approval MUST stage pendingFixApproval and NEVER paste/execute immediately.
        store.requestFixCommandApproval(card: card, suggestion: fix)
        XCTAssertNotNil(store.pendingFixApproval)
        XCTAssertTrue(pastedCommands.isEmpty)
        XCTAssertEqual(store.pastedFixCommandsCount, 0)

        // Confirming performs Ed25519 signature and invokes safe paste callback (zero newline auto-exec).
        let confirmed = await store.confirmAndPastePendingFix()
        XCTAssertTrue(confirmed)
        XCTAssertNil(store.pendingFixApproval)
        XCTAssertEqual(pastedCommands, [fix.command])
        XCTAssertEqual(store.pastedFixCommandsCount, 1)
    }

    // MARK: - MAS Sandbox Compliance (#if SSHMON_MAS)

    @MainActor
    func testMASSandboxBackendFailsClosedSafely() async {
        let store = OrchestrationWorkbenchStore(
            backend: .masSandbox(),
            defaults: nil,
            nowMs: { Self.fixedNowMs }
        ).makePanel()
        XCTAssertTrue(store.isMASBuild)
        store.allowReadOnlyTriageAgent = true
        store.batteryPercent = 10
        store.onACPower = false
        XCTAssertNil(store.handoffSuggestion, "MAS sandbox must suppress local daemon handoff banner")

        let triage = await store.triggerManualTriage(bot: nil, nodeId: "staging-arm-03", commands: ["df -h"])
        XCTAssertNil(triage)
        XCTAssertTrue(store.lastError?.contains("沙盒") == true)

        let pkg = await store.prepareHandoff(repoRoot: "/tmp/repo", targetNodeId: "gpu-box-01")
        XCTAssertNil(pkg)
        XCTAssertTrue(store.lastError?.contains("沙盒") == true)

        #if SSHMON_MAS
        XCTAssertTrue(OrchestrationBackend.defaultIsMASBuild)
        #else
        XCTAssertFalse(OrchestrationBackend.defaultIsMASBuild)
        #endif
        // Live identity.json loader rejects missing dir fail-closed (401).
        XCTAssertThrowsError(try OrchestrationBackend.loadRegisteredEd25519Identity(stateDirectory: nil))
    }

    // MARK: - Design Tokens, Concentric Radius, Reduce Motion & WCAG Contrast

    func testConcentricRadiusAndReduceMotionTokens() {
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 14, padding: 6), 8)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 16, padding: 8), 8)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 12, padding: 6), 6)
        XCTAssertEqual(WorkbenchMotion.concentricRadius(outer: 10, padding: 8, minimum: 4), 4)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: .nan, padding: 6), 0)

        let reduced = AirTTYSpringToken.snappy.resolved(reduceMotion: true)
        XCTAssertTrue(reduced.isReducedMotion)
        XCTAssertEqual(reduced.response, 0)
        XCTAssertNil(WorkbenchMotion.optionalAnimation(.smooth, reduceMotion: true))
        XCTAssertNotNil(WorkbenchMotion.optionalAnimation(.smooth, reduceMotion: false))
        XCTAssertEqual(
            WorkbenchMotion.animation(.snappy, reduceMotion: true),
            Animation.easeInOut(duration: AirTTYSpringToken.reducedMotionFade.duration)
        )
    }

    @MainActor
    func testWCAGContrastFixesForTertiaryTextMintAndCoral() {
        let dark = NSAppearance(named: .darkAqua)!
        let light = NSAppearance(named: .aqua)!

        XCTAssertGreaterThanOrEqual(
            contrastRatio(SettingsPalette.tertiaryText, over: SettingsPalette.sidebar, in: dark), 4.5
        )
        XCTAssertGreaterThanOrEqual(
            contrastRatio(SettingsPalette.tertiaryText, over: SettingsPalette.sidebar, in: light), 4.5
        )
        XCTAssertGreaterThanOrEqual(
            contrastRatio(SettingsPalette.onAccent, over: MonitorColor.mint, in: dark), 10.0
        )
        XCTAssertGreaterThanOrEqual(
            contrastRatio(SettingsPalette.onAccent, over: MonitorColor.mint, in: light), 4.5
        )
        XCTAssertGreaterThanOrEqual(
            contrastRatio(SettingsPalette.onCoral, over: MonitorColor.coral, in: dark), 5.6
        )
        XCTAssertGreaterThanOrEqual(
            contrastRatio(SettingsPalette.onCoral, over: MonitorColor.coral, in: light), 5.0
        )
    }

    private func contrastRatio(_ fg: Color, over bg: Color, in appearance: NSAppearance) -> Double {
        let l1 = relativeLuminance(fg, in: appearance)
        let l2 = relativeLuminance(bg, in: appearance)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func relativeLuminance(_ color: Color, in appearance: NSAppearance) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        appearance.performAsCurrentDrawingAppearance {
            let resolved = NSColor(color).usingColorSpace(.sRGB) ?? .black
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        }
        func linear(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}
