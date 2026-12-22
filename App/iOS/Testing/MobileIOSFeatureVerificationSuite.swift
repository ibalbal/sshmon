#if DEBUG
import Darwin
import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

/// Self-contained iOS Simulator & Device verification suite exercising every architectural upgrade
/// against real UIKit, CoreText, SwiftTerm, and POSIX socketpair primitives.
@MainActor
public enum MobileIOSFeatureVerificationSuite {
    public struct Report: Sendable {
        public let passed: Int
        public let failed: [String]
        public var allPassed: Bool { failed.isEmpty }
    }

    private final class SentBytesRecorder: MobileTerminalViewDelegate {
        var chunks: [[UInt8]] = []
        var multilinePasteRequests: [(String, Int)] = []

        var flattenedBytes: [UInt8] { chunks.flatMap { $0 } }
        func reset() { chunks.removeAll(); multilinePasteRequests.removeAll() }

        func mobileTerminalSend(source: MobileTerminalView, data: Data) {
            chunks.append(Array(data))
        }
        func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int) {}
        func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int) {
            multilinePasteRequests.append((text, lineCount))
        }
    }

    public static func runAll() async -> Report {
        var passed = 0
        var failures: [String] = []

        func check(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                passed += 1
                print("[IOS-TEST PASS] \(name)")
            } catch {
                failures.append("\(name): \(error)")
                print("[IOS-TEST FAIL] \(name): \(error)")
            }
        }

        func checkAsync(_ name: String, _ body: () async throws -> Void) async {
            do {
                try await body()
                passed += 1
                print("[IOS-TEST PASS] \(name)")
            } catch {
                failures.append("\(name): \(error)")
                print("[IOS-TEST FAIL] \(name): \(error)")
            }
        }

        check("1. CoreText Row-Cache Hits & CJK/Procedural Glyph Rendering") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 420, height: 320))
            tv.layoutSubviews()
            tv.feedText("\u{001B}[32m╭──────────────╮\u{001B}[0m \u{E0B0} \u{E0A0} main\r\n")
            tv.feedText("│ 中文渲染测试 │ ▁▂▃▅▇█ ⠋⠙⠹\r\n")
            tv.feedText("╰──────────────╯ deploy@prod-01\r\n")

            let expectedRows = UInt64(tv.terminal.rows)
            let shaper: MobileTerminalRowShaper = tv.rowShaper
            shaper.invalidateAll()
            shaper.resetStats()
            tv.setNeedsDisplay()
            tv.layer.displayIfNeeded()
            guard shaper.cacheMisses == expectedRows, shaper.cacheHits == 0 else {
                throw TestFailure("Expected \(expectedRows) cold row misses and no hits, got \(shaper.cacheMisses) misses and \(shaper.cacheHits) hits")
            }

            // Redraw the view so UIKit executes draw(_:) again with the same terminal rows.
            tv.setNeedsDisplay()
            tv.layer.displayIfNeeded()
            guard shaper.cacheMisses == expectedRows, shaper.cacheHits == expectedRows else {
                throw TestFailure("Expected \(expectedRows) row hits and no new misses on redraw, got \(shaper.cacheHits) hits and \(shaper.cacheMisses) total misses")
            }
        }

        check("2. DECSET 2026 Synchronized Output Frame Gating") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 360, height: 240))
            tv.layoutSubviews()
            tv.feedText("BASELINE")
            guard tv.visibleScreenText().contains("BASELINE") else {
                throw TestFailure("Missing baseline screen content")
            }

            // Start DECSET 2026 sync frame and write partial destructive screen erase + text
            tv.feedText("\u{001B}[?2026h\u{001B}[2J\u{001B}[HPATIAL_TEAR")
            guard tv.terminal.isSynchronizedOutputActive,
                  tv.pendingSynchronizedFrameCommit,
                  tv.suppressedTornFramesCount >= 1 else {
                throw TestFailure("DECSET 2026 active flag or suppressed torn frame counter not set")
            }
            // Frozen displayBuffer must still expose BASELINE while sync batch is open!
            guard tv.visibleScreenText().contains("BASELINE"),
                  !tv.visibleScreenText().contains("PATIAL_TEAR") else {
                throw TestFailure("DECSET 2026 leaked torn intermediate frame into displayBuffer")
            }

            // Close DECSET 2026 sync batch -> atomic commit!
            tv.feedText("_ATOMIC_OK\u{001B}[?2026l")
            guard !tv.terminal.isSynchronizedOutputActive,
                  !tv.pendingSynchronizedFrameCommit,
                  tv.visibleScreenText().contains("PATIAL_TEAR_ATOMIC_OK") else {
                throw TestFailure("DECSET 2026 failed to commit atomic frame on CSI ? 2026 l")
            }
        }

        check("3. 120Hz Sub-Row Scroll Physics & TabView(.page) Gesture Decoupling") {
            let parentScroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            parentScroll.addSubview(tv)
            tv.layoutSubviews()

            for i in 1...80 {
                tv.feedText("line-\(i)\r\n")
            }
            let moved = tv.scrollByPixelDelta(30.5)
            guard moved, tv.terminal.buffer.yDisp < tv.terminal.buffer.yBase else {
                throw TestFailure("scrollByPixelDelta did not scroll into history")
            }

            guard let termPan = tv.gestureRecognizers?.first(where: { $0 is UIPanGestureRecognizer }),
                  tv.gestureRecognizer(termPan, shouldBeRequiredToFailBy: parentScroll.panGestureRecognizer) else {
                throw TestFailure("Terminal pan gesture failed to preempt ancestor UIScrollView pan")
            }
        }

        check("4. UITextInput CJK Marked-Text Preedit, Modifiers & Kitty Shift+Enter") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
            let recorder = SentBytesRecorder()
            tv.mobileDelegate = recorder

            tv.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
            guard tv.markedTextRange != nil, recorder.flattenedBytes.isEmpty else {
                throw TestFailure("Marked text preedit prematurely emitted wire bytes")
            }
            tv.insertText("你好")
            guard tv.markedTextRange == nil,
                  recorder.flattenedBytes == Array("你好".utf8) else {
                throw TestFailure("Committed CJK text mismatch: \(recorder.flattenedBytes)")
            }

            recorder.reset()
            tv.sendSpecialKey(.shiftEnter)
            guard recorder.flattenedBytes == Array("\u{001B}[13;2u".utf8) else {
                throw TestFailure("Shift+Enter did not emit Kitty CSI 13;2u")
            }

            recorder.reset()
            tv.ctrlModifierState.registerTap(doubleTap: false)
            tv.insertText("c")
            guard recorder.flattenedBytes == [0x03], !tv.ctrlModifierState.isActive else {
                throw TestFailure("Latched Ctrl+c failed to emit 0x03 and auto-release")
            }

            recorder.reset()
            tv.altModifierState.registerTap(doubleTap: false)
            tv.insertText("b")
            guard recorder.flattenedBytes == [0x1B, 0x62], !tv.altModifierState.isActive else {
                throw TestFailure("Latched Alt+b failed to emit ESC b")
            }
        }

        check("5. Bracketed-Paste Breakout Sanitizer & Multiline Preview Gate") {
            let malicious = "echo ok\u{001B}[201~\nrm -rf /\u{001B}[200~\u{009B}201~\0"
            let inspected = MobileTerminalPasteSanitizer.inspect(malicious)
            guard inspected.isMultiline,
                  inspected.strippedDangerousControls,
                  !inspected.sanitizedText.contains("\u{001B}"),
                  !inspected.sanitizedText.contains("\u{009B}"),
                  !inspected.sanitizedText.contains("\0") else {
                throw TestFailure("Paste sanitizer failed to strip breakout sequences")
            }

            let wire = MobileTerminalPasteSanitizer.makeWirePayload(for: malicious, bracketedPasteMode: true)
            let prefix = Array("\u{001B}[200~".utf8)
            let suffix = Array("\u{001B}[201~".utf8)
            guard wire.starts(with: prefix), wire.suffix(suffix.count).elementsEqual(suffix) else {
                throw TestFailure("Missing outer bracketed paste markers")
            }
            let inner = Array(wire.dropFirst(prefix.count).dropLast(suffix.count))
            guard !inner.contains(0x1B), !inner.contains(0x9B), !inner.contains(0x00) else {
                throw TestFailure("Inner bracketed paste body still contained ESC/CSI/NUL bytes!")
            }
        }

        check("6. Accessory Trackpad Scrubbing, Customizable Slots & Parameterized Snippets") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
            let recorder = SentBytesRecorder()
            tv.mobileDelegate = recorder
            guard let bar = tv.accessoryToolbar else { throw TestFailure("Missing accessoryToolbar") }

            let delta = bar.applyTrackpadScrubDelta(dx: 39.5, dy: 0)
            guard delta.horizontalSteps == 3, recorder.chunks.count == 3 else {
                throw TestFailure("Trackpad scrub expected 3 horizontal steps, got \(delta)")
            }

            let snippet = TerminalSnippet(
                title: "Logs",
                commandTemplate: "docker logs --tail {{lines:50}} {{svc}}",
                autoExecute: false
            )
            let injectedRender = snippet.render(values: ["svc": "api\r\nrm -rf /\u{001B}[201~\u{009B}\0"])
            guard snippet.variables.count == 2,
                  snippet.render(values: ["svc": "api"]) == "docker logs --tail 50 api",
                  !injectedRender.contains("\n"),
                  !injectedRender.contains("\r"),
                  !injectedRender.contains("\0"),
                  !injectedRender.contains("\u{001B}"),
                  !injectedRender.contains("\u{009B}") else {
                throw TestFailure("Snippet variable extraction or control-char stripping failed: \(injectedRender)")
            }
        }

        check("7. Scrollback Multi-Match Search & iOS Base Font Range 11...22pt") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 260))
            tv.layoutSubviews()
            tv.feedText("alpha WARN_TOKEN one\r\nbeta WARN_TOKEN two\r\ngamma WARN_TOKEN three\r\n")
            let initial = tv.updateSearch(query: "WARN_TOKEN")
            guard initial.total == 3, initial.current == 3 else {
                throw TestFailure("Expected 3/3 search matches, got \(initial)")
            }
            let prev = tv.findPreviousSearchMatch()
            guard prev.current == 2, prev.total == 3 else {
                throw TestFailure("Expected 2/3 after findPreviousSearchMatch, got \(prev)")
            }
            guard MobileTerminalAppearancePolicy.defaultBaseFontSize == 13.0,
                  MobileTerminalAppearancePolicy.minBaseFontSize == 11.0,
                  MobileTerminalAppearancePolicy.maxBaseFontSize == 22.0,
                  MobileTerminalAppearancePolicy.clampBaseFontSize(10.0) == 11.0,
                  MobileTerminalAppearancePolicy.clampBaseFontSize(25.0) == 22.0,
                  MobileTerminalAppearancePolicy.clampBaseFontSize(.nan) == 13.0 else {
                throw TestFailure("iOS base font policy must enforce default 13pt and 11...22pt bounds")
            }
        }

        check("New subnet session requires an exit node and forwards it to the SSH target") {
            @MainActor func draft(_ exitID: String, mode: MeshPeerRouteMode? = .subnet) throws -> ServerDefinition {
                try NewTerminalSessionSheet.makeSSHServer(
                    name: "", host: "db.internal", port: 2222, username: "ops", authentication: .password,
                    jumpChannelID: nil, peerMode: mode, peerID: exitID
                )
            }
            for missing in ["", " \n "] {
                do {
                    _ = try draft(missing)
                    throw TestFailure("Missing exit node accepted")
                } catch MobileBridgeError.message(let message)
                    where message == String(localized: "请选择作为内网穿透出口的组网节点。") {}
            }
            guard try draft("exit-01", mode: nil).peerNodeID == nil else {
                throw TestFailure("Direct SSH inherited a previously selected exit node")
            }
            let server = try draft(" exit-01 ")
            let target = try FleetStore().configuration.connectionTarget(for: server, hasInlinePrivateKey: false)
            guard server.validationMessage == nil, server.peerRouteMode == .subnet,
                  server.peerNodeID == "exit-01", target.peerNodeID == "exit-01", target.peerService == .subnet,
                  target.host == "db.internal", target.port == 2222, target.persistentPeerID == nil else {
                throw TestFailure("Expected subnet SSH via exit-01 to db.internal:2222")
            }
        }

        check("Route summaries share the badge language for pending, disconnected and reconnecting states") {
            let cases: [(AirTTYRouteBadgeState, String, String)] = [
                (.observing, "等待路由", "Waiting for route"),
                (.disconnected, "已断开", "Disconnected"),
                (.reconnecting(waitedSeconds: 3), "正在重新连接…", "Reconnecting…"),
            ]
            for (state, zh, en) in cases {
                let source = AirTTYRouteBadgeSource(route: nil, state: state)
                guard source.summary(languageCode: "ZH-Hant-TW") == zh,
                      source.summary(languageCode: "fr-FR") == en else {
                    throw TestFailure("Unexpected language for \(state)")
                }
            }
        }

        check("Saved SSH routes require a supported configured jump channel") {
            let parent = SSHJumpChannel(host: "bastion.example.invalid", username: "ops")
            let child = SSHJumpChannel(
                host: "nested.example.invalid", username: "ops", parentJumpChannelID: parent.id
            )
            let direct = ServerDefinition(host: "direct.example.invalid", username: "ops")
            let singleHop = ServerDefinition(
                host: "internal.example.invalid", username: "ops", jumpChannelID: parent.id
            )
            let missing = ServerDefinition(
                host: "missing.example.invalid", username: "ops", jumpChannelID: UUID()
            )
            let nested = ServerDefinition(
                host: "nested-target.example.invalid", username: "ops", jumpChannelID: child.id
            )
            let mixed = ServerDefinition(
                host: "mesh-target.example.invalid", username: "ops",
                jumpChannelID: parent.id, peerNodeID: "test-mesh-peer"
            )
            let native = ServerDefinition(name: "node", peerNodeID: "test-peer", isPeerSelfHost: true)
            let hostSSH = ServerDefinition(
                host: ServerDefinition.hostSSHPlaceholderHost, username: "ops", peerNodeID: "test-host-ssh",
                peerRouteMode: .hostSSH
            )
            let store = FleetStore()
            store.configureForPreview(
                localServers: [direct, singleHop, missing, nested, mixed, native, hostSSH],
                jumpChannels: [parent, child],
                isDemoMode: store.isDemoMode
            )
            let daemon = MeshDaemonStatus()
            guard let ssh = store.resolveConnectionTarget(for: direct.id, daemonStatus: daemon)?.connectionTarget,
                  ssh.jumpChain == nil, ssh.peerNodeID == nil, ssh.peerService == nil,
                  let peer = store.resolveConnectionTarget(for: native.id, daemonStatus: daemon)?.connectionTarget,
                  peer.peerService == .peer, peer.persistentPeerID == "test-peer",
                  let user = store.resolveConnectionTarget(for: hostSSH.id, daemonStatus: daemon)?.connectionTarget,
                  user.peerService == .hostSSH, user.peerNodeID == "test-host-ssh", user.persistentPeerID == nil,
                  let jump = store.resolveConnectionTarget(for: singleHop.id, daemonStatus: daemon),
                  jump.connectionTarget.peerNodeID == nil, jump.connectionTarget.peerService == nil,
                  jump.connectionTarget.jumpChain?.last?.id == parent.id.uuidString.lowercased() else {
                throw TestFailure("Expected direct, single-hop, native and host SSH targets to resolve")
            }
            for server in [missing, nested, mixed] {
                guard store.resolveConnectionTarget(for: server.id, daemonStatus: daemon) == nil,
                      store.resolveConnectionTarget(for: server.id, daemonStatus: daemon, purpose: .metrics) == nil,
                      store.connectionConfigurationError(for: server.id) != nil else {
                    throw TestFailure("Expected a route diagnostic for unsupported jump configuration")
                }
            }
            let terminalStore = TerminalStore(appearanceStore: .makeIsolated())
            let incomplete = PersistentPTYSessionRecord(sessionID: UUID(), ptySessionID: "stale", hostID: direct.id)
            guard !terminalStore.reattachPersistedPTY(incomplete, resolvedTarget: ("ssh", "", ssh, nil)),
                  terminalStore.sessions.isEmpty else {
                throw TestFailure("A missing node ID must never allow an SSH target to resume a native PTY")
            }
        }

        await checkAsync("Fleet identifies hosts and uses only active session and Q52 observations") {
            let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: .makeIsolated())
            model.authStore.configureForPreview(serverURL: nil)
            let node = MeshNodeInfo(id: "peer-a", name: "Workstation")
            let ssh = ServerDefinition(name: node.name, host: "workstation.local", username: "ops")
            let native = ServerDefinition(name: node.name, peerNodeID: node.id, isPeerSelfHost: true)
            let subnet = ServerDefinition(host: "192.168.1.7", username: "ops", peerNodeID: node.id)
            let observed = AirTTYRoute(kind: .meshRelay, engine: .netd, peerService: .peer, observedAt: .now)
            let peer = MeshPeerRuntimeStatus(node: node, route: observed)
            model.fleetStore.configureForPreview(localServers: [ssh, native, subnet])
            model.authStore.applyDaemonStatus(.init(peers: [peer]))
            guard model.routeSource(for: ssh.id).state == .hidden,
                  model.routeSource(for: subnet.id).state == .hidden,
                  model.routeSource(for: native.id).route == observed,
                  model.routeSource(for: peer).summary(languageCode: "zh") == "Mesh 中继" else {
                throw TestFailure("Idle SSH hosts must not inherit a route from a peer or an endpoint")
            }
            let target = AirTTYConnectionTarget(serverID: native.id.uuidString, peerNodeID: node.id, peerService: .peer)
            let terminal = MobileTerminalSessionController.makePreviewSession(
                title: node.name, target: target, appearanceStore: model.terminalAppearanceStore
            )
            model.terminalStore.registerSession(terminal)
            guard model.routeSource(for: peer).summary(languageCode: "zh") == "等待路由" else {
                throw TestFailure("An active terminal must not fall back to Q52")
            }
            let route = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 0, peerService: .peer, observedAt: .now)
            let service = FakeConnectionService()
            await service.emitRouteUpdate(route, forSession: "terminal")
            terminal.sessionSnapshot = await service.events.current.sessions["terminal"]
            guard model.routeSource(for: peer).route == route, model.routeSource(for: ssh.id).state == .hidden else {
                throw TestFailure("Only the matching node may inherit the terminal route")
            }
            let streamID = UUID()
            let transfer = AirTTYRoute(kind: .meshDirect, engine: .netd, peerService: .peer, observedAt: .distantPast)
            await service.emitRouteUpdate(transfer, forSession: "sftp")
            let snapshot = await service.events.current.sessions["sftp"]
            model.fleetStore.activeStreams[streamID] = .init(hostID: nil, peerID: node.id, snapshot: snapshot)
            guard model.routeSource(for: native.id).route == transfer else {
                throw TestFailure("The last received route must win across terminal and SFTP streams")
            }
            await service.emitRouteUpdate(route, forSession: "terminal")
            terminal.sessionSnapshot = await service.events.current.sessions["terminal"]
            guard model.routeSource(for: native.id).route == route else {
                throw TestFailure("A repeat observation must refresh the host even if the terminal route did not change")
            }
            terminal.phase = .exited(0)
            guard model.routeSource(for: native.id).route == transfer else {
                throw TestFailure("The remaining stream must supply the host route after the terminal closes")
            }
            model.fleetStore.activeStreams.removeValue(forKey: streamID)
            model.authStore.applyDaemonStatus(.init())
            guard model.routeSource(for: native.id).summary(languageCode: "zh") == "已断开" else {
                throw TestFailure("Ended terminals must release their node's route")
            }
        }

        check("SSH jump deletion protects saved host and upstream references") {
            let referenced = SSHJumpChannel(host: "referenced.example.invalid", username: "ops")
            let upstream = SSHJumpChannel(host: "upstream.example.invalid", username: "ops")
            let child = SSHJumpChannel(
                host: "child.example.invalid", username: "ops", parentJumpChannelID: upstream.id
            )
            let server = ServerDefinition(
                host: "internal.example.invalid", username: "ops", jumpChannelID: referenced.id
            )
            let store = FleetStore()
            store.configureForPreview(
                localServers: [server], jumpChannels: [referenced, upstream, child], isDemoMode: store.isDemoMode
            )
            guard store.jumpChannelDeletionError(for: referenced.id) != nil,
                  store.jumpChannelDeletionError(for: upstream.id) != nil,
                  store.jumpChannelDeletionError(for: child.id) == nil else {
                throw TestFailure("Expected deletion to check saved host and upstream references")
            }
        }

        runProtocolAndLifecycleChecks(check: check)
        await runCockpitChecks(check: check, checkAsync: checkAsync)
        await runSFTPQueueAndPreviewChecks(check: check, checkAsync: checkAsync)
        await runDiffAndSnippetSyncChecks(check: check, checkAsync: checkAsync)
        await runOrchestrationChecks(check: check, checkAsync: checkAsync)
        await runEcosystemChecks(check: check, checkAsync: checkAsync)
        await runTerminalSplitAsyncChecks(checkAsync: checkAsync)
        await runTerminalAppearanceChecks(check: check, checkAsync: checkAsync)
        await runSessionContractChecks(checkAsync: checkAsync)
        return Report(passed: passed, failed: failures)
    }

    struct TestFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
#endif
