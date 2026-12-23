import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonShared

@MainActor
final class SettingsTokensAndSafeSaveTests: XCTestCase {
    // MARK: - 1. WCAG AA Contrast & Unified AirTTYPalette

    func testMintAndTerminalActivityPaletteMeetWCAGAAAcrossAppearances() {
        let light = NSAppearance(named: .aqua)!
        let dark = NSAppearance(named: .darkAqua)!
        let highContrastLight = NSAppearance(named: .accessibilityHighContrastAqua)!

        let lightTerminal = Color(nsColor: NSColor(srgbRed: 0xF5 / 255.0, green: 0xF7 / 255.0, blue: 0xFA / 255.0, alpha: 1))
        let darkTerminal = Color(nsColor: NSColor(srgbRed: 0x1B / 255.0, green: 0x1E / 255.0, blue: 0x22 / 255.0, alpha: 1))

        // MonitorColor.mint tightened to #0A6B47 in light mode and #064E34 in Increase Contrast light mode.
        assertSRGB(MonitorColor.mint, equals: (10.0 / 255.0, 107.0 / 255.0, 71.0 / 255.0), in: light)
        let hcMintColor = Color(nsColor: AirTTYPalette.Signal.mintHighContrastLightNSColor)
        assertSRGB(hcMintColor, equals: (6.0 / 255.0, 78.0 / 255.0, 52.0 / 255.0), in: light)
        if highContrastLight.name == .accessibilityHighContrastAqua {
            assertSRGB(MonitorColor.mint, equals: (6.0 / 255.0, 78.0 / 255.0, 52.0 / 255.0), in: highContrastLight)
        }

        XCTAssertGreaterThanOrEqual(contrastRatio(MonitorColor.mint, over: SettingsPalette.canvas, in: light), 6.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(MonitorColor.mint, over: MonitorColor.background, in: light), 6.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(MonitorColor.mint, over: lightTerminal, in: light), 6.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(MonitorColor.mint, over: SettingsPalette.sidebar, in: light), 5.5)
        XCTAssertGreaterThanOrEqual(contrastRatio(SettingsPalette.onAccent, over: MonitorColor.mint, in: light), 6.5)
        XCTAssertGreaterThanOrEqual(contrastRatio(hcMintColor, over: lightTerminal, in: light), 9.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(SettingsPalette.onAccent, over: hcMintColor, in: light), 9.5)
        XCTAssertGreaterThanOrEqual(contrastRatio(SettingsPalette.onAccent, over: MonitorColor.mint, in: dark), 11.0)

        // TerminalActivityPalette maps directly to adaptive semantic tokens (zero hardcoded sRGB literals).
        for appearance in [light, dark, highContrastLight] {
            assertSameColor(TerminalActivityPalette.warmAmber, MonitorColor.copper, in: appearance)
            assertSameColor(TerminalActivityPalette.broadcastAmber, MonitorColor.copper, in: appearance)
            assertSameColor(TerminalActivityPalette.skyBlue, MonitorColor.blue, in: appearance)
            assertSameColor(TerminalActivityPalette.tuiBlue, MonitorColor.blue, in: appearance)
            assertSameColor(TerminalActivityPalette.coralRed, MonitorColor.coral, in: appearance)
        }

        let activityColors: [Color] = [
            TerminalActivityPalette.warmAmber,
            TerminalActivityPalette.skyBlue,
            TerminalActivityPalette.coralRed,
            TerminalActivityPalette.broadcastAmber,
            TerminalActivityPalette.tuiBlue
        ]
        for color in activityColors {
            XCTAssertGreaterThanOrEqual(contrastRatio(color, over: lightTerminal, in: light), 4.5)
            XCTAssertGreaterThanOrEqual(contrastRatio(color, over: SettingsPalette.canvas, in: light), 4.5)
            XCTAssertGreaterThanOrEqual(contrastRatio(color, over: SettingsPalette.sidebar, in: light), 4.5)
            XCTAssertGreaterThanOrEqual(contrastRatio(color, over: darkTerminal, in: dark), 4.5)
            XCTAssertGreaterThanOrEqual(contrastRatio(color, over: SettingsPalette.canvas, in: dark), 4.5)
        }

        // Canonical forwarding between AirTTYPalette, MonitorColor, and SettingsPalette.
        for appearance in [light, dark] {
            assertSameColor(MonitorColor.mint, AirTTYPalette.Signal.mint, in: appearance)
            assertSameColor(MonitorColor.text, AirTTYPalette.Ink.primary, in: appearance)
            assertSameColor(SettingsPalette.canvas, AirTTYPalette.Surface.canvas, in: appearance)
            assertSameColor(SettingsPalette.divider, AirTTYPalette.Border.divider, in: appearance)
        }
    }

    // MARK: - 2. Desktop Hit Targets (`MonitorControlStyle`)

    func testMonitorControlStyleMeetsHIGDesktopHitTargets() {
        let defaultStyle = MonitorControlStyle(icon: true)
        let compactStyle = MonitorControlStyle(icon: true, compact: true)
        XCTAssertEqual(defaultStyle.minimumHitTarget, CGFloat(AirTTYHitTarget.macMinControl))
        XCTAssertEqual(defaultStyle.minimumHitTarget, 28)
        XCTAssertEqual(compactStyle.minimumHitTarget, 22)
        XCTAssertGreaterThanOrEqual(compactStyle.minimumHitTarget, 20)

        let defaultHost = NSHostingView(
            rootView: Button(action: {}) { Image(systemName: "plus").font(.system(size: 11)) }
                .buttonStyle(defaultStyle)
        )
        defaultHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(defaultHost.fittingSize.width, 28)
        XCTAssertGreaterThanOrEqual(defaultHost.fittingSize.height, 28)

        let compactHost = NSHostingView(
            rootView: Button(action: {}) { Image(systemName: "xmark").font(.system(size: 9)) }
                .buttonStyle(compactStyle)
        )
        compactHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(compactHost.fittingSize.width, 22)
        XCTAssertGreaterThanOrEqual(compactHost.fittingSize.height, 22)
    }

    // MARK: - 3. Safe Server Save & Non-Destructive Metadata Edits

    func testConnectionParametersChangedDistinguishesMetadataFromTransport() {
        let disabledForward = SSHPortForwardRule(enabled: false, label: "Old", bindPort: 8080, targetPort: 80)
        let enabledForward = SSHPortForwardRule(enabled: true, label: "DB", bindPort: 5432, targetPort: 5432)
        let base = ServerDefinition(
            name: "prod-1",
            host: "10.0.0.10",
            port: 22,
            username: "deploy",
            authentication: .agent,
            usesSSHConfig: false,
            portForwards: [disabledForward, enabledForward]
        )

        var metadataOnly = base
        metadataOnly.name = "Production Primary"
        metadataOnly.portForwards[0].bindPort = 9090
        metadataOnly.portForwards[0].label = "Renamed Disabled"
        metadataOnly.portForwards[1].label = "Postgres Tunnel"
        XCTAssertFalse(AppModel.connectionParametersChanged(from: base, to: metadataOnly))

        var changedHost = base
        changedHost.host = "10.0.0.11"
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedHost))

        var changedPort = base
        changedPort.port = 2222
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedPort))

        var changedUser = base
        changedUser.username = "root"
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedUser))

        var changedIdentity = base
        changedIdentity.identityID = UUID()
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedIdentity))

        var changedJump = base
        changedJump.jumpChannelID = UUID()
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedJump))

        var changedPeer = base
        changedPeer.peerNodeID = "node-relay-1"
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedPeer))

        var changedEngine = base
        changedEngine.enginePreference = .openssh
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedEngine))

        var changedTunnel = base
        changedTunnel.portForwards[1].bindPort = 15432
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: changedTunnel))
    }

    func testSavingDisplayNamePreservesActiveTerminalAndNeverResurrectsDockPanel() async throws {
        _ = NSApplication.shared
        let (model, defaults, cleanup) = try makeIsolatedModel(initialServers: [
            ServerDefinition(name: "app-01", host: "10.0.2.10", username: "ubuntu", authentication: .agent, usesSSHConfig: false)
        ])
        defer { cleanup() }

        let host = try XCTUnwrap(model.servers.first)
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: host.id, inNewWindow: false))
        defer { workspace.forceCloseAndDisconnect() }
        let originalSessionID = try XCTUnwrap(model.terminalSessions.first(where: { $0.server.id == host.id })?.id)
        XCTAssertFalse(model.stripVisible)

        var renamed = host
        renamed.name = "App Node Alpha"
        model.save(server: renamed, connect: false, reveal: true)
        try await waitUntilIdle(model)

        XCTAssertEqual(model.servers.first?.name, "App Node Alpha")
        XCTAssertEqual(model.states[host.id]?.server.name, "App Node Alpha")
        XCTAssertEqual(
            model.terminalSessions.first(where: { $0.server.id == host.id })?.id,
            originalSessionID,
            "Renaming a server must not discard active terminal sessions"
        )
        XCTAssertFalse(model.stripVisible, "Saving a server must never resurrect the floating DockPanel")
        XCTAssertFalse(defaults.bool(forKey: "strip.visible.v1"))

        var readdressed = renamed
        readdressed.host = "10.0.2.99"
        model.save(server: readdressed, connect: false, reveal: true)
        try await waitUntilIdle(model)

        let retained = try XCTUnwrap(model.existingTerminalSession(for: host.id))
        XCTAssertEqual(retained.id, originalSessionID)
        XCTAssertEqual(retained.server.host, host.host)
        let next = try XCTUnwrap(model.createAdditionalTerminalSession(for: host.id))
        XCTAssertEqual(next.server.host, readdressed.host)
        XCTAssertFalse(model.stripVisible)
        XCTAssertFalse(defaults.bool(forKey: "strip.visible.v1"))

        await model.shutdown()
    }

    func testSaveWithOpenTerminalSelectsNewHostInWorkbenchAndCTATitles() async throws {
        _ = NSApplication.shared
        XCTAssertEqual(ServerEditorFooterBar.primarySaveCTATitle(editingExisting: false), "添加并打开终端")
        XCTAssertEqual(ServerEditorFooterBar.primarySaveCTATitle(editingExisting: true), "保存并打开终端")

        let (model, defaults, cleanup) = try makeIsolatedModel(initialServers: [])
        defer { cleanup() }

        let fresh = ServerDefinition(name: "new-box", host: "10.0.9.5", username: "admin", authentication: .agent, usesSSHConfig: false)
        model.save(server: fresh, connect: false, reveal: false, openTerminal: true)
        try await waitUntilIdle(model)

        XCTAssertEqual(model.servers.map(\.id), [fresh.id])
        XCTAssertEqual(model.workbenchWindows.map(\.state.selectedNodeID), [fresh.id])
        XCTAssertFalse(model.workbenchWindows.isEmpty)
        XCTAssertFalse(model.stripVisible)
        XCTAssertFalse(defaults.bool(forKey: "strip.visible.v1"))

        model.workbenchWindows.forEach { $0.detachAndClose() }
        await model.shutdown()
    }

    // MARK: - 4. First-Server Empty Fleet Flow & Delete-Last Calm Empty State

    func testAddServerOnEmptyFleetOpensEditorWhileDeletingLastServerStaysEmpty() async throws {
        _ = NSApplication.shared
        let (model, _, cleanup) = try makeIsolatedModel(initialServers: [])
        defer { cleanup() }

        let delegate = ApplicationDelegate()
        delegate.configureForTesting(model: model)

        // Direct empty-state construction without explicit intent does not force-open the editor.
        XCTAssertFalse(SettingsView.shouldOpenServerEditor(for: model))

        // Clicking "添加节点" / "添加服务器…" (`selectServer(nil); openSettings()`) on 0 servers opens ServerEditorSheet.
        model.selectServer(nil)
        delegate.openSettings()
        XCTAssertTrue(model.settingsPresentation.presentAddServer)
        XCTAssertTrue(SettingsView.shouldOpenServerEditor(for: model))
        let rev1 = model.settingsPresentation.addServerRequestRevision

        // Re-triggering while `selectedID` is still `nil` bumps revision so the sheet can re-open cleanly.
        model.settingsPresentation.presentAddServer = false
        delegate.openSettings()
        XCTAssertTrue(model.settingsPresentation.presentAddServer)
        XCTAssertGreaterThan(model.settingsPresentation.addServerRequestRevision, rev1)

        delegate.settingsWindow?.close()

        // Deleting the last server suppresses auto-opening the Add Server sheet.
        let solo = ServerDefinition(name: "solo", host: "10.0.8.8", username: "root", authentication: .agent, usesSSHConfig: false)
        model.save(server: solo, connect: false, reveal: false)
        try await waitUntilIdle(model)
        XCTAssertEqual(model.servers.count, 1)

        model.delete(server: solo)
        try await waitUntilIdle(model)
        XCTAssertTrue(model.servers.isEmpty)
        XCTAssertNil(model.selectedID)
        // Mounted SettingsView consumes `suppressAutoEditorAfterDelete` on `selectedID -> nil`
        // without opening the Add Server sheet (`presentAddServer` stays `false`, no attached sheet).
        XCTAssertFalse(model.settingsPresentation.presentAddServer)
        XCTAssertFalse(SettingsView.shouldOpenServerEditor(for: model))
        XCTAssertNil(delegate.settingsWindow?.attachedSheet)

        // Subsequent "添加节点" click after deleting the last server still opens the editor immediately.
        model.selectServer(nil)
        delegate.openSettings()
        XCTAssertTrue(model.settingsPresentation.presentAddServer)
        XCTAssertTrue(SettingsView.shouldOpenServerEditor(for: model))
        delegate.settingsWindow?.close()

        // Explicit `requestAddServerSheet()` after deletion on a headless model (no mounted SettingsView) also works.
        let (headless, _, cleanupHeadless) = try makeIsolatedModel(initialServers: [
            ServerDefinition(name: "solo-2", host: "10.0.8.9", username: "root", authentication: .agent, usesSSHConfig: false)
        ])
        defer { cleanupHeadless() }
        headless.delete(server: headless.servers[0])
        try await waitUntilIdle(headless)
        XCTAssertTrue(headless.settingsPresentation.suppressAutoEditorAfterDelete)
        XCTAssertFalse(SettingsView.shouldOpenServerEditor(for: headless))
        headless.requestAddServerSheet()
        XCTAssertFalse(headless.settingsPresentation.suppressAutoEditorAfterDelete)
        XCTAssertTrue(SettingsView.shouldOpenServerEditor(for: headless))
        await headless.shutdown()

        await model.shutdown()
    }

    // MARK: - 5. Settings Window HIG Polish, Dynamic Title & Last-Pane Restore

    func testSettingsWindowButtonsDynamicTitleAndLastPaneRestoration() async throws {
        _ = NSApplication.shared
        let suiteName = "com.airtty.tests.settings.restore.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-settings-restore-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = ServerDefinition(name: "edge-1", host: "10.0.4.4", username: "root", authentication: .agent, usesSSHConfig: false)
        let model1 = makeModel(defaults: testDefaults, tempDir: tempDir, servers: [server])
        let delegate1 = ApplicationDelegate()
        delegate1.configureForTesting(model: model1)

        delegate1.openSettings()
        let window = try XCTUnwrap(delegate1.settingsWindow)
        XCTAssertFalse(window.styleMask.contains(.miniaturizable))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenNone))
        XCTAssertEqual(window.standardWindowButton(.miniaturizeButton)?.isEnabled, false)
        XCTAssertEqual(window.standardWindowButton(.zoomButton)?.isEnabled, false)
        XCTAssertTrue(window.title.contains(BrandConstants.displayName))
        XCTAssertFalse(window.title.contains("SSH Mon"))
        XCTAssertEqual(window.title, SettingsView.windowTitle(for: .connection, globalPage: .panels))

        // Switching pane updates settingsWindow.title dynamically via SettingsView callback.
        model1.settingsRoute = .identities
        for _ in 0..<30 {
            if window.title == SettingsView.windowTitle(for: .identities, globalPage: .panels) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(window.title, SettingsView.windowTitle(for: .identities, globalPage: .panels))

        // Persist `.channels` as the last viewed pane.
        model1.settingsRoute = .channels
        model1.persistLastSettingsPane()
        XCTAssertEqual(
            SettingsView.windowTitle(for: .global, globalPage: .panels),
            "\(AppLanguageStore.shared.tr("工作区与外观")) — \(BrandConstants.displayName)"
        )
        XCTAssertEqual(
            SettingsView.windowTitle(for: .channels, globalPage: .panels),
            "\(AppLanguageStore.shared.tr("跳板通道")) — \(BrandConstants.displayName)"
        )
        window.close()
        await model1.shutdown()

        // Relaunch restores `.channels` automatically when opening Settings.
        let model2 = makeModel(defaults: testDefaults, tempDir: tempDir, servers: [server])
        let delegate2 = ApplicationDelegate()
        delegate2.configureForTesting(model: model2)
        delegate2.openSettings()
        XCTAssertEqual(model2.settingsRoute, .channels)
        XCTAssertEqual(delegate2.settingsWindow?.title, SettingsView.windowTitle(for: .channels, globalPage: .panels))

        // Persist `.global` + `.monitoring`, verify `showGlobalSettings()` restores `.monitoring`.
        model2.showGlobalSettings(page: .monitoring)
        model2.persistLastSettingsPane()
        delegate2.settingsWindow?.close()
        await model2.shutdown()

        let model3 = makeModel(defaults: testDefaults, tempDir: tempDir, servers: [server])
        let delegate3 = ApplicationDelegate()
        delegate3.configureForTesting(model: model3)
        model3.showGlobalSettings()
        delegate3.openSettings()
        XCTAssertEqual(model3.settingsRoute, .global)
        XCTAssertEqual(model3.globalSettingsPage, .monitoring)
        delegate3.settingsWindow?.close()
        await model3.shutdown()
    }

    func testSheetContentFittingSizesDoNotCollapse() async throws {
        _ = NSApplication.shared
        let (model, _, cleanup) = try makeIsolatedModel(initialServers: [])
        defer { cleanup() }

        let accountHost = NSHostingView(
            rootView: SidebarAccountModalSheet(model: model, mesh: model.meshController, onClose: {})
                .frame(width: 460)
                .fixedSize(horizontal: true, vertical: true)
        )
        accountHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(accountHost.fittingSize.width, 460, accuracy: 1)
        XCTAssertGreaterThan(accountHost.fittingSize.height, 200)

        let importHost = NSHostingView(
            rootView: SSHConfigImportSheet(model: model, onClose: {})
                .frame(width: 560)
                .fixedSize(horizontal: true, vertical: true)
        )
        importHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(importHost.fittingSize.width, 560, accuracy: 1)
        XCTAssertGreaterThan(importHost.fittingSize.height, 200)

        let editorHost = NSHostingView(
            rootView: ServerEditorSheet(
                model: model,
                connectionSubTab: .constant(.auth),
                addServerResetRevision: 0,
                embeddedInSystemSheet: true,
                onClose: {},
                onSaved: {},
                onOpenTrustList: {},
                onRequestForgetCredentials: { _ in },
                onRequestDeleteServer: { _ in }
            )
        )
        editorHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(editorHost.fittingSize.width, 560, accuracy: 1)
        XCTAssertGreaterThan(editorHost.fittingSize.height, 240)

        await model.shutdown()
    }

    // MARK: - Helpers

    private func makeIsolatedModel(initialServers: [ServerDefinition]) throws -> (AppModel, UserDefaults, () -> Void) {
        let suiteName = "com.airtty.tests.settings.tokens.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-settings-tokens-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let model = makeModel(defaults: defaults, tempDir: tempDir, servers: initialServers)
        return (model, defaults, {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        })
    }

    private func makeModel(defaults: UserDefaults, tempDir: URL, servers: [ServerDefinition]) -> AppModel {
        let mesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh-state", isDirectory: true),
            defaults: defaults
        )
        return AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            customMeshController: mesh,
            initialServers: servers
        )
    }

    private func waitUntilIdle(_ model: AppModel) async throws {
        for _ in 0..<100 {
            if !model.isUpdatingServers { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for model.isUpdatingServers to clear")
    }

    private func resolvedSRGB(_ color: Color, in appearance: NSAppearance) -> (Double, Double, Double) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        appearance.performAsCurrentDrawingAppearance {
            let resolved = NSColor(color).usingColorSpace(.sRGB) ?? .black
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        }
        return (Double(r), Double(g), Double(b))
    }

    private func assertSRGB(_ color: Color, equals expected: (Double, Double, Double), in appearance: NSAppearance, file: StaticString = #filePath, line: UInt = #line) {
        let actual = resolvedSRGB(color, in: appearance)
        XCTAssertEqual(actual.0, expected.0, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(actual.1, expected.1, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(actual.2, expected.2, accuracy: 0.002, file: file, line: line)
    }

    private func assertSameColor(_ lhs: Color, _ rhs: Color, in appearance: NSAppearance, file: StaticString = #filePath, line: UInt = #line) {
        let l = resolvedSRGB(lhs, in: appearance)
        let r = resolvedSRGB(rhs, in: appearance)
        XCTAssertEqual(l.0, r.0, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(l.1, r.1, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(l.2, r.2, accuracy: 0.001, file: file, line: line)
    }

    private func contrastRatio(_ fg: Color, over bg: Color, in appearance: NSAppearance) -> Double {
        let l1 = relativeLuminance(resolvedSRGB(fg, in: appearance))
        let l2 = relativeLuminance(resolvedSRGB(bg, in: appearance))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func relativeLuminance(_ rgb: (Double, Double, Double)) -> Double {
        func linear(_ v: Double) -> Double {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.0) + 0.7152 * linear(rgb.1) + 0.0722 * linear(rgb.2)
    }
}
