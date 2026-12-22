#if DEBUG
import CoreGraphics
import CryptoKit
import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit

/// Self-contained 06C-B verification suite exercising `MobileTerminalSessionController`,
/// `MobileTerminalSessionCoreBridge`, `MobileTerminalTrustContext`, `MobileHostingResolver`,
/// `MobileTerminalAppearancePolicy`, `MobileDiffTerminalBridge`, and AIOps paste delivery
/// exclusively through `MobileTerminalHostView` test doubles (zero dependency on 06C-A).
@MainActor
public enum MobileTerminalSessionControllerTests {
    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    public struct Report: Sendable {
        public let passed: Int
        public let passedNames: [String]
        public let failed: [String]
        public var allPassed: Bool { failed.isEmpty }
    }

    public static func runAll() async -> Report {
        var passed = 0
        var passedNames: [String] = []
        var failures: [String] = []

        func checkAsync(_ name: String, _ body: @MainActor () async throws -> Void) async {
            do {
                try await body()
                passed += 1
                passedNames.append(name)
                print("[06C-B PASS] \(name)")
            } catch {
                failures.append("\(name): \(error)")
                print("[06C-B FAIL] \(name): \(error)")
            }
        }

        await checkAsync("1. B1 Semantics (f4a0c00), MobileDiffTerminalBridge & Core.deliver") {
            try await testB1DeliverySemantics()
        }
        await checkAsync("2. Single-Auth Channel Reuse & Independent Tab Lifecycle (Q47)") {
            try await testSingleAuthAndChannelReuse()
        }
        await checkAsync("3. Monotonic Engine Configuration & Zero-Reshape Pure Theme Change (§13.4)") {
            try await testMonotonicConfigurationAndZeroReshapeTheme()
        }
        await checkAsync("4. Shared Activity State, Localhost Port Hint & Replay Suppression (§13.6.1)") {
            try await testSharedActivityPortHintAndReplaySuppression()
        }
        await checkAsync("5. Deferred Attach, Control Claim, Forget/Detach & Trust/Hosting (§13.1/§13.8.2/§13.9.1)") {
            try await testDeferredAttachControlClaimForgetAndTrust()
        }
        await checkAsync("6. Host View Bridge: Scroll/Subrow/InputFollow, IME, Search Owner, Shortcuts, Snippets & Snapshot") {
            try await testHostBridgeInteractions()
        }
        await checkAsync("7. P0-3 Multiline Paste Target Binding, Shell Replacement Rejection & Delivery Feedback") {
            try await testMultilinePasteTargetBindingAndDeliveryFeedback()
        }
        await checkAsync("8. P1-2 OSC 52 ConfirmToast Clipboard Copy (Confirm, Cancel, Timeout & Policy)") {
            try await testOSC52ClipboardConfirmationLifecycle()
        }

        return Report(passed: passed, passedNames: passedNames, failed: failures)
    }

    // MARK: - Test 1: B1 Semantics & Core.deliver

    private static func testB1DeliverySemantics() async throws {
        let (appearance, suite, defaults) = try makeIsolatedAppearance(tag: "b1")
        defer { defaults.removePersistentDomain(forName: suite) }
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "b1")
        defer { removeTempDirectory(dir) }

        let target = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "198.51.100.31", port: 22,
            username: "ops", peerNodeID: "peer-mac-1", peerService: .peer
        )
        let route = makePeerRoute()
        let hostA = FakeHostView()
        let transportA = FakeTerminalPTYTransport()
        let adapterA = SpyPlatformAdapter()
        let sessionA = MobileTerminalSessionController(
            title: "ctrl", subtitle: "ops@peer-mac-1", serverID: nil,
            target: target, credentialSource: nil,
            transport: transportA, connectionEvents: nil,
            hostView: hostA, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: target),
            platformAdapter: adapterA
        )
        let drivingA: any MobileTerminalSessionDriving = sessionA
        sessionA.start()

        // Step 1: Attached WITHOUT controlChanged -> fail closed (f4a0c00 invariant).
        let attachedInfo = AirTTYTerminalAttachedInfo(
            sessionID: "conn-b1-a", ptySessionID: "pty-b1-a", route: route, resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )
        await transportA.inject(.attached(attachedInfo))
        try await waitUntil(description: "sessionA attached") {
            if case .attached = sessionA.state.link { return true }
            return false
        }
        guard !drivingA.isConnectedAndControlConfirmed,
              !sessionA.state.canWrite,
              sessionA.writeTarget == nil,
              !(await MobileDiffTerminalBridge.deliver("too-early", to: sessionA)),
              (await transportA.acceptedWrites).isEmpty else {
            throw Failure("Attached session without controlChanged must reject writeTarget and delivery")
        }

        // Step 2: Confirm controller -> single-line delivery succeeds without bracketed paste (Q4),
        // multiline requires bracketed paste until CSI ? 2004 h arrives.
        await transportA.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        try await waitUntil(description: "sessionA controller confirmed") {
            sessionA.isConnectedAndControlConfirmed && sessionA.writeTarget != nil
        }
        guard let targetA = sessionA.writeTarget else { throw Failure("Missing writeTarget after control confirmation") }

        let singleLineRes = await MobileDiffTerminalBridge.deliverResult("git status", to: sessionA, target: targetA)
        guard case .written(let bytes1) = singleLineRes, bytes1 > 0 else {
            throw Failure("Single-line delivery should succeed per §13.6.2/Q4, got \(singleLineRes)")
        }

        let multiRejected = await MobileDiffTerminalBridge.deliverResult("line1\nline2", to: sessionA, target: targetA)
        guard multiRejected == .rejected(.bracketedPasteRequired) else {
            throw Failure("Multiline paste without bracketed paste mode must return .bracketedPasteRequired, got \(multiRejected)")
        }

        let bpBytes = Data("\u{001B}[?2004h".utf8)
        await transportA.inject(.output(.init(
            bytes: bpBytes, kind: .live, offsets: 0..<UInt64(bpBytes.count), shellGeneration: 1
        )))
        try await waitUntil(description: "bracketedPasteMode enabled") {
            sessionA.state.modes.bracketedPasteMode
        }
        guard await MobileDiffTerminalBridge.deliver("line1\nline2", to: sessionA) else {
            throw Failure("Multiline delivery must succeed after bracketed paste enabled")
        }

        // Step 3: Reconnecting rejects delivery; reconnected restores delivery.
        await transportA.inject(.reconnecting(attempt: 1, retryInSeconds: 1))
        try await waitUntil(description: "sessionA reconnecting") {
            if case .reconnecting = sessionA.state.link { return true }
            return false
        }
        let writesBeforeReconnect = (await transportA.acceptedWrites).count
        let reconnRes = await sessionA.deliver(.paste("blocked-offline", requireBracketedForMultiline: true), to: targetA)
        guard case .rejected = reconnRes,
              (await transportA.acceptedWrites).count == writesBeforeReconnect else {
            throw Failure("Delivery during reconnecting must reject with 0 writes, got \(reconnRes)")
        }
        await transportA.inject(.reconnected)
        try await waitUntil(description: "sessionA reconnected") {
            if case .attached = sessionA.state.link { return true }
            return false
        }
        guard await MobileDiffTerminalBridge.deliver("after-reconnect", to: sessionA) else {
            throw Failure("Delivery after .reconnected must succeed")
        }

        // Step 4: Exclusive observer rejects delivery; cross-session writeTarget returns .wrongSession.
        let hostObs = FakeHostView()
        let transportObs = FakeTerminalPTYTransport()
        let sessionObs = MobileTerminalSessionController(
            title: "obs", subtitle: "ops@peer-mac-1", serverID: nil,
            target: target, credentialSource: nil,
            transport: transportObs, connectionEvents: nil,
            hostView: hostObs, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: target),
            platformAdapter: SpyPlatformAdapter()
        )
        sessionObs.start()
        await transportObs.inject(.attached(.init(
            sessionID: "conn-b1-obs", ptySessionID: "pty-b1-obs", route: route, resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await transportObs.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive")))
        try await waitUntil(description: "observer control confirmed") {
            sessionObs.isConnectedAndControlConfirmed
        }
        guard !sessionObs.state.canWrite,
              sessionObs.writeTarget == nil,
              await MobileDiffTerminalBridge.deliverResult("obs-blocked", to: sessionObs) == .rejected(.notWritable),
              (await transportObs.acceptedWrites).isEmpty else {
            throw Failure("Exclusive observer must reject delivery with .notWritable and 0 bytes written")
        }
        let wrongSessionRes = await sessionObs.deliver(.paste("cross", requireBracketedForMultiline: true), to: targetA)
        guard wrongSessionRes == .rejected(.wrongSession) else {
            throw Failure("Cross-session writeTarget must return .wrongSession, got \(wrongSessionRes)")
        }

        // Step 5: AIOps signAndPasteAIOpsFix delivers via Core.deliver without Enter, and rejects observer.
        let orch = CockpitOrchestrationStore()
        let key = Curve25519.Signing.PrivateKey()
        let card = AIOpsDiagnosticCard(
            id: "card-b1", incidentId: "inc-b1", nodeId: "peer-mac-1",
            metricKind: "disk", summaryRedacted: "disk full",
            confidence: 0.92, createdAtUnixMs: 1_700_000_000_000
        )
        let fix = AIOpsFixSuggestion(
            command: "rm -rf /tmp/old-cache",
            riskLevel: .medium, rationale: "clean cache"
        )
        guard let aiopsTargetA = sessionA.writeTarget else {
            throw Failure("Missing sessionA writeTarget before AIOps paste")
        }
        let aiopsOK = await orch.signAndPasteAIOpsFix(
            card: card, suggestion: fix, to: sessionA, writeTarget: aiopsTargetA, authBundle: nil,
            deviceNodeID: "ios-test-node", privateKey: key, stateDirectory: dir
        )
        let lastWritten = (await transportA.acceptedWrites).last.map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard aiopsOK, lastWritten.contains("rm -rf /tmp/old-cache"), !lastWritten.contains("\r"), !lastWritten.contains("\n") else {
            throw Failure("AIOps paste must succeed without trailing newline, got ok=\(aiopsOK) payload=\(lastWritten.debugDescription)")
        }
        let aiopsObsMatched = CockpitOrchestrationStore.matchingConnectedSession(forNodeID: card.nodeId, in: [sessionObs])
        let aiopsObs = await orch.signAndPasteAIOpsFix(
            card: card, suggestion: fix, to: sessionObs, writeTarget: aiopsTargetA, authBundle: nil,
            deviceNodeID: "ios-test-node", privateKey: key, stateDirectory: dir
        )
        guard aiopsObsMatched == nil, sessionObs.writeTarget == nil, !aiopsObs, (await transportObs.acceptedWrites).isEmpty else {
            throw Failure("AIOps paste must reject exclusive observer with 0 bytes written")
        }
        // Demoting sessionA to observer invalidates the previously captured writeTarget with 0 extra writes.
        let writesBeforeDemote = (await transportA.acceptedWrites).count
        await transportA.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive")))
        try await waitUntil(description: "sessionA demoted to observer") {
            !sessionA.state.canWrite && sessionA.writeTarget == nil
        }
        let aiopsAfterDemote = await orch.signAndPasteAIOpsFix(
            card: card, suggestion: fix, to: sessionA, writeTarget: aiopsTargetA, authBundle: nil,
            deviceNodeID: "ios-test-node", privateKey: key, stateDirectory: dir
        )
        guard !aiopsAfterDemote, (await transportA.acceptedWrites).count == writesBeforeDemote else {
            throw Failure("AIOps paste must reject previously captured writeTarget after observer demotion")
        }

        await sessionA.detach()
        await sessionObs.detach()
    }

    // MARK: - Test 2: Single-Auth & Channel Reuse

    private static func testSingleAuthAndChannelReuse() async throws {
        let (appearance, suite, defaults) = try makeIsolatedAppearance(tag: "q47")
        defer { defaults.removePersistentDomain(forName: suite) }
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "q47")
        defer { removeTempDirectory(dir) }

        let service = FakeConnectionService(defaultRoute: makePeerRoute())
        let serverID = UUID()
        let target = AirTTYConnectionTarget(
            serverID: serverID.uuidString, host: "198.51.100.40", port: 22,
            username: "deploy", peerNodeID: "peer-q47", peerService: .peer
        )

        var controllers: [MobileTerminalSessionController] = []
        for idx in 1...3 {
            let ctrl = MobileTerminalSessionController(
                title: "tab-\(idx)", subtitle: "deploy@peer-q47", serverID: serverID,
                target: target, credentialSource: nil,
                service: service, requestSource: .foreground,
                hostView: FakeHostView(), appearanceStore: appearance,
                checkpoints: checkpoints, checkpointing: nil,
                platformAdapter: SpyPlatformAdapter()
            )
            controllers.append(ctrl)
            ctrl.start()
        }

        let sftpHandle = try await service.openSFTP(
            target, interactive: true, credentialSource: nil,
            requestContext: AirTTYConnectionRequestContext(source: .foreground, owner: serverID)
        )
        _ = try await service.syncForwards(
            serverID: serverID.uuidString, target: target,
            rules: [ForwardSpec(id: UUID().uuidString, kind: .local, bindHost: "127.0.0.1", bindPort: 0, targetHost: "127.0.0.1", targetPort: 5432)],
            interactive: true, credentialSource: nil,
            requestContext: AirTTYConnectionRequestContext(source: .foreground, owner: serverID)
        )

        for (idx, ctrl) in controllers.enumerated() {
            try await waitUntil(description: "tab-\(idx + 1) connected") {
                ctrl.isConnectedAndControlConfirmed && ctrl.writeTarget != nil
            }
        }
        guard service.openedPTYRequests.count == 3,
              service.openedSFTPRequests.count == 1,
              service.recordedForwardSyncs.count == 1,
              service.recordedRenegotiateCount <= 1 else {
            throw Failure("Expected 3 PTY + 1 SFTP + 1 forward with <=1 auth/negotiation")
        }

        await controllers[0].detach()
        guard await MobileDiffTerminalBridge.deliver("echo tab2", to: controllers[1]),
              await MobileDiffTerminalBridge.deliver("echo tab3", to: controllers[2]) else {
            throw Failure("Detaching one tab broke sibling sessions on the same host")
        }
        await sftpHandle.close()
        await controllers[1].detach()
        await controllers[2].detach()
    }

    // MARK: - Test 3: Monotonic Configuration & Zero-Reshape Pure Theme Change

    private static func testMonotonicConfigurationAndZeroReshapeTheme() async throws {
        let (appearance, suite, defaults) = try makeIsolatedAppearance(tag: "cfg")
        defer { defaults.removePersistentDomain(forName: suite) }
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "cfg")
        defer { removeTempDirectory(dir) }

        let target = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.50", port: 22, username: "ops")
        let host = FakeHostView()
        let transport = FakeTerminalPTYTransport()
        let ctrl = MobileTerminalSessionController(
            title: "cfg", subtitle: "ops@198.51.100.50", serverID: nil,
            target: target, credentialSource: nil,
            transport: transport, connectionEvents: nil,
            hostView: host, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: target),
            platformAdapter: SpyPlatformAdapter()
        )
        ctrl.start()

        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 9, observedAt: Date())
        await transport.inject(.attached(.init(
            sessionID: "conn-cfg", ptySessionID: nil, route: route, resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        let lineBytes = Data("hello world theme test\r\n".utf8)
        await transport.inject(.output(.init(
            bytes: lineBytes, kind: .live, offsets: 0..<UInt64(lineBytes.count), shellGeneration: 1
        )))
        try await waitUntil(description: "cfg output parsed") {
            ctrl.isConnectedAndControlConfirmed && ctrl.core.metrics.totalParsedBytes >= UInt64(lineBytes.count)
        }

        guard let initialPresentation = host.presentations.last else {
            throw Failure("Controller did not push initial TerminalPresentationState")
        }
        let rowModel = TerminalRowModel()
        var frame = TerminalRenderFrame()
        _ = ctrl.core.renderSource.copyFrame(into: &frame)
        _ = rowModel.buildScene(
            frame: frame, presentation: initialPresentation, sessionID: ctrl.core.renderSource.sourceID, bindingGeneration: 1, sceneRevision: 1
        )
        let shapedBeforeTheme = rowModel.metrics.shapedRows
        let layoutRevBeforeTheme = initialPresentation.layout.layoutRevision
        let resizesBeforeTheme = (await transport.calls).filter {
            if case .resize = $0 { return true }; return false
        }.count

        appearance.themeIDDark = "tokyo_night"
        appearance.cursorStyle = .steadyBlock
        appearance.scrollbackLines = 25_000
        let themeResult = await ctrl.applyCurrentConfiguration()
        guard themeResult == .applied || themeResult == .unchanged else {
            throw Failure("Expected applied/unchanged for theme config, got \(themeResult)")
        }
        guard let afterThemePresentation = host.presentations.last,
              afterThemePresentation.layout.layoutRevision == layoutRevBeforeTheme,
              afterThemePresentation.appearance.appearanceRevision > initialPresentation.appearance.appearanceRevision else {
            throw Failure("Pure theme change must bump appearanceRevision without bumping layoutRevision")
        }
        _ = ctrl.core.renderSource.copyFrame(into: &frame)
        _ = rowModel.buildScene(
            frame: frame, presentation: afterThemePresentation, sessionID: ctrl.core.renderSource.sourceID, bindingGeneration: 1, sceneRevision: 2
        )
        let shapedAfterTheme = rowModel.metrics.shapedRows
        let resizesAfterTheme = (await transport.calls).filter {
            if case .resize = $0 { return true }; return false
        }.count
        guard shapedAfterTheme == shapedBeforeTheme, resizesAfterTheme == resizesBeforeTheme else {
            throw Failure("Pure theme change reshaped rows (\(shapedBeforeTheme)->\(shapedAfterTheme)) or resized PTY (\(resizesBeforeTheme)->\(resizesAfterTheme))")
        }

        let staleConfig = TerminalEngineConfiguration(
            revision: 1, layout: afterThemePresentation.layout.layout,
            palette: MobileTerminalAppearancePolicy.enginePalette(forThemeID: "dracula", appIsDark: true),
            scrollbackLines: 10_000, cursorStyle: .blinkBar, osc52Policy: .allow
        )
        let staleRes = await ctrl.core.applyConfiguration(staleConfig)
        guard staleRes == .superseded else {
            throw Failure("Stale configuration revision must return .superseded, got \(staleRes)")
        }

        let defaultsCountBeforeZoom = (defaults.persistentDomain(forName: suite) ?? [:]).count
        let hudBefore = ctrl.fontHUDRevision
        ctrl.adjustFontSize(by: 2.0)
        guard abs(ctrl.temporaryFontSizeOffset - 2.0) < 0.01,
              ctrl.fontHUDRevision == hudBefore + 1,
              (defaults.persistentDomain(forName: suite) ?? [:]).count == defaultsCountBeforeZoom else {
            throw Failure("adjustFontSize must update temporary offset + HUD without writing UserDefaults")
        }
        ctrl.resetFontSize()
        guard ctrl.temporaryFontSizeOffset == 0 else {
            throw Failure("resetFontSize must clear temporaryFontSizeOffset")
        }

        host.eventReceiver?.hostView(host, didChangePinchScale: 1.0, anchorPoint: TerminalPoint(x: 40, y: 80), phase: .began)
        host.eventReceiver?.hostView(host, didChangePinchScale: 1.25, anchorPoint: TerminalPoint(x: 40, y: 80), phase: .changed)
        let pinchedSize = ctrl.effectiveFontSize
        host.eventReceiver?.hostView(host, didChangePinchScale: 1.25, anchorPoint: TerminalPoint(x: 40, y: 80), phase: .ended)
        guard pinchedSize > 13.0, abs(ctrl.effectiveFontSize - pinchedSize) < 0.01 else {
            throw Failure("Pinch .ended must settle at current font size without rebound")
        }

        await ctrl.detach()
    }
}
#endif
