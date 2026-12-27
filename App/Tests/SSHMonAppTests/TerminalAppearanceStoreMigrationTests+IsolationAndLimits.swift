import SSHMonShared
import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension TerminalAppearanceStoreMigrationTests {
    // MARK: - B6: Demo mode TerminalAppearanceStore is isolated from AirTTYDataRoot.process.defaults

    @MainActor
    func testB6_DemoModeStoreIsCompletelyIsolatedFromUserDefaultsStandard() async throws {
        _ = NSApplication.shared
        let standard = AirTTYDataRoot.process.defaults
        let beforeSnapshot = standard.isolatedValues.filter {
            $0.key.hasPrefix("airtty.terminal.") || $0.key.hasPrefix("terminal.")
        }

        let demoModel = AppModel(isDemo: true, autoLaunchMeshDaemon: false)
        let server = try XCTUnwrap(demoModel.servers.first)
        let demoRemote = try XCTUnwrap(demoModel.terminalSession(for: server.id))
        let demoLocal = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: true,
            isDark: true,
            defaults: .init(),
            appearanceStore: demoModel.terminalAppearanceStore
        )
        let standaloneDemoStore = makeTestAppearanceStore()
        let standaloneDemoRemote = SSHTerminalSession(
            server: server,
            isDemo: true,
            appearanceStore: standaloneDemoStore
        )
        let standaloneDemoLocal = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: true,
            isDark: true,
            defaults: .init(),
            appearanceStore: standaloneDemoStore
        )
        defer {
            demoRemote.stop()
            standaloneDemoRemote.stop()
            Task { @MainActor in
                await demoLocal.detach()
                await standaloneDemoLocal.detach()
            }
        }

        demoModel.terminalAppearanceStore.fontSize = 19
        demoModel.terminalAppearanceStore.fontFamily = "Menlo"
        demoModel.terminalAppearanceStore.lineHeightMultiplier = 1.4
        demoModel.terminalAppearanceStore.themeIDDark = TerminalColorTheme.dracula.rawValue
        demoModel.terminalAppearanceStore.themeIDLight = TerminalColorTheme.catppuccinLatte.rawValue
        demoModel.terminalAppearanceStore.ligaturesEnabled = false
        demoModel.terminalAppearanceStore.cursorStyle = .steadyBlock
        demoModel.terminalAppearanceStore.visualBell = false
        demoModel.terminalAppearanceStore.osc52Policy = .block
        demoModel.terminalAppearanceStore.scrollbackLines = 50_000

        // Demo sessions inside demoModel still synchronize through demoModel.terminalAppearanceStore
        XCTAssertEqual(demoRemote.fontSize, 19)
        XCTAssertEqual(demoLocal.fontSize, 19)
        XCTAssertEqual(demoRemote.fontFamily, "Menlo")
        XCTAssertEqual(demoLocal.fontFamily, "Menlo")
        XCTAssertFalse(demoRemote.fontLigaturesEnabled)
        XCTAssertFalse(demoLocal.fontLigaturesEnabled)

        standaloneDemoRemote.selectTheme(.solarizedDark)
        standaloneDemoRemote.selectScrollbackLimit(25_000)
        standaloneDemoLocal.selectTheme(.tokyoNight)
        standaloneDemoLocal.setFontLigaturesEnabled(false)

        await demoModel.shutdown()

        let afterSnapshot = standard.isolatedValues.filter {
            $0.key.hasPrefix("airtty.terminal.") || $0.key.hasPrefix("terminal.")
        }
        XCTAssertEqual(
            Set(afterSnapshot.keys),
            Set(beforeSnapshot.keys),
            "Demo mode must never add or remove terminal appearance keys in AirTTYDataRoot.process.defaults"
        )
        for (key, beforeVal) in beforeSnapshot {
            guard let afterVal = afterSnapshot[key] else {
                XCTFail("Demo mode unexpectedly removed AirTTYDataRoot.process.defaults key \(key)")
                continue
            }
            XCTAssertEqual(
                String(describing: afterVal),
                String(describing: beforeVal),
                "Demo mode must never modify AirTTYDataRoot.process.defaults key \(key)"
            )
        }
    }

    // MARK: - B7: Unified TerminalOSC52Policy typealias

    func testB7_TerminalOSC52PolicyIsUnifiedWithSSHMonCore() {
        XCTAssertTrue(
            SSHTerminalSession.TerminalOSC52Policy.self == SSHMonCore.TerminalOSC52Policy.self,
            "SSHTerminalSession.TerminalOSC52Policy must alias SSHMonCore.TerminalOSC52Policy"
        )
        for policy in SSHMonCore.TerminalOSC52Policy.allCases {
            XCTAssertFalse(policy.title.isEmpty)
        }
    }

    // MARK: - B8: Clamping boundaries (fontSize 10..22, scrollback 1,000..100,000, lineHeight 1.0..1.5)

    @MainActor
    func testB8_ClampingBoundariesMatchStoreContractAcrossSessions() throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let store = TerminalAppearanceStore(defaults: defaults)
        let server = ServerDefinition(name: "b8-clamp", host: "203.0.113.80", username: "deploy")
        let remote = SSHTerminalSession(server: server, isDemo: true, appearanceStore: store)
        let local = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: true,
            isDark: true,
            defaults: defaults,
            appearanceStore: store
        )
        defer {
            remote.stop()
            Task { @MainActor in await local.detach() }
        }

        // fontSize: 10...22
        store.fontSize = 4
        XCTAssertEqual(store.fontSize, 10)
        XCTAssertEqual(remote.fontSize, 10)
        XCTAssertEqual(local.fontSize, 10)
        XCTAssertEqual(remote.terminal.appearanceInput.effectiveFontSize, 10, accuracy: 0.01)
        XCTAssertEqual(local.terminal.appearanceInput.effectiveFontSize, 10, accuracy: 0.01)

        store.fontSize = 42
        XCTAssertEqual(store.fontSize, 22)
        XCTAssertEqual(remote.fontSize, 22)
        XCTAssertEqual(local.fontSize, 22)
        XCTAssertEqual(remote.terminal.appearanceInput.effectiveFontSize, 22, accuracy: 0.01)
        XCTAssertEqual(local.terminal.appearanceInput.effectiveFontSize, 22, accuracy: 0.01)

        // scrollbackLines: 1,000...100,000 (floor is 1,000, NOT legacy 5,000!)
        store.scrollbackLines = 100
        XCTAssertEqual(store.scrollbackLines, 1_000)
        XCTAssertEqual(remote.scrollbackLimit, 1_000)
        XCTAssertEqual(remote.terminal.appearanceInput.scrollbackLines, 1_000)
        XCTAssertEqual(local.terminal.appearanceInput.scrollbackLines, 1_000)

        remote.selectScrollbackLimit(500)
        XCTAssertEqual(store.scrollbackLines, 1_000)
        XCTAssertEqual(remote.scrollbackLimit, 1_000)
        XCTAssertEqual(remote.terminal.appearanceInput.scrollbackLines, 1_000)
        XCTAssertEqual(local.terminal.appearanceInput.scrollbackLines, 1_000)

        remote.selectScrollbackLimit(250_000)
        XCTAssertEqual(store.scrollbackLines, 100_000)
        XCTAssertEqual(remote.scrollbackLimit, 100_000)
        XCTAssertEqual(remote.terminal.appearanceInput.scrollbackLines, 100_000)
        XCTAssertEqual(local.terminal.appearanceInput.scrollbackLines, 100_000)

        // lineHeightMultiplier: 1.0...1.5
        store.lineHeightMultiplier = 0.5
        XCTAssertEqual(store.lineHeightMultiplier, 1.0)
        XCTAssertEqual(remote.terminal.appearanceInput.lineHeightMultiplier, 1.0, accuracy: 0.001)
        XCTAssertEqual(local.terminal.appearanceInput.lineHeightMultiplier, 1.0, accuracy: 0.001)

        store.lineHeightMultiplier = 2.5
        XCTAssertEqual(store.lineHeightMultiplier, 1.5)
        XCTAssertEqual(remote.terminal.appearanceInput.lineHeightMultiplier, 1.5, accuracy: 0.001)
        XCTAssertEqual(local.terminal.appearanceInput.lineHeightMultiplier, 1.5, accuracy: 0.001)
    }

    // MARK: - B9: Legacy keys ignored (zero migration) and never written by Store-backed mutations

    @MainActor
    func testB9_LegacyAppearanceKeysAreIgnoredAndNeverWritten() throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        // Seed all 8 legacy Store-replaced keys
        defaults.set(19.0, forKey: "terminal.fontSize.v1")
        defaults.set("dracula", forKey: "terminal.colorTheme.v1")
        defaults.set("Menlo", forKey: "terminal.fontFamily.v1")
        defaults.set(false, forKey: "terminal.fontLigatures.v1")
        defaults.set(50_000, forKey: "terminal.scrollbackLimit.v1")
        defaults.set(false, forKey: "terminal.visualBell.v1")
        defaults.set("block", forKey: "terminal.osc52Policy.v1")
        defaults.set(false, forKey: "terminal.allowOSC52Clipboard.v1")

        let store = TerminalAppearanceStore(defaults: defaults)
        let server = ServerDefinition(name: "b9-legacy", host: "203.0.113.90", username: "deploy")
        let remote = SSHTerminalSession(server: server, isDemo: false, appearanceStore: store)
        let local = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: false,
            isDark: true,
            defaults: defaults,
            appearanceStore: store
        )
        defer {
            remote.stop()
            Task { @MainActor in await local.detach() }
        }

        // All sessions start with Store defaults, completely ignoring legacy terminal.*.v1 keys
        XCTAssertEqual(remote.fontSize, 13)
        XCTAssertEqual(remote.fontFamily, "auto")
        XCTAssertEqual(remote.colorTheme, .adaptive)
        XCTAssertTrue(remote.fontLigaturesEnabled)
        XCTAssertEqual(remote.scrollbackLimit, 10_000)
        XCTAssertTrue(remote.visualBellEnabled)
        XCTAssertEqual(remote.osc52Policy, .confirmToast)

        XCTAssertEqual(local.fontSize, 13)
        XCTAssertEqual(local.fontFamily, "auto")
        XCTAssertEqual(local.colorTheme, .adaptive)
        XCTAssertTrue(local.fontLigaturesEnabled)
        XCTAssertEqual(local.terminal.appearanceInput.scrollbackLines, 10_000)
        XCTAssertTrue(local.terminal.visualBellEnabled)
        XCTAssertEqual(local.terminal.osc52Policy, .confirmToast)

        // Mutating via remote & local persists ONLY to airtty.terminal.*, never rewriting legacy keys
        remote.selectTheme(.tokyoNight)
        remote.selectFontFamily("sf_mono")
        remote.setFontLigaturesEnabled(false)
        remote.selectScrollbackLimit(25_000)
        remote.setVisualBellEnabled(false)
        remote.setOSC52Policy(.allow)
        local.selectTheme(.solarizedDark)

        XCTAssertEqual(defaults.string(forKey: "airtty.terminal.themeIDLight"), TerminalColorTheme.solarizedDark.rawValue)
        XCTAssertEqual(defaults.string(forKey: "airtty.terminal.themeIDDark"), TerminalColorTheme.solarizedDark.rawValue)
        XCTAssertEqual(defaults.string(forKey: "airtty.terminal.fontFamily"), "sf_mono")
        XCTAssertEqual(defaults.object(forKey: "airtty.terminal.ligaturesEnabled") as? Bool, false)
        XCTAssertEqual(defaults.integer(forKey: "airtty.terminal.scrollbackLines"), 25_000)
        XCTAssertEqual(defaults.object(forKey: "airtty.terminal.visualBell") as? Bool, false)
        XCTAssertNotNil(defaults.data(forKey: TerminalAppearanceStore.osc52PolicyRecordKey))
        XCTAssertEqual(TerminalAppearanceStore(defaults: defaults).osc52Policy, .allow)

        // Legacy keys remain untouched with their seeded values (never overwritten)
        XCTAssertEqual(defaults.double(forKey: "terminal.fontSize.v1"), 19.0)
        XCTAssertEqual(defaults.string(forKey: "terminal.colorTheme.v1"), "dracula")
        XCTAssertEqual(defaults.string(forKey: "terminal.fontFamily.v1"), "Menlo")
        XCTAssertEqual(defaults.object(forKey: "terminal.fontLigatures.v1") as? Bool, false)
        XCTAssertEqual(defaults.integer(forKey: "terminal.scrollbackLimit.v1"), 50_000)
        XCTAssertEqual(defaults.object(forKey: "terminal.visualBell.v1") as? Bool, false)
        XCTAssertEqual(defaults.string(forKey: "terminal.osc52Policy.v1"), "block")
        XCTAssertEqual(defaults.object(forKey: "terminal.allowOSC52Clipboard.v1") as? Bool, false)
    }

    // MARK: - Opt-in Deterministic Screenshot Capture (`AIRTTY_CAPTURE_P205B_DIR` / `AIRTTY_CAPTURE_P205B_SCREENSHOTS_DIR`)

    @MainActor
    func testCaptureP205BScreenshotsWhenRequested() async throws {
        let env = ProcessInfo.processInfo.environment
        let outputDir = env["AIRTTY_CAPTURE_P205B_DIR"] ?? env["AIRTTY_CAPTURE_P205B_SCREENSHOTS_DIR"]
        guard let outputDir, !outputDir.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let previousAppearance = AppAppearanceStore.shared.value
        let previousAppearanceKey = AirTTYDataRoot.process.defaults.object(forKey: "app.appearance.v1")
        defer {
            AppAppearanceStore.shared.set(previousAppearance)
            if let previousAppearanceKey {
                AirTTYDataRoot.process.defaults.set(previousAppearanceKey, forKey: "app.appearance.v1")
            } else {
                AirTTYDataRoot.process.defaults.removeObject(forKey: "app.appearance.v1")
            }
        }

        let serverA = ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "deploy")
        let serverB = ServerDefinition(name: "prod-db-02", host: "203.0.113.20", username: "postgres")
        let hostState = HostState(server: serverA, isDemo: true, defaults: .init())
        let size = CGSize(width: 1200, height: 760)

        func makeRemoteSession() -> SSHTerminalSession {
            let s = SSHTerminalSession(
                server: serverA,
                isDemo: true,
                appearanceStore: makeTestAppearanceStore()
            )
            s.showPreview()
            s.publishVerifiedDirectory("/srv/airtty-api")
            return s
        }

        func makeLocalSessionForCapture(isDark: Bool) -> LocalPTYSession {
            let request = WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "~/workspace/airtty",
                preset: .loginShell,
                customCommand: ""
            )
            let local = makeLocalSession(
                request: request,
                isDemo: true,
                isDark: isDark,
                defaults: .init(),
                appearanceStore: makeTestAppearanceStore()
            )
            local.start()
            return local
        }

        // 1 & 2. remote-dark.png & remote-light.png
        for (isDark, fileName) in [(true, "remote-dark.png"), (false, "remote-light.png")] {
            AppAppearanceStore.shared.set(isDark ? .dark : .light)
            let s = makeRemoteSession()
            defer { s.stop() }
            try await captureRemotePane(
                session: s,
                hostState: hostState,
                servers: [serverA, serverB],
                isDark: isDark,
                size: size,
                to: outURL.appendingPathComponent(fileName)
            )
        }

        // 3 & 4. local-dark.png & local-light.png
        for (isDark, fileName) in [(true, "local-dark.png"), (false, "local-light.png")] {
            AppAppearanceStore.shared.set(isDark ? .dark : .light)
            let local = makeLocalSessionForCapture(isDark: isDark)
            defer { Task { @MainActor in await local.detach() } }
            try await captureLocalPane(
                session: local,
                isDark: isDark,
                size: size,
                to: outURL.appendingPathComponent(fileName)
            )
        }

        // 5 & 6. split-dark.png & split-light.png
        for (isDark, fileName) in [(true, "split-dark.png"), (false, "split-light.png")] {
            AppAppearanceStore.shared.set(isDark ? .dark : .light)
            let s = makeRemoteSession()
            defer { s.stop() }
            _ = try XCTUnwrap(s.splitRight())
            try await captureRemotePane(
                session: s,
                hostState: hostState,
                servers: [serverA, serverB],
                isDark: isDark,
                size: size,
                to: outURL.appendingPathComponent(fileName)
            )
        }
    }

    @MainActor
    private func captureRemotePane(
        session: SSHTerminalSession,
        hostState: HostState,
        servers: [ServerDefinition],
        isDark: Bool,
        size: CGSize,
        to url: URL
    ) async throws {
        let intendedFocusID = session.splitContainer.focusedSessionID
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        let targetFrame = NSRect(x: 60, y: 60, width: size.width, height: size.height)
        let window = NSWindow(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizesSubviews = true
        container.autoresizingMask = [.width, .height]
        container.appearance = appearance

        let paneView = SSHTerminalPane(
            session: session,
            hostState: hostState,
            tabs: [session],
            availableServers: servers,
            connect: { session.showPreview() },
            collapse: {}
        )
        .environment(\.colorScheme, isDark ? .dark : .light)
        .withAppLanguageEnvironment()

        let hosting = NSHostingView(rootView: paneView)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.appearance = appearance
        container.addSubview(hosting)

        let vc = NSViewController()
        vc.view = container
        window.contentViewController = vc
        window.setFrame(targetFrame, display: false)
        window.orderBack(nil)
        container.frame = NSRect(origin: .zero, size: size)
        hosting.frame = container.bounds
        container.layoutSubtreeIfNeeded()
        session.splitContainer.refreshAllPaneAppearances(isDark: isDark)
        session.splitContainer.refreshAllPaneDimensions()
        try await Task.sleep(for: .milliseconds(220))
        session.splitContainer.focus(intendedFocusID, makeFirstResponder: false)
        window.setFrame(targetFrame, display: true)
        container.layoutSubtreeIfNeeded()
        session.splitContainer.refreshAllPaneAppearances(isDark: isDark)
        session.splitContainer.refreshAllPaneDimensions()
        try await Task.sleep(for: .milliseconds(100))

        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)

        window.contentViewController = nil
        window.contentView = nil
        window.close()
    }

    @MainActor
    private func captureLocalPane(
        session: LocalPTYSession,
        isDark: Bool,
        size: CGSize,
        to url: URL
    ) async throws {
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        let targetFrame = NSRect(x: 60, y: 60, width: size.width, height: size.height)
        let window = NSWindow(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizesSubviews = true
        container.autoresizingMask = [.width, .height]
        container.appearance = appearance

        let paneView = WorkbenchLocalTerminalPane(
            activeSession: session,
            onRestartSession: {}
        )
        .environment(\.colorScheme, isDark ? .dark : .light)
        .withAppLanguageEnvironment()

        let hosting = NSHostingView(rootView: paneView)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.appearance = appearance
        container.addSubview(hosting)

        let vc = NSViewController()
        vc.view = container
        window.contentViewController = vc
        window.setFrame(targetFrame, display: false)
        window.orderBack(nil)
        container.frame = NSRect(origin: .zero, size: size)
        hosting.frame = container.bounds
        container.layoutSubtreeIfNeeded()
        session.refreshAppearance(isDark: isDark)
        session.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
        try await Task.sleep(for: .milliseconds(220))
        window.setFrame(targetFrame, display: true)
        container.layoutSubtreeIfNeeded()
        session.refreshAppearance(isDark: isDark)
        session.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
        try await Task.sleep(for: .milliseconds(100))

        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)

        window.contentViewController = nil
        window.contentView = nil
        window.close()
    }
}
