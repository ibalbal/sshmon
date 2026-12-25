#if DEBUG
import CoreGraphics
import Foundation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

/// Deterministic iOS Simulator verification suite for TERM-size-C (Part 2: writable TUI SGR mouse
/// press/drag/release payloads, scaled teardrop visual stem vs >=44pt touch frame, idempotent reveal,
/// post-presentation cursor-move reveal, cross-layout shrink reveal, suspended/rejected/written
/// multiline paste + alt-screen single-line paste reveal, caretRect/firstRect/hitTest accuracy,
/// VoiceOver pan sync, wired banner actions, and iPad 1210pt / iPhone 390pt / Split View 320pt).
extension MobileIOSFeatureVerificationSuite {
    /// Deterministic transport wrapper gating `writeImmediately` delivery so tests can inspect
    /// viewport state while delivery is in flight and separately resolve `.rejected(.notSent)` vs `.written`.
    private actor GatedImmediateWriteGate {
        private var armed = false
        private var arrived = false
        private var waiting: CheckedContinuation<Bool, Never>?
        private var arrivalWaiter: CheckedContinuation<Void, Never>?

        func arm() {
            armed = true
            arrived = false
        }

        func waitUntilArrived() async {
            if arrived { return }
            await withCheckedContinuation { cont in
                arrivalWaiter = cont
            }
        }

        func awaitDecisionIfArmed() async -> Bool? {
            guard armed else { return nil }
            armed = false
            arrived = true
            let waiter = arrivalWaiter
            arrivalWaiter = nil
            waiter?.resume()
            return await withCheckedContinuation { cont in
                waiting = cont
            }
        }

        func resolve(_ allowWrite: Bool) {
            let cont = waiting
            waiting = nil
            cont?.resume(returning: allowWrite)
        }
    }

    private final class GatedDeliveryTransport: TerminalPTYTransport {
        let inner: FakeTerminalPTYTransport
        let observer: MobileTerminalSessionControllerTests.WriteObserver
        let gate = GatedImmediateWriteGate()
        init(inner: FakeTerminalPTYTransport, observer: MobileTerminalSessionControllerTests.WriteObserver) {
            self.inner = inner
            self.observer = observer
        }
        var events: AsyncStream<AirTTYTerminalEvent> { inner.events }
        @discardableResult func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
            await inner.start(intent, permit: permit)
        }
        func write(_ data: Data, token: TerminalWriteToken) async {
            await inner.write(data, token: token)
            let snap = await inner.acceptedWrites
            await MainActor.run { observer.record(snap) }
        }
        func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool {
            if let decision = await gate.awaitDecisionIfArmed() {
                if !decision { return false }
            }
            let ok = await inner.writeImmediately(data, forSessionID: sessionID, token: token)
            let snap = await inner.acceptedWrites
            await MainActor.run { observer.record(snap) }
            return ok
        }
        func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool {
            await inner.claimControl(forSessionID: sessionID, expectedGeneration: expectedGeneration, expectedReplayLeg: expectedReplayLeg, expectedArbitrationEpoch: expectedArbitrationEpoch, size: size, isCurrent: isCurrent)
        }
        @discardableResult func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { await inner.resize(size, token: token) }
        func reconnectNow() async { await inner.reconnectNow() }
        func detach() async { await inner.detach() }
        func close() async { await inner.close() }
    }

    static func runViewportScalingUIChecks(
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        await checkAsync("TERM-size-C #4: Writable TUI SGR mouse payloads, teardrop stem+44pt target, idempotent/post-move/shrink/paste reveal, firstRect/hitTest & VoiceOver") {
            guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
                throw TestFailure("No UIWindowScene")
            }
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-c4-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let target = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.84", port: 22, username: "ops")
            let inner = FakeTerminalPTYTransport()
            let observer = MobileTerminalSessionControllerTests.WriteObserver()
            let gated = GatedDeliveryTransport(inner: inner, observer: observer)
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), windowRenderProvider: registry)
            let ctrl = MobileTerminalSessionController(
                title: "c4", subtitle: "ops@198.51.100.84", serverID: UUID(uuidString: target.serverID),
                target: target, credentialSource: nil, transport: gated, connectionEvents: nil,
                hostView: tv, appearanceStore: appearance, checkpoints: cp, checkpointing: nil,
                hostingResolver: MobileHostingResolver(target: target),
                platformAdapter: MobileTerminalSessionControllerTests.SpyPlatformAdapter()
            )

            let window = UIWindow(windowScene: windowScene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            let rootVC = UIViewController()
            rootVC.view.frame = window.bounds
            rootVC.view.addSubview(tv)
            window.rootViewController = rootVC
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            tv.layoutIfNeeded()

            try await connectLive(ctrl, transport: inner)
            await inner.inject(.outputSize(cols: 160, rows: 48, atOffset: 0))
            let numberedRows = (0..<40).map { idx in
                String(format: "L%02d ", idx) + String(repeating: "X", count: 151)
            }
            let payload = Data((numberedRows.joined(separator: "\r\n") + "\u{001B}[30;150H").utf8)
            var nextOffset = UInt64(payload.count)
            await inner.inject(.output(.init(bytes: payload, kind: .live, offsets: 0..<nextOffset, shellGeneration: 1)))

            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "presented 160x48 scaled snapshot") {
                guard let snap = tv.presentedSnapshot else { return false }
                return snap.layout.columns == 160 && snap.layout.viewportTransform.isScaled
            }

            // 1. Teardrop handles: >= 44x44pt touch target AND visual stem strictly matches scaled row height.
            ctrl.core.select(.range(TerminalSelectionRange(startRow: 2, startCol: 4, endRow: 2, endCol: 20)))
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "selection presented in snapshot") {
                tv.presentedSnapshot?.selection != nil
            }
            await ViewportDisplayTickBarrier.wait(frames: 2)
            let snap = try requireViewportValue(tv.presentedSnapshot, "presentedSnapshot")
            let rects = try requireViewportValue(snap.selectionHandleRects(), "selectionHandleRects")
            let expectedLayouts = MobileTerminalViewportGeometry.selectionHandleLayouts(startRect: rects.start, endRect: rects.end)
            let expStart = try requireViewportValue(expectedLayouts.start, "expectedStartLayout")
            let expEnd = try requireViewportValue(expectedLayouts.end, "expectedEndLayout")
            tv.setNeedsLayout(); tv.layoutIfNeeded()
            let startHandle = try requireViewportValue(tv.subviews.first { $0.accessibilityLabel == "选择起点手柄" }, "start handle")
            let endHandle = try requireViewportValue(tv.subviews.first { $0.accessibilityLabel == "选择终点手柄" }, "end handle")
            guard !startHandle.isHidden, !endHandle.isHidden,
                  startHandle.frame.width >= 44, startHandle.frame.height >= 44,
                  endHandle.frame.width >= 44, endHandle.frame.height >= 44,
                  abs(startHandle.frame.minY - CGFloat(expStart.touchFrame.y)) <= 1.0,
                  abs(endHandle.frame.minY - CGFloat(expEnd.touchFrame.y)) <= 1.0,
                  abs(expStart.stemRect.height - rects.start.height) <= 0.5,
                  expStart.stemRect.height < snap.layout.cellMetrics.heightPoints - 1.0 else {
                throw TestFailure("Scaled teardrop handle layout mismatch: start=\(startHandle.frame) expStart=\(expStart)")
            }
            ctrl.core.select(.clear)

            // 2. VoiceOver elements invalidate and update frames/visible rows after pan.
            let a11yBeforeEl = (tv.accessibilityElements as? [UIAccessibilityElement])?.first
            let a11yBeforeFrame = a11yBeforeEl?.accessibilityFrameInContainerSpace
            let a11yBeforeLabel = a11yBeforeEl?.accessibilityLabel
            _ = tv.adjustViewportPanOffset(deltaX: 60, deltaY: 45)
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "panned snapshot presented") {
                guard let pan = tv.presentedSnapshot?.layout.viewportTransform.panOffset else { return false }
                return pan.x >= 55 && pan.y >= 40
            }
            let a11yAfterEl = (tv.accessibilityElements as? [UIAccessibilityElement])?.first
            guard let beforeRect = a11yBeforeFrame, let afterRect = a11yAfterEl?.accessibilityFrameInContainerSpace,
                  (beforeRect != afterRect || a11yBeforeLabel != a11yAfterEl?.accessibilityLabel) else {
                throw TestFailure("VoiceOver elements must update after pan")
            }

            // 3. Repeated IME reveal BEFORE Metal presents next frame is 100% idempotent (zero overshoot).
            ctrl.resetViewportZoom()
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "reset pan presented") {
                (tv.presentedSnapshot?.layout.viewportTransform.panOffset.x ?? 1) < 1
            }
            tv.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0))
            let panAfterFirstReveal = ctrl.viewportTransform.panOffset
            tv.setMarkedText("中文输入", selectedRange: NSRange(location: 4, length: 0))
            let panAfterSecondReveal = ctrl.viewportTransform.panOffset
            guard panAfterFirstReveal.x > 100, panAfterFirstReveal.y > 0,
                  abs(panAfterSecondReveal.x - panAfterFirstReveal.x) <= 0.5,
                  abs(panAfterSecondReveal.y - panAfterFirstReveal.y) <= 0.5 else {
                throw TestFailure("Repeated reveal before GPU draw must be idempotent")
            }

            // 4. IME caretRect, firstRect, AND scaled hitTest agree within <= 1.0 pt at UIKit boundary.
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "IME preedit geometry presented") {
                tv.presentedSnapshot?.preeditGeometry != nil
            }
            let revealedSnap = try requireViewportValue(tv.presentedSnapshot, "revealedSnapshot")
            let preedit = try requireViewportValue(revealedSnap.preeditGeometry, "preeditGeometry")
            let caret = tv.caretRect(for: tv.endOfDocument)
            let markedRange = try requireViewportValue(tv.markedTextRange, "markedTextRange")
            let firstRect = tv.firstRect(for: markedRange)
            let expectedFirst = preedit.rect(forUTF16Range: 0..<preedit.text.utf16.count)
            let cellRect149 = try requireViewportValue(revealedSnap.characterRect(absoluteRow: 29, column: 149), "cellRect(29,149)")
            let hit149 = try requireViewportValue(
                revealedSnap.hitTest(point: TerminalPoint(x: cellRect149.minX + 1.0, y: cellRect149.minY + 1.0)),
                "hitTest(29,149)"
            )
            guard abs(caret.minX - CGFloat(preedit.insertionCaretRect.x)) <= 1.0,
                  abs(caret.minY - CGFloat(preedit.insertionCaretRect.y)) <= 1.0,
                  abs(firstRect.minX - CGFloat(expectedFirst.x)) <= 1.0,
                  abs(firstRect.minY - CGFloat(expectedFirst.y)) <= 1.0,
                  hit149.column == 149, hit149.absoluteRow == 29 else {
                throw TestFailure("IME caretRect/firstRect/hitTest mismatch")
            }
            tv.clearIMEComposition()

            // 5. P1 #1: Suspended multiline paste does NOT reveal before .written, rejected does NOT reveal, .written reveals ONCE.
            ctrl.resetViewportZoom()
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "reset pan before gated paste") {
                (tv.presentedSnapshot?.layout.viewportTransform.panOffset.x ?? 1) < 1
            }
            tv.requestPaste("line1\nline2")
            guard ctrl.pendingMultilinePaste != nil, ctrl.viewportTransform.panOffset.x < 1 else {
                throw TestFailure("Unconfirmed multiline paste must not reveal prematurely")
            }
            await gated.gate.arm()
            ctrl.confirmPendingMultilinePaste()
            await gated.gate.waitUntilArrived()
            guard ctrl.viewportTransform.panOffset.x < 1 else {
                throw TestFailure("Suspended multiline paste must NOT reveal before .written: pan=\(ctrl.viewportTransform.panOffset)")
            }
            await gated.gate.resolve(false) // .rejected(.notSent)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "rejected paste failure surfaced") {
                ctrl.pendingPresentationEvent != nil
            }
            guard ctrl.viewportTransform.panOffset.x < 1 else {
                throw TestFailure("Rejected multiline paste must NOT reveal: pan=\(ctrl.viewportTransform.panOffset)")
            }
            // Now test suspended -> .written reveals cleanly!
            tv.requestPaste("ok1\nok2")
            await gated.gate.arm()
            ctrl.confirmPendingMultilinePaste()
            await gated.gate.waitUntilArrived()
            guard ctrl.viewportTransform.panOffset.x < 1 else {
                throw TestFailure("Second suspended multiline paste must NOT reveal before .written")
            }
            await gated.gate.resolve(true) // .written
            try await MobileTerminalSessionControllerTests.waitUntil(description: "written multiline paste revealed cursor") {
                ctrl.viewportTransform.panOffset.x > 100
            }

            // 6. P1 #4 + R3 #2: Post-presentation reveal survives intermediate cursor-hide frame
            //    (hide -> present -> move+show -> present) and follows cursor to offscreen (row 30, col 150).
            let moveVisible = Data("\u{001B}[3;11H".utf8)
            await inner.inject(.output(.init(bytes: moveVisible, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(moveVisible.count)), shellGeneration: 1)))
            nextOffset += UInt64(moveVisible.count)
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "cursor moved to visible col 10") {
                tv.presentedSnapshot?.inputAnchor.col == 10 && tv.presentedSnapshot?.inputAnchor.isCursorVisible == true
            }
            ctrl.resetViewportZoom()
            tv.sendSpecialKey(.right)
            guard ctrl.viewportTransform.panOffset.x < 1 else {
                throw TestFailure("Visible cursor key input should keep pan at 0 before cursor moves")
            }
            let hideCursor = Data("\u{001B}[?25l".utf8)
            await inner.inject(.output(.init(bytes: hideCursor, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(hideCursor.count)), shellGeneration: 1)))
            nextOffset += UInt64(hideCursor.count)
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "intermediate hidden-cursor frame presented") {
                tv.presentedSnapshot?.inputAnchor.col == 10 && tv.presentedSnapshot?.inputAnchor.isCursorVisible == false
            }
            guard ctrl.viewportTransform.panOffset.x < 1 else {
                throw TestFailure("Cursor-hide presentation must not pan or clear pending reveal prematurely")
            }
            let moveOffscreen = Data("\u{001B}[30;150H\u{001B}[?25h".utf8)
            await inner.inject(.output(.init(bytes: moveOffscreen, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(moveOffscreen.count)), shellGeneration: 1)))
            nextOffset += UInt64(moveOffscreen.count)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "post-presentation reveal followed moved cursor after hide") {
                ctrl.viewportTransform.panOffset.x > 100 && ctrl.viewportTransform.panOffset.y > 0
            }

            // 7. P1 #2 + P2 #9: Alternate-screen single-line paste reveals cursor, AND writable 1-finger drag emits SGR press/drag/release payloads!
            let tuiMouseOn = Data("\u{001B}[?1049h\u{001B}[?1000h\u{001B}[?1002h\u{001B}[?1006h\u{001B}[30;150HMOUSE".utf8)
            await inner.inject(.output(.init(bytes: tuiMouseOn, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(tuiMouseOn.count)), shellGeneration: 1)))
            nextOffset += UInt64(tuiMouseOn.count)
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "writable alt-screen mouse snapshot presented") {
                ctrl.state.modes.alternateScreen && ctrl.state.modes.mouseReportingEnabled && tv.isRemoteMouseReportingActive
                    && tv.presentedSnapshot?.inputAnchor.col == 154
            }
            ctrl.resetViewportZoom()
            tv.requestPaste("single-line-tui-paste")
            guard ctrl.viewportTransform.panOffset.x > 100 else {
                throw TestFailure("Single-line paste in alternate screen must reveal offscreen cursor: pan=\(ctrl.viewportTransform.panOffset)")
            }

            let writesBeforeMouseDrag = observer.acceptedWrites.count
            let dragPt = CGPoint(x: 120, y: 80)
            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: dragPt, phase: .began)
            tv.handleCanvasPanStep(translation: CGPoint(x: 35, y: 2), velocity: .zero, location: CGPoint(x: 155, y: 82), phase: .changed)
            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: CGPoint(x: 155, y: 82), phase: .ended)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "writable 1-finger TUI drag emitted SGR press+drag+release") {
                let text = observer.acceptedWrites.dropFirst(writesBeforeMouseDrag).compactMap { String(data: $0, encoding: .utf8) }.joined()
                return text.contains("\u{001B}[<0;") && text.contains("\u{001B}[<32;") && text.contains("m")
            }

            // 8. P1 #3: Pre-presentation viewport shrink (780pt -> 390pt) reveals col 90 immediately against new 390pt clip.
            let exitAltAndMove90 = Data("\u{001B}[?1049l\u{001B}[3;91H".utf8)
            await inner.inject(.output(.init(bytes: exitAltAndMove90, kind: .live, offsets: nextOffset..<(nextOffset + UInt64(exitAltAndMove90.count)), shellGeneration: 1)))
            nextOffset += UInt64(exitAltAndMove90.count)
            tv.frame = CGRect(x: 0, y: 0, width: 780, height: 300)
            tv.setNeedsLayout(); tv.layoutIfNeeded()
            try await ViewportDisplayTickBarrier.waitUntil(timeout: .seconds(5), description: "wide 780pt snapshot with cursor at col 90") {
                guard let snap = tv.presentedSnapshot else { return false }
                return snap.inputAnchor.col == 90 && snap.layout.boundsWidthPoints >= 770
            }
            ctrl.resetViewportZoom()
            // Shrink to 390pt BEFORE Metal presents the shrunk snapshot, then immediately insertText -> must pan > 0!
            tv.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
            tv.setNeedsLayout(); tv.layoutIfNeeded()
            tv.insertText("a")
            guard ctrl.viewportTransform.panOffset.x > 0 else {
                throw TestFailure("Pre-presentation viewport shrink must reveal col 90 against new 390pt clip immediately")
            }

            await ctrl.detach()

            // 9. R3 P2 #3: Exact revealInsertionPointCount spy assertions (0 -> 0 -> 0 -> 1 on gated multiline paste).
            let spyInner = FakeTerminalPTYTransport()
            let spyObserver = MobileTerminalSessionControllerTests.WriteObserver()
            let spyGated = GatedDeliveryTransport(inner: spyInner, observer: spyObserver)
            let spyHost = MobileTerminalSessionControllerTests.FakeHostView()
            let spyCtrl = MobileTerminalSessionController(
                title: "c4-spy", subtitle: "ops@198.51.100.84", serverID: UUID(uuidString: target.serverID),
                target: target, credentialSource: nil, transport: spyGated, connectionEvents: nil,
                hostView: spyHost, appearanceStore: appearance, checkpoints: cp, checkpointing: nil,
                hostingResolver: MobileHostingResolver(target: target),
                platformAdapter: MobileTerminalSessionControllerTests.SpyPlatformAdapter()
            )
            try await connectLive(spyCtrl, transport: spyInner)
            await spyInner.inject(.outputSize(cols: 160, rows: 48, atOffset: 0))
            guard spyHost.revealInsertionPointCount == 0 else {
                throw TestFailure("Initial revealInsertionPointCount must be 0, got \(spyHost.revealInsertionPointCount)")
            }
            spyHost.eventReceiver?.hostView(spyHost, didRequestPaste: "line1\nline2")
            guard spyCtrl.pendingMultilinePaste != nil, spyHost.revealInsertionPointCount == 0 else {
                throw TestFailure("Unconfirmed multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
            }
            await spyGated.gate.arm()
            spyCtrl.confirmPendingMultilinePaste()
            await spyGated.gate.waitUntilArrived()
            guard spyHost.revealInsertionPointCount == 0 else {
                throw TestFailure("Suspended multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
            }
            await spyGated.gate.resolve(false)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "spy rejected paste surfaced") {
                spyCtrl.pendingPresentationEvent != nil
            }
            guard spyHost.revealInsertionPointCount == 0 else {
                throw TestFailure("Rejected multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
            }
            spyHost.eventReceiver?.hostView(spyHost, didRequestPaste: "ok1\nok2")
            await spyGated.gate.arm()
            spyCtrl.confirmPendingMultilinePaste()
            await spyGated.gate.waitUntilArrived()
            guard spyHost.revealInsertionPointCount == 0 else {
                throw TestFailure("Second suspended multiline paste must keep reveal count 0, got \(spyHost.revealInsertionPointCount)")
            }
            await spyGated.gate.resolve(true)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "spy written paste accepted") {
                spyObserver.acceptedWrites.count == 1 && spyHost.revealInsertionPointCount == 1
            }
            await ViewportDisplayTickBarrier.wait(frames: 2)
            guard spyHost.revealInsertionPointCount == 1 else {
                throw TestFailure("Confirmed multiline paste must reveal strictly once (count == 1), got \(spyHost.revealInsertionPointCount)")
            }
            await spyCtrl.detach()
        }

        await checkAsync("TERM-size-C #5: Banners, wired takeover/reset actions, iPad <= 72pt & narrow 390pt/320pt zero overflow") {
            let lan = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 3, peerService: .peer, observedAt: Date())
            let att = AirTTYTerminalAttachedInfo(
                sessionID: "c5-s", ptySessionID: "pty-c5", route: lan,
                resumed: false, replayFrom: 0, replayUntil: 0,
                shellGeneration: 1, replacedSession: false, accessScope: .owner
            )

            var obsState = TerminalSessionState()
            obsState.link = .attached(att)
            obsState.controlState = .init(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Pro (16-inch, M4 Max)")
            obsState.controlRole = .observer
            obsState.gridSize = TerminalSize(cols: 94, rows: 37)
            let obsDriver = RecoveryUISessionDriver(state: obsState, routeSource: .session(.init(route: lan, state: .connected)))
            obsDriver.currentCols = 48; obsDriver.currentRows = 24
            let obsPres = TerminalSessionHeaderPresentation.make(from: obsDriver)
            guard obsPres.status?.label == "远端尺寸 94×37（由 MacBook Pro (16-inch, M4 Max) 控制）",
                  obsPres.primaryAction == .requestControl, !obsPres.showsResetViewportZoom else {
                throw TestFailure("Observer mismatch banner mismatch: \(obsPres)")
            }

            obsState.controlState = .init(role: .observer, writeMode: "exclusive", controllerDeviceName: nil)
            obsDriver.state = obsState
            let obsAnonPres = TerminalSessionHeaderPresentation.make(from: obsDriver)
            guard obsAnonPres.status?.label == "远端尺寸 94×37（只读旁观）",
                  obsAnonPres.primaryAction == .requestControl else {
                throw TestFailure("Anonymous observer mismatch banner mismatch: \(obsAnonPres)")
            }

            var ctrlState = TerminalSessionState()
            ctrlState.link = .attached(att)
            ctrlState.controlState = .init(role: .controller, writeMode: "exclusive")
            ctrlState.controlRole = .controller
            ctrlState.gridSize = TerminalSize(cols: 94, rows: 37)
            let ctrlDriver = RecoveryUISessionDriver(state: ctrlState, routeSource: .session(.init(route: lan, state: .connected)))
            ctrlDriver.currentCols = 48; ctrlDriver.currentRows = 24
            let ctrlPres = TerminalSessionHeaderPresentation.make(from: ctrlDriver)
            guard ctrlPres.status?.label == "实际尺寸 94×37", ctrlPres.primaryAction == nil else {
                throw TestFailure("Constrained writable banner mismatch: \(ctrlPres)")
            }

            obsState.controlState = .init(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Pro (16-inch, M4 Max)")
            obsDriver.state = obsState
            obsDriver.isManualViewportScaleActive = true
            let zoomedPres = TerminalSessionHeaderPresentation.make(from: obsDriver)
            var takeoverInvoked = false
            var resetInvoked = false
            let headerBar = TerminalSessionHeaderBar(
                presentation: zoomedPres, sessionTitle: obsDriver.title, routeSource: obsDriver.routeSource,
                onRequestControl: { takeoverInvoked = true; Task { _ = await obsDriver.requestControl() } },
                onResetViewportZoom: { resetInvoked = true; obsDriver.resetViewportZoom() },
                onReconnectNow: {}, onReconnectAsNew: {},
                onOpenCheckpointDetail: {}, onDetach: {}, onRequestClose: {}, onRequestForget: {}
            )

            let ipadHost = UIHostingController(rootView: headerBar
                .environment(\.dynamicTypeSize, .large).environment(\.horizontalSizeClass, .regular))
            ipadHost.safeAreaRegions = []
            let ipadSize = ipadHost.sizeThatFits(in: CGSize(width: 1210, height: UIView.layoutFittingCompressedSize.height))
            guard ipadSize.height <= 72, ipadSize.width <= 1210.5 else {
                throw TestFailure("iPad header exceeded 72pt height or 1210pt width: \(ipadSize)")
            }

            for narrowWidth: CGFloat in [390, 320] {
                let narrowHost = UIHostingController(rootView: headerBar
                    .environment(\.dynamicTypeSize, .xxLarge).environment(\.horizontalSizeClass, .compact))
                narrowHost.safeAreaRegions = []
                let fitted = narrowHost.sizeThatFits(in: CGSize(width: narrowWidth, height: UIView.layoutFittingCompressedSize.height))
                guard fitted.width <= narrowWidth + 1.0, fitted.height > 44 else {
                    throw TestFailure("Compact header overflowed width \(narrowWidth)pt: fitted=\(fitted)")
                }
            }

            headerBar.performResetViewportZoomAction()
            headerBar.performTakeoverAction()
            try await MobileTerminalSessionControllerTests.waitUntil(description: "takeover action dispatched") {
                obsDriver.isRequestingControl
            }
            guard resetInvoked, takeoverInvoked,
                  obsDriver.resetViewportZoomCallCount == 1,
                  !obsDriver.isManualViewportScaleActive else {
                throw TestFailure("Header actions not properly wired: reset=\(resetInvoked) takeover=\(takeoverInvoked)")
            }
        }
    }
}
#endif
