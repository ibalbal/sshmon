#if DEBUG
import Darwin
import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

/// Self-contained iOS & iPadOS Simulator verification suite exercising Metal/Core rendering,
/// DECSET 2026 gating, scroll physics, IME/Kitty key encoding, paste sanitization, search,
/// split workspaces, appearance sync, cold restoration, recovery UI, and security invariants.
@MainActor
public enum MobileIOSFeatureVerificationSuite {
    public struct Report: Sendable {
        public let passed: Int
        public let passedNames: [String]
        public let failed: [String]
        public var allPassed: Bool { failed.isEmpty }
    }

    static func makeSuiteController(
        title: String = "suite",
        subtitle: String = "ops@198.51.100.1:22",
        target: AirTTYConnectionTarget? = nil,
        transport: FakeTerminalPTYTransport? = nil,
        registry: MobileTerminalWindowRenderRegistry,
        appearance: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        frame: CGRect = CGRect(x: 0, y: 0, width: 390, height: 300),
        platformAdapter: any MobileTerminalPlatformAdapting = LiveMobileTerminalPlatformAdapter()
    ) -> (
        ctrl: MobileTerminalSessionController,
        view: MobileTerminalView,
        transport: FakeTerminalPTYTransport,
        observer: MobileTerminalSessionControllerTests.WriteObserver
    ) {
        let resolvedTarget = target ?? AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "198.51.100.1", port: 22, username: "ops"
        )
        let tv = MobileTerminalView(frame: frame, windowRenderProvider: registry)
        let tr = transport ?? FakeTerminalPTYTransport()
        let spy = MobileTerminalSessionControllerTests.WriteObservingTransport(inner: tr)
        let ctrl = MobileTerminalSessionController(
            title: title, subtitle: subtitle, serverID: UUID(uuidString: resolvedTarget.serverID),
            target: resolvedTarget, credentialSource: nil,
            transport: spy, connectionEvents: nil,
            hostView: tv, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: resolvedTarget),
            platformAdapter: platformAdapter
        )
        return (ctrl, tv, tr, spy.observer)
    }

    static func connectLive(
        _ ctrl: MobileTerminalSessionController,
        transport: FakeTerminalPTYTransport,
        ptySessionID: String? = nil,
        route: AirTTYRoute? = nil
    ) async throws {
        ctrl.start()
        let resolvedRoute = route ?? AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())
        await transport.inject(.attached(.init(
            sessionID: "conn-\(ctrl.id.uuidString.prefix(8))", ptySessionID: ptySessionID,
            route: resolvedRoute, resumed: false, replayFrom: 0, replayUntil: 0,
            shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        try await MobileTerminalSessionControllerTests.waitUntil(description: "controller attached & writable") {
            ctrl.isConnectedAndControlConfirmed && ctrl.writeTarget != nil
        }
    }

    public static func runAll() async -> Report {
        let prefix = "--only-ios-test="
        let selected = CommandLine.arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        var passed = 0
        var passedNames: [String] = []
        var failures: [String] = []

        func check(_ name: String, _ body: () throws -> Void) {
            guard selected == nil || selected == name else { return }
            do {
                try body()
                passed += 1
                passedNames.append(name)
                print("[IOS-TEST PASS] \(name)")
            } catch {
                failures.append("\(name)\t\(error)")
                print("[IOS-TEST FAIL] \(name): \(error)")
            }
        }

        func checkAsync(_ name: String, _ body: () async throws -> Void) async {
            guard selected == nil || selected == name else { return }
            do {
                try await body()
                passed += 1
                passedNames.append(name)
                print("[IOS-TEST PASS] \(name)")
            } catch {
                failures.append("\(name)\t\(error)")
                print("[IOS-TEST FAIL] \(name): \(error)")
            }
        }

        await checkAsync("1. Shared TerminalRowModel Row-Cache Hits & CJK/Procedural Glyph Rendering") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-s1-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let (ctrl, tv, tr, _) = makeSuiteController(registry: registry, appearance: appearance, checkpoints: cp, frame: CGRect(x: 0, y: 0, width: 420, height: 320))
            try await connectLive(ctrl, transport: tr)
            let sample = "\u{001B}[32m╭──────────────╮\u{001B}[0m \u{E0B0} \u{E0A0} main\r\n│ 中文渲染测试 │ ▁▂▃▅▇█ ⠋⠙⠹\r\n╰──────────────╯ deploy@prod-01\r\n"
            let data = Data(sample.utf8)
            await tr.inject(.output(.init(bytes: data, kind: .live, offsets: 0..<UInt64(data.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "CJK sample parsed") {
                ctrl.core.metrics.totalParsedBytes >= UInt64(data.count)
            }

            let rowModel = TerminalRowModel()
            var frame = TerminalRenderFrame()
            _ = ctrl.core.renderSource.copyFrame(into: &frame)
            let pres = TerminalPresentationState.default
            _ = rowModel.buildScene(frame: frame, presentation: pres, sessionID: ctrl.core.renderSource.sourceID, bindingGeneration: 1, sceneRevision: 1)
            let firstShaped = rowModel.metrics.shapedRows
            _ = rowModel.buildScene(frame: frame, presentation: pres, sessionID: ctrl.core.renderSource.sourceID, bindingGeneration: 1, sceneRevision: 2)
            let secondShaped = rowModel.metrics.shapedRows
            let secondHits = rowModel.metrics.rowCacheHits
            let snap = await ctrl.captureTextSnapshot(maxScrollbackLines: 20)
            guard firstShaped > 0, secondShaped == firstShaped, secondHits > 0,
                  snap.visibleText.contains("中文渲染测试"), tv.visibilityState.scale > 0 else {
                throw TestFailure("RowModel cache hit or CJK output failed: first=\(firstShaped) second=\(secondShaped) hits=\(secondHits)")
            }
            await ctrl.detach()
        }

        await checkAsync("2. DECSET 2026 Synchronized Output Frame Gating via TerminalRenderSource") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-s2-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let (ctrl, _, tr, _) = makeSuiteController(registry: registry, appearance: appearance, checkpoints: cp)
            try await connectLive(ctrl, transport: tr)
            let base = Data("BASELINE".utf8)
            await tr.inject(.output(.init(bytes: base, kind: .live, offsets: 0..<UInt64(base.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "baseline parsed") {
                ctrl.core.metrics.totalParsedBytes >= UInt64(base.count)
            }
            var frame = TerminalRenderFrame()
            _ = ctrl.core.renderSource.copyFrame(into: &frame)
            let firstLineText = String((frame.lines.first?.cells.prefix(8) ?? []).map { $0.getCharacter() })
            guard firstLineText == "BASELINE" else {
                throw TestFailure("Missing BASELINE in initial TerminalRenderFrame: \(firstLineText)")
            }

            let tear = Data("\u{001B}[?2026h\u{001B}[2J\u{001B}[HPARTIAL_TEAR".utf8)
            let o1 = UInt64(base.count)
            await tr.inject(.output(.init(bytes: tear, kind: .live, offsets: o1..<(o1 + UInt64(tear.count)), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "DECSET 2026 active") {
                ctrl.state.modes.synchronizedOutput && ctrl.core.metrics.totalParsedBytes >= o1 + UInt64(tear.count)
            }
            let copiedDuringSync = ctrl.core.renderSource.copyFrame(into: &frame)
            let textDuringSync = String((frame.lines.first?.cells.prefix(12) ?? []).map { $0.getCharacter() })
            guard !copiedDuringSync, textDuringSync.hasPrefix("BASELINE"), !textDuringSync.contains("PARTIAL_TEAR") else {
                throw TestFailure("DECSET 2026 leaked torn intermediate frame: copied=\(copiedDuringSync) text=\(textDuringSync)")
            }

            let endSync = Data("_ATOMIC_OK\u{001B}[?2026l".utf8)
            let o2 = o1 + UInt64(tear.count)
            await tr.inject(.output(.init(bytes: endSync, kind: .live, offsets: o2..<(o2 + UInt64(endSync.count)), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "DECSET 2026 committed") {
                !ctrl.state.modes.synchronizedOutput && ctrl.core.metrics.totalParsedBytes >= o2 + UInt64(endSync.count)
            }
            _ = ctrl.core.renderSource.copyFrame(into: &frame)
            let committedText = String((frame.lines.first?.cells.prefix(22) ?? []).map { $0.getCharacter() })
            guard committedText.contains("PARTIAL_TEAR_ATOMIC_OK") else {
                throw TestFailure("DECSET 2026 failed to commit atomic frame: \(committedText)")
            }
            await ctrl.detach()
        }

        await checkAsync("3. 120Hz Sub-Row Scroll Physics & TabView(.page) Gesture Decoupling") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-s3-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let parentScroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            let (ctrl, tv, tr, _) = makeSuiteController(registry: registry, appearance: appearance, checkpoints: cp, frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            parentScroll.addSubview(tv)
            tv.layoutSubviews()
            try await connectLive(ctrl, transport: tr)

            let lines = (1...80).map { "line-\($0)" }.joined(separator: "\r\n") + "\r\n"
            let data = Data(lines.utf8)
            await tr.inject(.output(.init(bytes: data, kind: .live, offsets: 0..<UInt64(data.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "scrollback populated") {
                ctrl.state.scroll.bottomLine > 0
            }

            let moved = tv.scrollByPixelDelta(36.5)
            guard moved, ctrl.state.scroll.isUserScrolling, ctrl.state.scroll.topLine < ctrl.state.scroll.bottomLine else {
                throw TestFailure("scrollByPixelDelta did not scroll Core into history")
            }
            guard let termPan = tv.gestureRecognizers?.first(where: { $0 is UIPanGestureRecognizer }),
                  tv.gestureRecognizer(termPan, shouldBeRequiredToFailBy: parentScroll.panGestureRecognizer) else {
                throw TestFailure("Terminal pan gesture failed to preempt ancestor UIScrollView pan")
            }
            ctrl.scrollToBottom()
            guard !ctrl.state.scroll.isUserScrolling, tv.subRowPixelOffset == 0 else {
                throw TestFailure("scrollToBottom did not reset subRowPixelOffset and jump to bottom")
            }
            await ctrl.detach()
        }

        await checkAsync("4. UITextInput CJK Marked-Text Preedit, Sticky Modifiers & Kitty Shift+Enter") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-s4-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let (ctrl, tv, tr, obs) = makeSuiteController(registry: registry, appearance: appearance, checkpoints: cp)
            try await connectLive(ctrl, transport: tr)

            tv.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
            guard tv.markedTextRange != nil, obs.acceptedWrites.isEmpty else {
                throw TestFailure("Marked text preedit prematurely emitted wire bytes")
            }
            tv.insertText("你好")
            try await MobileTerminalSessionControllerTests.waitUntil(description: "CJK committed bytes") {
                obs.acceptedWrites.flatMap { $0 } == Array("你好".utf8)
            }
            guard tv.markedTextRange == nil else { throw TestFailure("Marked text range not cleared after commit") }

            let beforeCtrl = obs.acceptedWrites.count
            tv.ctrlModifierState.registerTap(doubleTap: false)
            tv.insertText("c")
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Ctrl+C encoded") {
                obs.acceptedWrites.count > beforeCtrl
            }
            let ctrlBytes = obs.acceptedWrites.dropFirst(beforeCtrl).flatMap { $0 }
            guard ctrlBytes == [0x03], !tv.ctrlModifierState.isActive else {
                throw TestFailure("Latched Ctrl+c expected [0x03], got \(ctrlBytes)")
            }

            let beforeAlt = obs.acceptedWrites.count
            tv.altModifierState.registerTap(doubleTap: false)
            tv.insertText("b")
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Alt+b encoded") {
                obs.acceptedWrites.count > beforeAlt
            }
            let altBytes = obs.acceptedWrites.dropFirst(beforeAlt).flatMap { $0 }
            guard altBytes == [0x1B, 0x62], !tv.altModifierState.isActive else {
                throw TestFailure("Latched Alt+b expected ESC b, got \(altBytes)")
            }

            let kittyEnable = Data("\u{001B}[>1u".utf8)
            await tr.inject(.output(.init(bytes: kittyEnable, kind: .live, offsets: 0..<UInt64(kittyEnable.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Kitty keyboard mode enabled") {
                ctrl.core.metrics.totalParsedBytes >= UInt64(kittyEnable.count)
            }
            let beforeShift = obs.acceptedWrites.count
            tv.sendSpecialKey(.shiftEnter)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Shift+Enter encoded") {
                obs.acceptedWrites.count > beforeShift
            }
            let shiftBytes = obs.acceptedWrites.dropFirst(beforeShift).flatMap { $0 }
            guard shiftBytes == Array("\u{001B}[13;2u".utf8) else {
                throw TestFailure("Shift+Enter expected Kitty CSI 13;2u, got \(shiftBytes)")
            }
            await ctrl.detach()
        }

        await checkAsync("5. Bracketed-Paste Breakout Sanitizer & Core Multiline Delivery Gate") {
            let malicious = "echo ok\u{001B}[201~\nrm -rf /\u{001B}[200~\u{009B}201~\0"
            let inspected = MobileTerminalPasteSanitizer.inspect(malicious)
            guard inspected.isMultiline, inspected.strippedDangerousControls,
                  !inspected.sanitizedText.contains("\u{001B}"),
                  !inspected.sanitizedText.contains("\u{009B}"),
                  !inspected.sanitizedText.contains("\0") else {
                throw TestFailure("Paste sanitizer failed to strip breakout sequences")
            }
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-s5-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)
            let (ctrl, _, tr, obs) = makeSuiteController(registry: registry, appearance: appearance, checkpoints: cp)
            try await connectLive(ctrl, transport: tr)
            let bp = Data("\u{001B}[?2004h".utf8)
            await tr.inject(.output(.init(bytes: bp, kind: .live, offsets: 0..<UInt64(bp.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "bracketed paste on") {
                ctrl.state.modes.bracketedPasteMode
            }
            ctrl.paste(inspected.sanitizedText)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "paste written") {
                !obs.acceptedWrites.isEmpty
            }
            let wire = obs.acceptedWrites.flatMap { $0 }
            let prefix = Array("\u{001B}[200~".utf8), suffix = Array("\u{001B}[201~".utf8)
            guard wire.starts(with: prefix), wire.suffix(suffix.count).elementsEqual(suffix) else {
                throw TestFailure("Missing outer bracketed paste markers")
            }
            let inner = Array(wire.dropFirst(prefix.count).dropLast(suffix.count))
            guard !inner.contains(0x1B), !inner.contains(0x9B), !inner.contains(0x00) else {
                throw TestFailure("Inner bracketed paste body contained ESC/CSI/NUL")
            }
            await ctrl.detach()
        }

        await checkAsync("6. Accessory Trackpad Scrubbing & Parameterized Snippets") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-s6-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)
            let (ctrl, tv, tr, obs) = makeSuiteController(registry: registry, appearance: appearance, checkpoints: cp)
            try await connectLive(ctrl, transport: tr)
            guard let bar = tv.accessoryToolbar else { throw TestFailure("Missing accessoryToolbar") }

            let delta = bar.applyTrackpadScrubDelta(dx: 39.5, dy: 0)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "trackpad 3 arrows") {
                obs.acceptedWrites.flatMap { $0 }.count >= 9
            }
            guard delta.horizontalSteps == 3 else { throw TestFailure("Trackpad scrub expected 3 steps, got \(delta)") }

            let snippet = TerminalSnippet(title: "Logs", commandTemplate: "docker logs --tail {{lines:50}} {{svc}}", autoExecute: false)
            let injectedRender = snippet.render(values: ["svc": "api\r\nrm -rf /\u{001B}[201~\u{009B}\0"])
            guard snippet.variables.count == 2,
                  snippet.render(values: ["svc": "api"]) == "docker logs --tail 50 api",
                  !injectedRender.contains("\n"), !injectedRender.contains("\r"), !injectedRender.contains("\0"),
                  !injectedRender.contains("\u{001B}"), !injectedRender.contains("\u{009B}") else {
                throw TestFailure("Snippet variable extraction or control-char stripping failed")
            }
            await ctrl.detach()
        }

        await checkAsync("7. Core Async Scrollback Multi-Match Search & iOS Base Font Range 11...22pt") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-s7-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)
            let (ctrl, _, tr, _) = makeSuiteController(registry: registry, appearance: appearance, checkpoints: cp)
            try await connectLive(ctrl, transport: tr)
            let sample = Data("alpha WARN_TOKEN one\r\nbeta WARN_TOKEN two\r\ngamma WARN_TOKEN three\r\n".utf8)
            await tr.inject(.output(.init(bytes: sample, kind: .live, offsets: 0..<UInt64(sample.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "search sample parsed") {
                ctrl.core.metrics.totalParsedBytes >= UInt64(sample.count)
            }
            let initial = await ctrl.search(TerminalSearchQuery(text: "WARN_TOKEN"))
            let nextHit = await ctrl.moveSearch(.next)
            guard initial.status == .ready, initial.matchCount == 3,
                  nextHit.generation == initial.generation, nextHit.currentIndex != initial.currentIndex else {
                throw TestFailure("Expected 3 Core search matches and generation navigation: initial=\(initial) next=\(nextHit)")
            }
            guard MobileTerminalAppearancePolicy.defaultBaseFontSize == 13.0,
                  MobileTerminalAppearancePolicy.minBaseFontSize == 11.0,
                  MobileTerminalAppearancePolicy.maxBaseFontSize == 22.0,
                  MobileTerminalAppearancePolicy.clampBaseFontSize(10.0) == 11.0,
                  MobileTerminalAppearancePolicy.clampBaseFontSize(25.0) == 22.0,
                  MobileTerminalAppearancePolicy.clampBaseFontSize(.nan) == 13.0 else {
                throw TestFailure("iOS base font policy must enforce default 13pt and 11...22pt bounds")
            }
            await ctrl.detach()
        }

        runProtocolAndLifecycleChecks(check: check)
        await runRoutingAndFleetChecks(check: check, checkAsync: checkAsync)
        await runCockpitChecks(check: check, checkAsync: checkAsync)
        await runSFTPQueueAndPreviewChecks(check: check, checkAsync: checkAsync)
        await runDiffAndSnippetSyncChecks(check: check, checkAsync: checkAsync)
        await runOrchestrationChecks(check: check, checkAsync: checkAsync)
        await runEcosystemChecks(check: check, checkAsync: checkAsync)
        await runTerminalSplitChecks(checkAsync: checkAsync)
        await runTerminalSplitAsyncChecks(checkAsync: checkAsync)
        await runTerminalAppearanceChecks(check: check, checkAsync: checkAsync)
        await runSessionContractChecks(checkAsync: checkAsync)
        await runRecoveryUIAndParityChecks(checkAsync: checkAsync)
        let backend = IsolatedMemoryKeychainBackend()
        let sentinel = Data("untouched".utf8)
        // Prepare the same isolated fixture even when running one dependent check.
        let seed = "06C-D: seed isolated shared account"
        let preparation = Result {
            let store = MobileKeychainStore(service: MobileKeychainStore.shared.service, backend: backend)
            try store.saveData(sentinel, account: MobileKeychainStore.defaultAuthSessionAccount)
        }
        check(seed) { try preparation.get() }
        await runCoreIntegrationChecks(backend: backend, check: check, checkAsync: checkAsync)
        await runRework1Checks(
            backend: backend, sharedKeychainBeforeCoreIntegration: sentinel,
            check: check,
            checkAsync: checkAsync
        )
        await runFix2Checks(checkAsync: checkAsync)
        await runScrollChecks(checkAsync: checkAsync)
        await runDirectoryChecks(checkAsync: checkAsync)
        await runViewportScalingChecks(check: check, checkAsync: checkAsync)

        let controllerReport = await MobileTerminalSessionControllerTests.runAll(selected: selected)
        passed += controllerReport.passed
        passedNames.append(contentsOf: controllerReport.passedNames.map { "[06C-B] \($0)" })
        failures.append(contentsOf: controllerReport.failed.map { "[06C-B] \($0)" })
        return Report(passed: passed, passedNames: passedNames, failed: failures)
    }

    struct TestFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
#endif
