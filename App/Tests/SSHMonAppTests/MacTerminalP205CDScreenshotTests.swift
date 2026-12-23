import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonShared

/// Opt-in visual evidence capture harness for P2-05C-D (`docs/refactor/phase-2-evidence/p2-05c-d/`).
/// Activated only when `AIRTTY_CAPTURE_P205CD_DIR` is set; normal test runs return immediately.
@MainActor
final class MacTerminalP205CDScreenshotTests: XCTestCase {
    private let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 9, observedAt: Date())

    func testCaptureP205CDExperienceEvidenceWhenRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["AIRTTY_CAPTURE_P205CD_DIR"],
              !outputDir.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let servers = [
            ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "ops", peerNodeID: "peer-prod", isPeerSelfHost: true),
            ServerDefinition(name: "gpu-build-02", host: "203.0.113.11", username: "ci"),
            ServerDefinition(name: "staging-web", host: "203.0.113.14", username: "dev")
        ]
        let demoModel = AppModel(isDemo: true, initialServers: servers)
        demoModel.meshController.status.loggedIn = true
        demoModel.meshController.status.signalConnected = true
        demoModel.meshController.status.user = MeshUserInfo(id: "u-evidence", username: "ops")
        let termSession = try XCTUnwrap(demoModel.createAdditionalTerminalSession(for: servers[0].id))
        termSession.showPreview()
        termSession.tabState.remoteDirectory = "/srv/airtty"
        termSession.tabState.activeCommand = "cargo test --release"
        termSession.tabState.activityState = .runningCommand
        termSession.core?.send(.text("\r\n\u{1b}[1;36mops@prod-api-01\u{1b}[0m:\u{1b}[34m/srv/airtty\u{1b}[0m$ cargo test --release\r\n"))
        termSession.core?.send(.text("\u{1b}[32mtest\u{1b}[0m terminal::cold_restore::five_sessions_10k ... \u{1b}[32mok\u{1b}[0m\r\n"))
        termSession.core?.send(.text("\u{1b}[32mtest\u{1b}[0m terminal::confirm_target::bound_forget ... \u{1b}[32mok\u{1b}[0m\r\n"))
        _ = termSession.splitRight()

        let state = WorkbenchState(app: demoModel.workbenchApp)
        state.sidebarVisible = true
        state.companionVisible = false
        state.selectedNodeID = servers[0].id
        state.selectedSessionID = termSession.id
        demoModel.setActiveTerminalTab(termSession.id)

        // 1. Dark Workbench with Split Panes (quiet normal chrome).
        try renderSwiftUI(
            WorkbenchRootView(model: demoModel, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 1200, height: 740),
            appearance: .darkAqua,
            model: demoModel,
            to: outURL.appendingPathComponent("01-dark-workbench-split.png")
        )

        // 2. Light Workbench (light appearance symmetry).
        try renderSwiftUI(
            WorkbenchRootView(model: demoModel, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 1200, height: 740),
            appearance: .aqua,
            model: demoModel,
            to: outURL.appendingPathComponent("02-light-workbench.png")
        )
        await demoModel.shutdown()

        // 3 & 4. Real TerminalSessionCore states for TerminalSessionStatusBanner gallery (Dark + Light).
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-p205cd-shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: stateDir.path) {
                    try FileManager.default.removeItem(at: stateDir)
                }
            } catch {
                XCTFail("Failed to remove temp screenshot dir: \(error)")
            }
        }

        let service = FakeConnectionService(defaultRoute: route)
        let appearanceSuite = "com.airtty.tests.p205cd.shots.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: appearanceSuite))
        defer { defaults.removePersistentDomain(forName: appearanceSuite) }
        let appearanceStore = TerminalAppearanceStore(defaults: defaults)

        // Observer Read-Only session
        let observerStore = TerminalCheckpointStore(directory: stateDir.appendingPathComponent("obs", isDirectory: true))
        let observerLogin = try XCTUnwrap(observerStore.signIn(account: "https://mesh.airtty.test|u1"))
        let observerSession = SSHTerminalSession(
            server: servers[0], isDemo: false, connectionService: service,
            appearanceStore: appearanceStore, checkpoints: observerStore,
            checkpointingProvider: { TerminalCheckpointContext(login: observerLogin, hostNodeID: "mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        observerSession.shellIntegrationAutoInject = false
        let obsHandle = try await openAirTTYTestTerminal(observerSession, using: service, route: route)
        obsHandle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .observer,
            writeMode: "read-only",
            controllerDeviceName: "iPad Pro",
            controlLease: nil
        )))
        try await waitForAirTTYTerminalState("observer active") { observerSession.isObserverReadOnly }

        // History-Only session
        let histStore = TerminalCheckpointStore(directory: stateDir.appendingPathComponent("hist", isDirectory: true))
        let histLogin = try XCTUnwrap(histStore.signIn(account: "https://mesh.airtty.test|u1"))
        let histSeedSession = SSHTerminalSession(
            server: servers[1], isDemo: false, connectionService: service,
            appearanceStore: appearanceStore, checkpoints: histStore,
            checkpointingProvider: { TerminalCheckpointContext(login: histLogin, hostNodeID: "mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        histSeedSession.shellIntegrationAutoInject = false
        let histHandle = try await openAirTTYTestTerminal(histSeedSession, using: service, route: route)
        histHandle.emitOutput("last-session-output-line\r\n")
        _ = try await waitForAirTTYTerminalOutput(histSeedSession, containing: "last-session-output-line")
        await histSeedSession.core?.saveCheckpoint()
        await histSeedSession.detach()
        let histReads = try await histStore.all(for: histLogin)
        let histRead = try XCTUnwrap(histReads.first)
        let historySession = SSHTerminalSession(
            id: histSeedSession.id, server: servers[1], isDemo: false, connectionService: service,
            appearanceStore: appearanceStore, checkpoints: histStore,
            checkpointingProvider: { TerminalCheckpointContext(login: histLogin, hostNodeID: "mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        historySession.shellIntegrationAutoInject = false
        historySession.startRestored(read: histRead, intent: .new, restorationMode: .historyOnly)
        try await waitForAirTTYTerminalState("historyOnly active") { historySession.isHistoryOnly }

        // Checkpoint failure + Sensitive policy + Lifecycle notices
        let tinyStore = TerminalCheckpointStore(directory: stateDir.appendingPathComponent("tiny", isDirectory: true), capacity: 64)
        let tinyLogin = try XCTUnwrap(tinyStore.signIn(account: "https://mesh.airtty.test|u1"))
        let failSession = SSHTerminalSession(
            server: servers[2], isDemo: false, connectionService: service,
            appearanceStore: appearanceStore, checkpoints: tinyStore,
            checkpointingProvider: { TerminalCheckpointContext(login: tinyLogin, hostNodeID: "mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        failSession.shellIntegrationAutoInject = false
        let failHandle = try await openAirTTYTestTerminal(failSession, using: service, route: route)
        failHandle.emitOutput(String(repeating: "checkpoint-overflow-", count: 24) + "\r\n")
        _ = try await waitForAirTTYTerminalOutput(failSession, containing: "checkpoint-overflow-")
        await failSession.core?.saveCheckpoint()
        try await waitForAirTTYTerminalState("capacity failure active") { failSession.checkpointStatus.failure == .capacityExceeded }

        let targetChangedSession = SSHTerminalSession(
            server: servers[2], isDemo: false, connectionService: service,
            appearanceStore: appearanceStore, checkpoints: observerStore,
            checkpointingProvider: { TerminalCheckpointContext(login: observerLogin, hostNodeID: "mac-01", policy: .doNotPersist(.sensitive)) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        targetChangedSession.shellIntegrationAutoInject = false
        _ = try await openAirTTYTestTerminal(targetChangedSession, using: service, route: route)
        targetChangedSession.applyForgetOutcome(.targetChanged)

        let removalFailedSession = SSHTerminalSession(
            server: servers[2], isDemo: false, connectionService: service,
            appearanceStore: appearanceStore, checkpoints: observerStore,
            checkpointingProvider: { TerminalCheckpointContext(login: observerLogin, hostNodeID: "mac-01", policy: .doNotPersist(.guestOfShare)) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        removalFailedSession.shellIntegrationAutoInject = false
        _ = try await openAirTTYTestTerminal(removalFailedSession, using: service, route: route)
        removalFailedSession.applyForgetOutcome(.removalFailed(hostExitConfirmed: true))

        let bannerGalleryDark = VStack(alignment: .leading, spacing: 14) {
            Text("P2-05C-D · Terminal Session State & Lifecycle Banners (Dark)").font(.headline).foregroundStyle(.white)
            bannerCard("1. Observer Read-Only", session: observerSession, isDark: true)
            bannerCard("2. History-Only Cold Restore", session: historySession, isDark: true)
            bannerCard("3. Checkpoint Capacity Failure (Low-Interference)", session: failSession, isDark: true)
            bannerCard("4. Confirm-Target Changed + Sensitive Policy", session: targetChangedSession, isDark: true)
            bannerCard("5. Removal Failed Retry + Guest Share Policy", session: removalFailedSession, isDark: true)
        }
        .padding(20)
        .frame(width: 780, alignment: .leading)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 1.0)))

        try renderStandaloneSwiftUI(
            bannerGalleryDark,
            size: CGSize(width: 780, height: 520),
            appearance: .darkAqua,
            to: outURL.appendingPathComponent("03-session-status-banners-dark.png")
        )

        let bannerGalleryLight = VStack(alignment: .leading, spacing: 14) {
            Text("P2-05C-D · Terminal Session State & Lifecycle Banners (Light)").font(.headline).foregroundStyle(.black)
            bannerCard("1. Observer Read-Only", session: observerSession, isDark: false)
            bannerCard("2. History-Only Cold Restore", session: historySession, isDark: false)
            bannerCard("3. Checkpoint Capacity Failure (Low-Interference)", session: failSession, isDark: false)
            bannerCard("4. Confirm-Target Changed + Sensitive Policy", session: targetChangedSession, isDark: false)
            bannerCard("5. Removal Failed Retry + Guest Share Policy", session: removalFailedSession, isDark: false)
        }
        .padding(20)
        .frame(width: 780, alignment: .leading)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.96, alpha: 1.0)))

        try renderStandaloneSwiftUI(
            bannerGalleryLight,
            size: CGSize(width: 780, height: 520),
            appearance: .aqua,
            to: outURL.appendingPathComponent("04-session-status-banners-light.png")
        )

        // 5. Real Metal Offscreen Capture (`MacTerminalSurfaceView.captureOffscreen`) at 13pt and 18pt (Large Font)!
        let metalSession = SSHTerminalSession(
            server: servers[0], isDemo: false, connectionService: service,
            appearanceStore: appearanceStore, checkpoints: observerStore,
            checkpointingProvider: { TerminalCheckpointContext(login: observerLogin, hostNodeID: "mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        metalSession.shellIntegrationAutoInject = false
        let metalHandle = try await openAirTTYTestTerminal(metalSession, using: service, route: route)
        metalHandle.emitOutput(
            "\u{1b}[1;36mAirTTY Shared Metal Renderer · P2-05C-D\u{1b}[0m\r\n"
            + "\u{1b}[32m✓\u{1b}[0m 13pt / 18pt crisp glyph atlas · Zero live Terminal · Zero MTKView\r\n"
            + "\u{1b}[33m中文宽字符对齐测试：\u{1b}[0m终端画布安静、实色、像素稳定。\r\n"
            + "\u{1b}[36mops@prod-api-01\u{1b}[0m:\u{1b}[34m/srv/airtty\u{1b}[0m$ "
        )
        _ = try await waitForAirTTYTerminalOutput(metalSession, containing: "像素稳定")

        let (tickStream, tickYield) = AsyncStream<UInt64>.makeStream()
        defer { tickYield.finish() }

        final class EvidenceCadenceClock: TerminalDisplayCadenceClocking, @unchecked Sendable {
            var isPaused: Bool = true
            var preferredFrameRateRange = TerminalFrameRateTarget(
                minimumHz: 30, maximumHz: 60, preferredHz: 60, shouldPauseDisplayLink: true
            )
            var onTick: ((TerminalDisplayCadenceTick) -> Void)?
            private let onTickDone: @Sendable (UInt64) -> Void
            private var timer: Timer?
            private var seq: UInt64 = 0
            init(onTickDone: @escaping @Sendable (UInt64) -> Void) {
                self.onTickDone = onTickDone
            }
            func attach(to runLoop: RunLoop) {
                let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                    guard let self, !self.isPaused else { return }
                    self.seq &+= 1
                    let now = CACurrentMediaTime()
                    self.onTick?(TerminalDisplayCadenceTick(
                        timestamp: now, targetTimestamp: now + 1.0 / 60.0,
                        duration: 1.0 / 60.0, tickIndex: self.seq
                    ))
                    self.onTickDone(self.seq)
                }
                timer = t
                runLoop.add(t, forMode: .common)
            }
            func detach(from runLoop: RunLoop) {
                _ = runLoop
                timer?.invalidate()
                timer = nil
            }
            func invalidate() {
                timer?.invalidate()
                timer = nil
                onTick = nil
            }
        }

        let hostWin = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 760, height: 340),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        hostWin.appearance = NSAppearance(named: .darkAqua)
        let renderHost = MacWindowRenderHost(window: hostWin, label: "p205cd-evidence")
        let hostRoot = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 340))
        metalSession.terminal.frame = hostRoot.bounds
        metalSession.terminal.autoresizingMask = [.width, .height]
        hostRoot.addSubview(metalSession.terminal)
        hostWin.contentView = hostRoot
        hostWin.orderFront(nil)
        metalSession.surfaceView.setRenderThreadProvider(renderHost)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            renderHost.windowRenderThread?.installCadenceClock(factory: { EvidenceCadenceClock { tickYield.yield($0) } }) {
                cont.resume()
            }
        }
        metalSession.prepareViewport(windowSize: CGSize(width: 760, height: 340), monitorWidth: 0)
        metalSession.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
        hostWin.contentView?.layoutSubtreeIfNeeded()
        var visiblePolicy = metalSession.surfaceView.surfacePolicy
        visiblePolicy.isVisible = true
        visiblePolicy.isAppActive = true
        visiblePolicy.isFocused = true
        visiblePolicy.drawableSize = TerminalPixelSize(width: 1520, height: 680)
        metalSession.surfaceView.updateSurfacePolicy(visiblePolicy)
        await metalSession.core?.waitUntilParserIdle()
        metalSession.surfaceView.renderSurface.invalidation.invalidate([.content, .presentation, .surface])
        _ = try await nextAirTTYTestEvent(tickStream, "13pt render thread tick")

        let raw13 = try await captureOffscreenPNG(from: metalSession.surfaceView)
        let cap13 = try XCTUnwrap(raw13, "13pt Metal offscreen capture must produce PNG")
        try cap13.write(to: outURL.appendingPathComponent("05-metal-offscreen-13pt.png"), options: .atomic)

        appearanceStore.fontSize = 18
        metalSession.prepareViewport(windowSize: CGSize(width: 760, height: 340), monitorWidth: 0)
        metalSession.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
        hostWin.contentView?.layoutSubtreeIfNeeded()
        metalSession.surfaceView.updateSurfacePolicy(visiblePolicy)
        await metalSession.core?.waitUntilParserIdle()
        metalSession.surfaceView.renderSurface.invalidation.invalidate([.content, .presentation, .surface])
        _ = try await nextAirTTYTestEvent(tickStream, "18pt render thread tick")

        let raw18 = try await captureOffscreenPNG(from: metalSession.surfaceView)
        let cap18 = try XCTUnwrap(raw18, "18pt Metal offscreen capture must produce PNG")
        try cap18.write(to: outURL.appendingPathComponent("06-metal-offscreen-large-18pt.png"), options: .atomic)

        metalSession.surfaceView.setRenderThreadProvider(nil)
        renderHost.invalidate()
        hostWin.orderOut(nil)

        for sess in [observerSession, historySession, failSession, targetChangedSession, removalFailedSession, metalSession] {
            await sess.detach()
        }
    }

    @ViewBuilder
    private func bannerCard(_ title: String, session: SSHTerminalSession, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isDark ? Color.white.opacity(0.65) : Color.black.opacity(0.65))
            TerminalSessionStatusBanner(
                session: session,
                isDark: isDark,
                primaryText: isDark ? .white : .black,
                secondary: isDark ? Color.white.opacity(0.72) : Color.black.opacity(0.62),
                mint: .green,
                lineSeparator: isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
            )
            .background(isDark ? Color(nsColor: NSColor(calibratedWhite: 0.14, alpha: 1.0)) : Color.white,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10), lineWidth: 1)
            }
        }
    }

    private func captureOffscreenPNG(from surface: MacTerminalSurfaceView) async throws -> Data? {
        let capture: TerminalOffscreenCaptureResult? = try await withCheckedThrowingContinuation { cont in
            surface.captureOffscreen { result in
                cont.resume(with: result)
            }
        }
        guard let capture, capture.width > 0, capture.height > 0 else { return nil }
        guard let provider = CGDataProvider(data: capture.bgraPixels as CFData),
              let cgImage = CGImage(
                width: capture.width,
                height: capture.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: capture.bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    private func renderSwiftUI<Content: View>(
        _ content: Content, size: CGSize, appearance name: NSAppearance.Name, model: AppModel, to url: URL
    ) throws {
        model.updateAppAppearance(name == .darkAqua ? .dark : .light)
        try renderStandaloneSwiftUI(content, size: size, appearance: name, to: url)
    }

    private func renderStandaloneSwiftUI<Content: View>(
        _ content: Content, size: CGSize, appearance name: NSAppearance.Name, to url: URL
    ) throws {
        let appearance = NSAppearance(named: name)
        let hosting = NSHostingView(rootView: content)
        hosting.appearance = appearance
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.appearance = appearance
        window.contentView = hosting
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
        window.contentView = nil
        window.orderOut(nil)
    }
}
