#if DEBUG
import CoreGraphics
import Foundation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

/// Deterministic iOS Simulator verification suite for TERM-size-C (Part 1: auto-fit, manual pinch,
/// Cmd- 5pt floor preservation, read-only suppression, mounted zero-rebound across BOTH recognizer
/// ending orders, alt-screen partial pan + residual arrow forwarding preserving horizontal browsing,
/// and mounted `MobileFullScreenTerminalView` `TabView(.page)` arbitration).
extension MobileIOSFeatureVerificationSuite {
    @MainActor
    final class ViewportDisplayTickBarrier {
        private let cont: CheckedContinuation<Void, Error>
        private var ticks = 0
        private var predicate: (@MainActor () -> Bool)?
        private var deadline: ContinuousClock.Instant?
        private var description: String = ""
        private var finished = false

        private init(_ cont: CheckedContinuation<Void, Error>) { self.cont = cont }

        static func wait(frames: Int = 2) async {
            do {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let barrier = ViewportDisplayTickBarrier(cont)
                    barrier.ticks = max(1, frames)
                    let link = CADisplayLink(target: barrier, selector: #selector(tick(_:)))
                    link.add(to: .main, forMode: .common)
                }
            } catch {
                assertionFailure("Unconditional frame wait cannot throw: \(error)")
            }
        }

        static func waitUntil(
            timeout: Duration = .seconds(5),
            description: String,
            predicate: @escaping @MainActor () -> Bool
        ) async throws {
            if predicate() { return }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let barrier = ViewportDisplayTickBarrier(cont)
                barrier.predicate = predicate
                barrier.deadline = ContinuousClock().now + timeout
                barrier.description = description
                let link = CADisplayLink(target: barrier, selector: #selector(tick(_:)))
                link.add(to: .main, forMode: .common)
            }
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard !finished else { link.invalidate(); return }
            if let predicate {
                if predicate() {
                    finished = true; link.invalidate(); cont.resume(); return
                }
                if let deadline, ContinuousClock().now >= deadline {
                    finished = true; link.invalidate()
                    cont.resume(throwing: TestFailure("Timed out waiting for: \(description)"))
                }
                return
            }
            ticks -= 1
            if ticks <= 0 { finished = true; link.invalidate(); cont.resume() }
        }
    }

    static func requireViewportValue<T>(_ value: T?, _ label: String) throws -> T {
        guard let value else { throw TestFailure("Missing expected \(label)") }
        return value
    }

    static func runViewportScalingChecks(
        check: (String, @MainActor () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        _ = check

        await checkAsync("TERM-size-C #1: Auto-fit 9pt readable floor, small-grid top-left alignment & reactive view resize") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-c1-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let (ctrl, tv, tr, _) = makeSuiteController(
                registry: registry, appearance: appearance, checkpoints: cp,
                frame: CGRect(x: 0, y: 0, width: 390, height: 300)
            )
            ctrl.start()
            let route = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            await tr.inject(.attached(.init(
                sessionID: "c1-s", ptySessionID: "pty-c1", route: route,
                resumed: false, replayFrom: 0, replayUntil: 0,
                shellGeneration: 1, replacedSession: false, accessScope: .owner
            )))
            await tr.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac Studio")))
            await tr.inject(.outputSize(cols: 160, rows: 48, atOffset: 0))
            let sample = Data("desktop-160x48\r\n".utf8)
            await tr.inject(.output(.init(bytes: sample, kind: .live, offsets: 0..<UInt64(sample.count), shellGeneration: 1)))

            try await MobileTerminalSessionControllerTests.waitUntil(description: "remote 160x48 gridSize projected") {
                ctrl.remoteGridSize == TerminalSize(cols: 160, rows: 48)
            }
            let expectedMinScale = 9.0 / Double(ctrl.effectiveFontSize)
            guard ctrl.hasViewportSizeMismatch,
                  ctrl.localViewportCapacity != ctrl.remoteGridSize,
                  abs(ctrl.viewportTransform.scale - expectedMinScale) <= 0.02,
                  ctrl.viewportTransform.canPanHorizontally,
                  ctrl.viewportTransform.canPanVertically,
                  tv.viewportTransform == ctrl.viewportTransform else {
                throw TestFailure("Expected 9pt floor scaling & 2D pan for 160x48: tf=\(ctrl.viewportTransform)")
            }

            await tr.inject(.outputSize(cols: 24, rows: 8, atOffset: UInt64(sample.count)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "small 24x8 grid fits 1:1") {
                ctrl.remoteGridSize == TerminalSize(cols: 24, rows: 8)
                    && abs(ctrl.viewportTransform.scale - 1.0) <= 1e-4
                    && !ctrl.viewportTransform.canPan
            }
            guard ctrl.viewportTransform.panOffset == .zero else {
                throw TestFailure("Small grid must be top-left aligned with zero pan: \(ctrl.viewportTransform)")
            }

            let capBeforeResize = ctrl.localViewportCapacity
            tv.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
            tv.setNeedsLayout()
            tv.layoutIfNeeded()
            guard ctrl.localViewportCapacity.cols > capBeforeResize.cols,
                  ctrl.localViewportCapacity.rows > capBeforeResize.rows else {
                throw TestFailure("Local view resize did not update localViewportCapacity: before=\(capBeforeResize) after=\(ctrl.localViewportCapacity)")
            }
            await ctrl.detach()
        }

        await checkAsync("TERM-size-C #2: Pinch manual scale to 5pt, anchor invariance, Cmd- floor normalization, cancel & zero remote resize") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-c2-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let (ctrl, tv, tr, _) = makeSuiteController(
                registry: registry, appearance: appearance, checkpoints: cp,
                frame: CGRect(x: 0, y: 0, width: 390, height: 300)
            )
            ctrl.start()
            let route = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            await tr.inject(.attached(.init(
                sessionID: "c2-s", ptySessionID: "pty-c2", route: route,
                resumed: false, replayFrom: 0, replayUntil: 0,
                shellGeneration: 1, replacedSession: false, accessScope: .owner
            )))
            await tr.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac Studio")))
            await tr.inject(.outputSize(cols: 160, rows: 48, atOffset: 0))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "160x48 scaled ready") {
                ctrl.remoteGridSize == TerminalSize(cols: 160, rows: 48) && ctrl.viewportTransform.canPanHorizontally
            }

            let autoFitScale = ctrl.viewportTransform.scale
            let initialResizeCount = await tr.calls.filter { if case .resize = $0 { return true }; return false }.count
            _ = tv.adjustViewportPanOffset(deltaX: 140, deltaY: 90)
            let startTF = ctrl.viewportTransform
            let anchor = CGPoint(x: 180, y: 120)
            let anchorPt = TerminalPoint(x: Double(anchor.x), y: Double(anchor.y))
            let startGridAnchor = startTF.viewToGrid(anchorPt)

            tv.handlePinchStep(scale: 1.0, location: anchor, phase: .began)
            tv.handlePinchStep(scale: 0.72, location: anchor, phase: .changed)
            let zoomedTF = ctrl.viewportTransform
            let mappedAnchor = zoomedTF.gridToView(startGridAnchor)
            let minManual = 5.0 / Double(ctrl.effectiveFontSize)
            guard ctrl.isManualViewportScaleActive,
                  zoomedTF.scale < autoFitScale - 0.01,
                  zoomedTF.scale >= minManual - 1e-4,
                  abs(mappedAnchor.x - anchorPt.x) <= 1.0,
                  abs(mappedAnchor.y - anchorPt.y) <= 1.0 else {
                throw TestFailure("Pinch manual scale or anchor invariant failed: tf=\(zoomedTF) mapped=\(mappedAnchor)")
            }

            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .changed)
            let flooredTF = ctrl.viewportTransform
            guard abs(flooredTF.scale - minManual) <= 1e-4,
                  flooredTF.panOffset.x >= 0, flooredTF.panOffset.x <= flooredTF.maxPanOffset.x + 1e-4,
                  flooredTF.panOffset.y >= 0, flooredTF.panOffset.y <= flooredTF.maxPanOffset.y + 1e-4 else {
                throw TestFailure("Expected 5pt manual floor \(minManual) with clamped pan, got \(flooredTF)")
            }

            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .cancelled)
            guard !ctrl.isManualViewportScaleActive,
                  abs(ctrl.viewportTransform.scale - startTF.scale) <= 1e-4,
                  abs(ctrl.viewportTransform.panOffset.x - startTF.panOffset.x) <= 0.5,
                  abs(ctrl.viewportTransform.panOffset.y - startTF.panOffset.y) <= 0.5 else {
                throw TestFailure("Pinch cancel must restore start state: got=\(ctrl.viewportTransform) expected=\(startTF)")
            }

            // Set 16pt font, pinch to 5pt floor, then Cmd- down to 12pt and await config commit -> >= 5.0pt & zero resize!
            ctrl.adjustFontSize(by: 3.0)
            tv.handlePinchStep(scale: 1.0, location: anchor, phase: .began)
            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .changed)
            tv.handlePinchStep(scale: 0.1, location: anchor, phase: .ended)
            for _ in 0..<4 { ctrl.adjustFontSize(by: -1.0) }
            _ = await ctrl.applyCurrentConfiguration()
            let effectiveDisplayPt = ctrl.viewportTransform.scale * Double(ctrl.effectiveFontSize)
            let afterResizeCount = await tr.calls.filter { if case .resize = $0 { return true }; return false }.count
            guard ctrl.isManualViewportScaleActive,
                  effectiveDisplayPt >= 5.0 - 0.02,
                  afterResizeCount == initialResizeCount else {
                throw TestFailure("Cmd- violated 5pt floor (\(effectiveDisplayPt)pt) or sent remote resize (\(initialResizeCount)->\(afterResizeCount))")
            }

            ctrl.resetFontSize()
            guard !ctrl.isManualViewportScaleActive,
                  abs(ctrl.viewportTransform.scale - autoFitScale) <= 0.02,
                  ctrl.viewportTransform.panOffset == .zero else {
                throw TestFailure("resetFontSize/resetViewportZoom failed: active=\(ctrl.isManualViewportScaleActive) tf=\(ctrl.viewportTransform)")
            }
            await ctrl.detach()
        }

        await checkAsync("TERM-size-C #3: Mounted zero-rebound (both ending orders), alt-screen partial pan + residual preserving horizontal pan & mounted TabView(.page)") {
            guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
                throw TestFailure("No UIWindowScene")
            }
            let appearance = TerminalAppearanceStore.makeIsolated()
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-c3-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cp = TerminalCheckpointStore(directory: cpDir)

            let (ctrl, tv, tr, observer) = makeSuiteController(
                registry: registry, appearance: appearance, checkpoints: cp,
                frame: CGRect(x: 0, y: 0, width: 390, height: 300)
            )
            // Mount view in a real UIWindow so CADisplayLink kinetic inertia is live (not bypassed by window == nil).
            let window = UIWindow(windowScene: windowScene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            let rootVC = UIViewController()
            rootVC.view.frame = window.bounds
            rootVC.view.addSubview(tv)
            window.rootViewController = rootVC
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            tv.layoutIfNeeded()

            ctrl.start()
            let route = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            await tr.inject(.attached(.init(
                sessionID: "c3-s", ptySessionID: "pty-c3", route: route,
                resumed: false, replayFrom: 0, replayUntil: 0,
                shellGeneration: 1, replacedSession: false, accessScope: .owner
            )))
            await tr.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac Studio")))
            await tr.inject(.outputSize(cols: 160, rows: 48, atOffset: 0))
            let tuiInit = Data("\u{001B}[?1049h\u{001B}[?1000h\u{001B}[?1002h\u{001B}[?1006h\u{001B}[30;150HTUI".utf8)
            await tr.inject(.output(.init(bytes: tuiInit, kind: .live, offsets: 0..<UInt64(tuiInit.count), shellGeneration: 1)))

            try await MobileTerminalSessionControllerTests.waitUntil(description: "observer TUI mouse modes active") {
                ctrl.state.modes.alternateScreen && ctrl.state.modes.mouseReportingEnabled && ctrl.viewportTransform.canPanHorizontally
            }
            guard !tv.isRemoteMouseReportingActive else {
                throw TestFailure("Read-only observer must never activate remote mouse reporting")
            }

            let touchPt = CGPoint(x: 150, y: 120)
            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: touchPt, phase: .began)
            tv.handleCanvasPanStep(translation: CGPoint(x: -70, y: -25), velocity: .zero, location: touchPt, phase: .changed)
            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: touchPt, phase: .ended)
            guard ctrl.viewportTransform.panOffset.x > 40, observer.acceptedWrites.isEmpty else {
                throw TestFailure("Read-only observer drag must pan locally with zero remote writes")
            }

            // Promote to writable controller; test BOTH recognizer ending orders on mounted window (zero rebound).
            await tr.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "promoted to writable controller") {
                ctrl.state.canWrite && tv.isRemoteMouseReportingActive
            }
            ctrl.resetViewportZoom()
            let writesBeforeTwoFinger = observer.acceptedWrites.count
            let pinchAnchor = CGPoint(x: 180, y: 120)

            // Order A: pinch ends BEFORE 2-finger pan ends with fast velocity (-600 pt/s).
            tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
            guard ctrl.blocksOuterHorizontalPaging,
                  !ctrl.shouldAllowOuterHorizontalPaging(translationX: 40, velocityX: 200) else {
                throw TestFailure("Two-finger pan must block outer paging even at left edge")
            }
            tv.handleTwoFingerPanStep(translation: CGPoint(x: -90, y: -35), velocity: .zero, pinchScale: 1.03, phase: .changed)
            let panAfterTwoFinger = ctrl.viewportTransform.panOffset
            guard panAfterTwoFinger.x >= 80, panAfterTwoFinger.y >= 25,
                  observer.acceptedWrites.count == writesBeforeTwoFinger else {
                throw TestFailure("Writable TUI 2-finger pan must pan locally with zero mouse writes")
            }
            tv.handlePinchStep(scale: 1.0, location: pinchAnchor, phase: .began)
            tv.handlePinchStep(scale: 0.85, location: pinchAnchor, phase: .changed)
            let panAfterPinchA = ctrl.viewportTransform.panOffset
            tv.handleTwoFingerPanStep(translation: CGPoint(x: -40, y: -20), velocity: .zero, pinchScale: 0.85, phase: .changed)
            guard ctrl.viewportTransform.panOffset == panAfterPinchA else {
                throw TestFailure("Two-finger pan must yield once pinch crosses 0.08")
            }
            tv.handlePinchStep(scale: 0.85, location: pinchAnchor, phase: .ended)
            guard ctrl.blocksOuterHorizontalPaging else {
                throw TestFailure("Two-finger pan still active after pinch end must keep blocking outer paging")
            }
            tv.handleTwoFingerPanStep(translation: CGPoint(x: -30, y: 0), velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .changed)
            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .ended)
            await ViewportDisplayTickBarrier.wait(frames: 4)
            guard ctrl.viewportTransform.panOffset == panAfterPinchA else {
                throw TestFailure("Order A: pan ending after pinch must NOT drift/start inertia on mounted window")
            }

            // Order B: 2-finger pan ends BEFORE pinch ends (with fast velocity -600 pt/s).
            tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
            tv.handlePinchStep(scale: 1.0, location: pinchAnchor, phase: .began)
            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .changed)
            let panAfterPinchB = ctrl.viewportTransform.panOffset
            tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 0.90, phase: .ended)
            tv.handlePinchStep(scale: 0.90, location: pinchAnchor, phase: .ended)
            await ViewportDisplayTickBarrier.wait(frames: 4)
            guard ctrl.viewportTransform.panOffset == panAfterPinchB else {
                throw TestFailure("Order B: pan ending before pinch must NOT drift/start inertia on mounted window")
            }

            // R4 P1: Simultaneous subthreshold pinch+pan with moving centroid must NOT double-apply
            // translation and must be callback-order independent across subthreshold -> threshold -> cancel.
            var orderResults: [(sub: TerminalViewportTransform, crossed: TerminalViewportTransform, cancelled: TerminalViewportTransform)] = []
            for pinchFirst in [false, true] {
                ctrl.resetViewportZoom()
                _ = tv.adjustViewportPanOffset(deltaX: 100, deltaY: 40)
                let basePan = ctrl.viewportTransform.panOffset
                let c0 = CGPoint(x: 200, y: 120), c1 = CGPoint(x: 180, y: 120), c2 = CGPoint(x: 170, y: 120)
                if pinchFirst {
                    tv.handlePinchStep(scale: 1.0, location: c0, phase: .began)
                    tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
                    tv.handlePinchStep(scale: 1.03, location: c1, phase: .changed)
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -20, y: 0), velocity: .zero, pinchScale: 1.03, phase: .changed)
                } else {
                    tv.handleTwoFingerPanStep(translation: .zero, velocity: .zero, pinchScale: 1.0, phase: .began)
                    tv.handlePinchStep(scale: 1.0, location: c0, phase: .began)
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -20, y: 0), velocity: .zero, pinchScale: 1.03, phase: .changed)
                    tv.handlePinchStep(scale: 1.03, location: c1, phase: .changed)
                }
                let subTF = ctrl.viewportTransform
                let gridUnderC1 = subTF.viewToGrid(TerminalPoint(x: Double(c1.x), y: Double(c1.y)))
                guard abs(subTF.panOffset.x - (basePan.x + 20)) <= 0.5, !ctrl.isManualViewportScaleActive else {
                    throw TestFailure("Subthreshold gesture double-applied or zoomed (pinchFirst=\(pinchFirst)): \(subTF)")
                }
                if pinchFirst {
                    tv.handlePinchStep(scale: 0.85, location: c2, phase: .changed)
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -10, y: 0), velocity: .zero, pinchScale: 0.85, phase: .changed)
                } else {
                    tv.handleTwoFingerPanStep(translation: CGPoint(x: -10, y: 0), velocity: .zero, pinchScale: 0.85, phase: .changed)
                    tv.handlePinchStep(scale: 0.85, location: c2, phase: .changed)
                }
                let crossedTF = ctrl.viewportTransform
                let mappedC1 = crossedTF.gridToView(gridUnderC1)
                guard ctrl.isManualViewportScaleActive, crossedTF.scale < subTF.scale - 0.05,
                      abs(mappedC1.x - Double(c2.x)) <= 0.5, abs(mappedC1.y - Double(c2.y)) <= 0.5 else {
                    throw TestFailure("Threshold crossing slipped anchor or failed pinch (pinchFirst=\(pinchFirst)): mapped=\(mappedC1) tf=\(crossedTF)")
                }
                tv.handlePinchStep(scale: 0.85, location: c2, phase: .cancelled)
                tv.handleTwoFingerPanStep(translation: .zero, velocity: CGPoint(x: -600, y: 0), pinchScale: 1.0, phase: .ended)
                let cancelledTF = ctrl.viewportTransform
                guard !ctrl.isManualViewportScaleActive, cancelledTF == subTF else {
                    throw TestFailure("Pinch cancel must restore pre-pinch state (pinchFirst=\(pinchFirst)): \(cancelledTF) vs \(subTF)")
                }
                orderResults.append((subTF, crossedTF, cancelledTF))
            }
            guard orderResults[0].sub == orderResults[1].sub,
                  orderResults[0].crossed == orderResults[1].crossed,
                  orderResults[0].cancelled == orderResults[1].cancelled else {
                throw TestFailure("Simultaneous pinch/pan must be callback-order independent: \(orderResults)")
            }

            // P1 #3 + #4: Writable alt-screen (mouse OFF) from NON-ZERO pan (120, 30): first consumes panY partially
            // with zero arrow writes, then consumes remaining panY + sends arrow-up while preserving panOffset.x == 120!
            let mouseOff = Data("\u{001B}[?1000l\u{001B}[?1002l\u{001B}[?1006l".utf8)
            await tr.inject(.output(.init(bytes: mouseOff, kind: .live, offsets: UInt64(tuiInit.count)..<UInt64(tuiInit.count + mouseOff.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "mouse reporting disabled on alt-screen") {
                !ctrl.state.modes.mouseReportingEnabled && ctrl.state.modes.alternateScreen
            }
            ctrl.resetViewportZoom()
            _ = tv.adjustViewportPanOffset(deltaX: 120, deltaY: 30)
            let startAltPan = ctrl.viewportTransform.panOffset
            let writesBeforeAltScroll = observer.acceptedWrites.count
            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: touchPt, phase: .began)
            // Step 1: drag down +20pt consumes panOffset.y (30 -> 10), zero residual arrow writes.
            tv.handleCanvasPanStep(translation: CGPoint(x: 0, y: 20), velocity: .zero, location: touchPt, phase: .changed)
            let midAltPan = ctrl.viewportTransform.panOffset
            guard abs(midAltPan.y - (startAltPan.y - 20)) <= 1.0,
                  abs(midAltPan.x - startAltPan.x) <= 0.5,
                  observer.acceptedWrites.count == writesBeforeAltScroll else {
                throw TestFailure("Partial vertical pan must consume panY before emitting arrows: mid=\(midAltPan)")
            }
            // Step 2: drag down +60pt consumes remaining 10pt to panY==0 and forwards residual as arrow-up WITHOUT moving panOffset.x!
            tv.handleCanvasPanStep(translation: CGPoint(x: 0, y: 60), velocity: .zero, location: touchPt, phase: .changed)
            tv.handleCanvasPanStep(translation: .zero, velocity: .zero, location: touchPt, phase: .ended)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "alt-screen vertical residual sent arrow key") {
                observer.acceptedWrites.count > writesBeforeAltScroll
            }
            let altWritesText = observer.acceptedWrites.dropFirst(writesBeforeAltScroll).compactMap { String(data: $0, encoding: .utf8) }.joined()
            guard ctrl.viewportTransform.panOffset.y <= 0.5,
                  abs(ctrl.viewportTransform.panOffset.x - startAltPan.x) <= 0.5,
                  (altWritesText.contains("\u{001B}[A") || altWritesText.contains("\u{001B}OA")) else {
                throw TestFailure("Alt-screen residual must send arrow-up while preserving horizontal panOffset.x: pan=\(ctrl.viewportTransform.panOffset) writes=\(altWritesText.debugDescription)")
            }

            // Edge vs mid-canvas paging arbitration + mounted compact MobileFullScreenTerminalView TabView(.page).
            guard ctrl.blocksOuterHorizontalPaging,
                  !ctrl.shouldAllowOuterHorizontalPaging(translationX: 40, velocityX: 200),
                  !ctrl.shouldAllowOuterHorizontalPaging(translationX: -40, velocityX: -200) else {
                throw TestFailure("Mid-canvas horizontal pan must block outer paging")
            }
            ctrl.resetViewportZoom()
            guard !ctrl.blocksOuterHorizontalPaging,
                  ctrl.shouldAllowOuterHorizontalPaging(translationX: 30, velocityX: 150),
                  !ctrl.shouldAllowOuterHorizontalPaging(translationX: -30, velocityX: -150) else {
                throw TestFailure("Left edge must allow outward right swipe and block inward left swipe")
            }
            _ = tv.adjustViewportPanOffset(deltaX: ctrl.viewportTransform.maxPanOffset.x + 100, deltaY: 0)
            guard !ctrl.blocksOuterHorizontalPaging,
                  ctrl.shouldAllowOuterHorizontalPaging(translationX: -30, velocityX: -150),
                  !ctrl.shouldAllowOuterHorizontalPaging(translationX: 30, velocityX: 150) else {
                throw TestFailure("Right edge must allow outward left swipe and block inward right swipe")
            }

            // Mount real MobileFullScreenTerminalView with 2 tabs in compact width to verify live TabView(.page) .scrollDisabled wiring.
            let layoutDir = cpDir.appendingPathComponent("layout", isDirectory: true)
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: layoutDir)
            let model = MobileAppModel(
                autoBootstrap: false,
                terminalAppearanceStore: appearance,
                terminalCheckpointStore: cp,
                terminalLayoutStore: layoutStore,
                authKeychainStore: MobileKeychainStore(service: "com.airtty.ios.test.c3.paging", backend: IsolatedMemoryKeychainBackend())
            )
            let store = model.terminalStore
            let s1 = MobileTerminalSessionController.makePreviewSession(
                title: "tab-1", linkKind: .observer(controllerName: "Mac Studio"), cols: 160, rows: 48,
                sampleOutput: "oversized\r\n", hostView: MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), windowRenderProvider: model.windowRenderRegistry),
                appearanceStore: appearance, checkpoints: cp
            )
            let s2 = MobileTerminalSessionController.makePreviewSession(
                title: "tab-2", linkKind: .connected, cols: 48, rows: 24,
                sampleOutput: "second\r\n", hostView: MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), windowRenderProvider: model.windowRenderRegistry),
                appearanceStore: appearance, checkpoints: cp
            )
            store.registerSession(s1, select: true, presentWorkspace: true)
            store.registerSession(s2, select: false, presentWorkspace: true)
            let pageHost = UIHostingController(
                rootView: MobileFullScreenTerminalView()
                    .environment(model).environment(model.terminalStore).environment(model.authStore)
                    .environment(model.fleetStore).environment(model.alertStore).environment(model.cockpitStore)
                    .environment(model.orchestrationStore).environment(model.ecosystemStore)
                    .environment(\.horizontalSizeClass, .compact)
            )
            window.rootViewController = pageHost
            pageHost.view.frame = window.bounds
            pageHost.view.layoutIfNeeded()
            await ViewportDisplayTickBarrier.wait(frames: 2)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "mounted TabView page 160x48 scaled") {
                s1.viewportTransform.canPanHorizontally
            }
            func findPagingScrollView(in view: UIView) -> UIScrollView? {
                if let sv = view as? UIScrollView, sv.isPagingEnabled { return sv }
                for sub in view.subviews {
                    if let found = findPagingScrollView(in: sub) { return found }
                }
                return nil
            }
            let tv1 = try requireViewportValue(s1.hostView as? MobileTerminalView, "mounted MobileTerminalView in TabView(.page)")
            let pagingScrollView = try requireViewportValue(findPagingScrollView(in: pageHost.view), "TabView(.page) UIScrollView")
            let panRecognizers = (tv1.gestureRecognizers ?? []).compactMap { $0 as? UIPanGestureRecognizer }
            let oneFingerPan = try requireViewportValue(panRecognizers.first { $0.maximumNumberOfTouches == 1 }, "1-finger canvasPanGesture")
            let twoFingerPan = try requireViewportValue(panRecognizers.first { $0.minimumNumberOfTouches == 2 }, "2-finger panGesture")
            guard tv1.isDescendant(of: pagingScrollView),
                  tv1.gestureRecognizer(oneFingerPan, shouldBeRequiredToFailBy: pagingScrollView.panGestureRecognizer),
                  tv1.gestureRecognizer(twoFingerPan, shouldBeRequiredToFailBy: pagingScrollView.panGestureRecognizer),
                  !s1.blocksOuterHorizontalPaging else {
                throw TestFailure("Mounted TabView(.page) must wire failure requirement against ancestor paging panGestureRecognizer")
            }
            _ = tv1.adjustViewportPanOffset(deltaX: 80, deltaY: 0)
            await ViewportDisplayTickBarrier.wait(frames: 2)
            guard s1.blocksOuterHorizontalPaging,
                  !s1.shouldAllowOuterHorizontalPaging(translationX: 40, velocityX: 150),
                  !s1.shouldAllowOuterHorizontalPaging(translationX: -40, velocityX: -150) else {
                throw TestFailure("Mounted TabView(.page) must block outer paging mid-canvas: blocks=\(s1.blocksOuterHorizontalPaging) pan=\(s1.viewportTransform.panOffset)")
            }
            await s1.detach()
            await s2.detach()
            await ctrl.detach()
        }

        await runViewportScalingUIChecks(checkAsync: checkAsync)
    }
}
#endif
