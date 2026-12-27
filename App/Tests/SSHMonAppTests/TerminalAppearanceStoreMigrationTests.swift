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

final class TerminalAppearanceStoreMigrationTests: XCTestCase {


    func makeLocalRequest(directory: String = "~/workspace/airtty") -> WorkbenchLaunchRequest {
        WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: directory,
            preset: .loginShell,
            customCommand: ""
        )
    }

    @MainActor
    func makeLocalSession(
        request: WorkbenchLaunchRequest? = nil,
        isDemo: Bool,
        isDark: Bool = true,
        defaults: AirTTYPreferences,
        appearanceStore: TerminalAppearanceStore
    ) -> LocalPTYSession {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-appearance-cp-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return LocalPTYSession(
            request: request ?? makeLocalRequest(),
            isDemo: isDemo,
            isDark: isDark,
            defaults: defaults,
            appearanceStore: appearanceStore,
            connectionService: nil,
            localPTYLauncher: nil,
            checkpoints: TerminalCheckpointStore(directory: dir)
        )
    }

    // MARK: - B1: Single TerminalAppearanceStore assembly & injection across all entry points

    @MainActor
    func testB1_AppModelOwnsSingleTerminalAppearanceStoreAndInjectsIntoAllSessions() async throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let serverA = ServerDefinition(name: "b1-host-a", host: "203.0.113.10", username: "deploy")
        let serverB = ServerDefinition(name: "b1-host-b", host: "203.0.113.11", username: "ops")
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(defaults: defaults),
            initialServers: [serverA, serverB],
            connectionService: FakeConnectionService()
        )
        defer {
            Task { @MainActor in await model.shutdown() }
        }

        let store = model.terminalAppearanceStore
        let primary = try XCTUnwrap(model.terminalSession(for: serverA.id))
        let additional = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverA.id))
        let detachedCompanion = try XCTUnwrap(model.makeDetachedSplitCompanionSession(for: serverB.id))
        let splitCompanion = try XCTUnwrap(primary.splitRight())
        defer {
            primary.stop()
            additional.stop()
            detachedCompanion.stop()
        }

        XCTAssertTrue(primary.appearanceStore === store, "Primary terminal session must receive AppModel.terminalAppearanceStore")
        XCTAssertTrue(additional.appearanceStore === store, "Additional terminal session must share AppModel.terminalAppearanceStore")
        XCTAssertTrue(detachedCompanion.appearanceStore === store, "Detached split companion must share AppModel.terminalAppearanceStore")
        XCTAssertTrue(splitCompanion.appearanceStore === store, "Split companion must share primary's TerminalAppearanceStore")

        store.fontSize = 16
        XCTAssertEqual(defaults.double(forKey: "airtty.terminal.fontSize"), 16)
        XCTAssertEqual(primary.fontSize, 16)
        XCTAssertEqual(additional.fontSize, 16)
        XCTAssertEqual(detachedCompanion.fontSize, 16)
        XCTAssertEqual(splitCompanion.fontSize, 16)

        await model.shutdown()
    }

    // MARK: - B2: Global appearance consistency across 2 remote + 1 local + 1 split companion + newly opened

    @MainActor
    func testB2_GlobalAppearanceSyncAcrossRemoteLocalSplitCompanionAndNewlyOpenedSessions() throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let store = TerminalAppearanceStore(defaults: defaults)
        let serverA = ServerDefinition(name: "b2-remote-a", host: "203.0.113.20", username: "deploy")
        let serverB = ServerDefinition(name: "b2-remote-b", host: "203.0.113.21", username: "ops")

        let remote1 = SSHTerminalSession(server: serverA, isDemo: true, appearanceStore: store)
        let remote2 = SSHTerminalSession(server: serverB, isDemo: true, appearanceStore: store)
        let companion = try XCTUnwrap(remote1.splitRight())
        let local = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: true,
            isDark: true,
            defaults: defaults,
            appearanceStore: store
        )
        defer {
            remote1.stop()
            remote2.stop()
            Task { @MainActor in await local.detach() }
        }

        XCTAssertTrue(remote1.appearanceStore === store)
        XCTAssertTrue(remote2.appearanceStore === store)
        XCTAssertTrue(companion.appearanceStore === store)
        XCTAssertTrue(local.appearanceStore === store)

        // Pin deterministic dark mode initially on all 4 live sessions.
        remote1.refreshAppearance(isDark: true)
        remote2.refreshAppearance(isDark: true)
        local.refreshAppearance(isDark: true)

        // 1. fontFamily (mutated via remote1)
        remote1.selectFontFamily("Menlo")
        XCTAssertEqual(store.fontFamily, "Menlo")
        XCTAssertEqual(remote1.fontFamily, "Menlo")
        XCTAssertEqual(remote2.fontFamily, "Menlo")
        XCTAssertEqual(companion.fontFamily, "Menlo")
        XCTAssertEqual(local.fontFamily, "Menlo")
        XCTAssertEqual(remote1.terminal.appearanceInput.fontFamily, "Menlo")
        XCTAssertEqual(remote2.terminal.appearanceInput.fontFamily, "Menlo")
        XCTAssertEqual(companion.terminal.appearanceInput.fontFamily, "Menlo")
        XCTAssertEqual(local.terminal.appearanceInput.fontFamily, "Menlo")

        // 2. fontSize (global Store value)
        store.fontSize = 16
        XCTAssertEqual(remote1.fontSize, 16)
        XCTAssertEqual(remote2.fontSize, 16)
        XCTAssertEqual(companion.fontSize, 16)
        XCTAssertEqual(local.fontSize, 16)
        XCTAssertEqual(remote1.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
        XCTAssertEqual(remote2.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
        XCTAssertEqual(companion.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
        XCTAssertEqual(local.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)

        // 3. lineHeightMultiplier
        store.lineHeightMultiplier = 1.32
        XCTAssertEqual(remote1.terminal.appearanceInput.lineHeightMultiplier, 1.32, accuracy: 0.001)
        XCTAssertEqual(remote2.terminal.appearanceInput.lineHeightMultiplier, 1.32, accuracy: 0.001)
        XCTAssertEqual(companion.terminal.appearanceInput.lineHeightMultiplier, 1.32, accuracy: 0.001)
        XCTAssertEqual(local.terminal.appearanceInput.lineHeightMultiplier, 1.32, accuracy: 0.001)

        // 4. Separate themeIDDark & themeIDLight, plus single-theme menu mapping
        store.themeIDDark = TerminalColorTheme.dracula.rawValue
        store.themeIDLight = TerminalColorTheme.catppuccinLatte.rawValue
        XCTAssertEqual(remote1.colorTheme, .dracula)
        XCTAssertEqual(remote1.canvasState.colorTheme, .dracula)
        XCTAssertEqual(remote2.colorTheme, .dracula)
        XCTAssertEqual(companion.colorTheme, .dracula)
        XCTAssertEqual(local.colorTheme, .dracula)
        XCTAssertEqual(remote1.terminal.appearanceInput.themeIDDark, TerminalColorTheme.dracula.rawValue)
        XCTAssertEqual(local.terminal.appearanceInput.themeIDDark, TerminalColorTheme.dracula.rawValue)

        // Flip to light appearance -> resolves themeIDLight
        remote1.refreshAppearance(isDark: false)
        remote2.refreshAppearance(isDark: false)
        local.refreshAppearance(isDark: false)
        XCTAssertEqual(remote1.colorTheme, .catppuccinLatte)
        XCTAssertEqual(remote2.colorTheme, .catppuccinLatte)
        XCTAssertEqual(companion.colorTheme, .catppuccinLatte)
        XCTAssertEqual(local.colorTheme, .catppuccinLatte)
        XCTAssertEqual(local.terminal.appearanceInput.themeIDLight, TerminalColorTheme.catppuccinLatte.rawValue)

        // Single-theme selection from local updates BOTH themeIDLight and themeIDDark and syncs all sessions
        local.selectTheme(.tokyoNight)
        XCTAssertEqual(store.themeIDLight, TerminalColorTheme.tokyoNight.rawValue)
        XCTAssertEqual(store.themeIDDark, TerminalColorTheme.tokyoNight.rawValue)
        XCTAssertEqual(remote1.colorTheme, .tokyoNight)
        XCTAssertEqual(remote2.colorTheme, .tokyoNight)
        XCTAssertEqual(companion.colorTheme, .tokyoNight)
        XCTAssertEqual(local.colorTheme, .tokyoNight)

        // 5. ligaturesEnabled (mutated via remote2)
        remote2.setFontLigaturesEnabled(false)
        XCTAssertFalse(store.ligaturesEnabled)
        XCTAssertFalse(remote1.fontLigaturesEnabled)
        XCTAssertFalse(remote2.fontLigaturesEnabled)
        XCTAssertFalse(companion.fontLigaturesEnabled)
        XCTAssertFalse(local.fontLigaturesEnabled)
        XCTAssertFalse(remote1.terminal.fontLigaturesEnabled)
        XCTAssertFalse(companion.terminal.fontLigaturesEnabled)
        XCTAssertFalse(local.terminal.fontLigaturesEnabled)

        // 6. cursorStyle
        store.cursorStyle = .steadyUnderline
        XCTAssertEqual(remote1.terminal.appearanceInput.cursorStyle, .steadyUnderline)
        XCTAssertEqual(remote2.terminal.appearanceInput.cursorStyle, .steadyUnderline)
        XCTAssertEqual(companion.terminal.appearanceInput.cursorStyle, .steadyUnderline)
        XCTAssertEqual(local.terminal.appearanceInput.cursorStyle, .steadyUnderline)

        // 7. visualBell (mutated via remote1)
        remote1.setVisualBellEnabled(false)
        XCTAssertFalse(store.visualBell)
        XCTAssertFalse(remote1.visualBellEnabled)
        XCTAssertFalse(remote2.visualBellEnabled)
        XCTAssertFalse(companion.visualBellEnabled)
        XCTAssertFalse(remote1.terminal.visualBellEnabled)
        XCTAssertFalse(remote2.terminal.visualBellEnabled)
        XCTAssertFalse(companion.terminal.visualBellEnabled)
        XCTAssertFalse(local.terminal.visualBellEnabled)

        // 8. osc52Policy (starts at safe .confirmToast default; syncs explicit .allow -> .confirmToast -> .block)
        XCTAssertEqual(store.osc52Policy, .confirmToast)
        remote2.setOSC52Policy(.allow)
        XCTAssertEqual(store.osc52Policy, .allow)
        XCTAssertEqual(remote1.osc52Policy, .allow)
        XCTAssertEqual(companion.osc52Policy, .allow)
        XCTAssertEqual(remote1.terminal.osc52Policy, .allow)
        XCTAssertEqual(companion.terminal.osc52Policy, .allow)
        XCTAssertEqual(local.terminal.osc52Policy, .allow)

        remote2.setOSC52Policy(.confirmToast)
        XCTAssertEqual(store.osc52Policy, .confirmToast)
        XCTAssertEqual(remote1.osc52Policy, .confirmToast)
        XCTAssertEqual(companion.osc52Policy, .confirmToast)
        XCTAssertEqual(remote1.terminal.osc52Policy, .confirmToast)
        XCTAssertEqual(companion.terminal.osc52Policy, .confirmToast)
        XCTAssertEqual(local.terminal.osc52Policy, .confirmToast)

        remote1.allowOSC52Clipboard = false
        XCTAssertEqual(store.osc52Policy, .block)
        XCTAssertEqual(remote2.osc52Policy, .block)
        XCTAssertEqual(companion.osc52Policy, .block)
        XCTAssertEqual(local.terminal.osc52Policy, .block)

        // 9. scrollbackLines (mutated via remote1)
        remote1.selectScrollbackLimit(25_000)
        XCTAssertEqual(store.scrollbackLines, 25_000)
        XCTAssertEqual(remote1.scrollbackLimit, 25_000)
        XCTAssertEqual(remote2.scrollbackLimit, 25_000)
        XCTAssertEqual(companion.scrollbackLimit, 25_000)
        XCTAssertEqual(remote1.terminal.appearanceInput.scrollbackLines, 25_000)
        XCTAssertEqual(remote2.terminal.appearanceInput.scrollbackLines, 25_000)
        XCTAssertEqual(companion.terminal.appearanceInput.scrollbackLines, 25_000)
        XCTAssertEqual(local.terminal.appearanceInput.scrollbackLines, 25_000)

        // 10. Newly opened remote & local sessions inherit every mutated Store field immediately
        let freshRemote = SSHTerminalSession(server: serverA, isDemo: true, appearanceStore: store)
        let freshLocal = makeLocalSession(
            request: makeLocalRequest(directory: "~/fresh"),
            isDemo: true,
            isDark: true,
            defaults: defaults,
            appearanceStore: store
        )
        defer {
            freshRemote.stop()
            Task { @MainActor in await freshLocal.detach() }
        }

        XCTAssertEqual(freshRemote.fontFamily, "Menlo")
        XCTAssertEqual(freshRemote.fontSize, 16)
        XCTAssertEqual(freshRemote.terminal.appearanceInput.lineHeightMultiplier, 1.32, accuracy: 0.001)
        XCTAssertEqual(freshRemote.colorTheme, .tokyoNight)
        XCTAssertFalse(freshRemote.fontLigaturesEnabled)
        XCTAssertEqual(freshRemote.terminal.appearanceInput.cursorStyle, .steadyUnderline)
        XCTAssertFalse(freshRemote.visualBellEnabled)
        XCTAssertEqual(freshRemote.osc52Policy, .block)
        XCTAssertEqual(freshRemote.scrollbackLimit, 25_000)
        XCTAssertEqual(freshRemote.terminal.appearanceInput.scrollbackLines, 25_000)

        XCTAssertEqual(freshLocal.fontFamily, "Menlo")
        XCTAssertEqual(freshLocal.fontSize, 16)
        XCTAssertEqual(freshLocal.terminal.appearanceInput.lineHeightMultiplier, 1.32, accuracy: 0.001)
        XCTAssertEqual(freshLocal.colorTheme, .tokyoNight)
        XCTAssertFalse(freshLocal.fontLigaturesEnabled)
        XCTAssertEqual(freshLocal.terminal.appearanceInput.cursorStyle, .steadyUnderline)
        XCTAssertFalse(freshLocal.terminal.visualBellEnabled)
        XCTAssertEqual(freshLocal.terminal.osc52Policy, .block)
        XCTAssertEqual(freshLocal.terminal.appearanceInput.scrollbackLines, 25_000)
    }

    // MARK: - B3: Per-session temporary zoom delta, relative tracking on Store change & resetFont()

    @MainActor
    func testB3_PerSessionTemporaryZoomPreservesRelativeDeltaAndResetsToStoreFontSize() throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let store = TerminalAppearanceStore(defaults: defaults)
        XCTAssertEqual(store.fontSize, 13)
        let initialVersion = store.version

        let server = ServerDefinition(name: "b3-zoom", host: "203.0.113.30", username: "deploy")
        let remote1 = SSHTerminalSession(server: server, isDemo: true, appearanceStore: store)
        let remote2 = SSHTerminalSession(server: server, isDemo: true, appearanceStore: store)
        let companion = try XCTUnwrap(remote1.splitRight())
        let local = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: true,
            isDark: true,
            defaults: defaults,
            appearanceStore: store
        )
        defer {
            remote1.stop()
            remote2.stop()
            Task { @MainActor in await local.detach() }
        }

        // Temporary zoom on remote1 affects ONLY remote1, never Store or companion/peers
        remote1.changeFont(by: 2)
        XCTAssertEqual(remote1.fontSize, 15)
        XCTAssertEqual(remote1.host.temporaryFontSizeDelta, 2)
        XCTAssertEqual(remote1.terminal.appearanceInput.effectiveFontSize, 15, accuracy: 0.01)
        XCTAssertEqual(store.fontSize, 13, "Per-session zoom must NEVER mutate TerminalAppearanceStore.fontSize")
        XCTAssertEqual(store.version, initialVersion)
        XCTAssertEqual(companion.fontSize, 13, "Per-session zoom must NOT propagate to split companion")
        XCTAssertEqual(remote2.fontSize, 13)
        XCTAssertEqual(local.fontSize, 13)

        // Companion terminal callback zooms ONLY companion (no forwarding back to primary)
        companion.terminal.fontAdjustment?(-1)
        XCTAssertEqual(companion.fontSize, 12)
        XCTAssertEqual(companion.host.temporaryFontSizeDelta, -1)
        XCTAssertEqual(remote1.fontSize, 15)
        XCTAssertEqual(store.fontSize, 13)

        // Local PTY zooms independently
        local.changeFont(by: 3)
        XCTAssertEqual(local.fontSize, 16)
        XCTAssertEqual(local.host.temporaryFontSizeDelta, 3)
        XCTAssertEqual(local.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
        XCTAssertEqual(store.fontSize, 13)
        XCTAssertEqual(remote2.fontSize, 13)

        // Changing Store fontSize: unzoomed tracks directly; zoomed keeps relative delta
        store.fontSize = 15
        XCTAssertEqual(remote2.fontSize, 15, "Unzoomed session must track Store fontSize directly")
        XCTAssertEqual(remote1.fontSize, 17, "Zoomed remote (+2) must keep relative delta when Store changes")
        XCTAssertEqual(companion.fontSize, 14, "Zoomed companion (-1) must keep relative delta when Store changes")
        XCTAssertEqual(local.fontSize, 18, "Zoomed local (+3) must keep relative delta when Store changes")
        XCTAssertEqual(remote1.terminal.appearanceInput.effectiveFontSize, 17, accuracy: 0.01)
        XCTAssertEqual(companion.terminal.appearanceInput.effectiveFontSize, 14, accuracy: 0.01)
        XCTAssertEqual(local.terminal.appearanceInput.effectiveFontSize, 18, accuracy: 0.01)

        // Clamping when Store fontSize + delta exceeds [10, 22]
        store.fontSize = 21
        XCTAssertEqual(remote2.fontSize, 21)
        XCTAssertEqual(remote1.fontSize, 22)
        XCTAssertEqual(local.fontSize, 22)
        XCTAssertEqual(companion.fontSize, 20)

        // resetFont() clears temporaryFontSizeDelta back to CURRENT Store fontSize (16, not hardcoded 13!)
        store.fontSize = 16
        XCTAssertEqual(remote1.fontSize, 18)
        XCTAssertEqual(companion.fontSize, 15)
        XCTAssertEqual(local.fontSize, 19)

        remote1.resetFont()
        XCTAssertEqual(remote1.host.temporaryFontSizeDelta, 0)
        XCTAssertEqual(remote1.fontSize, 16)
        XCTAssertEqual(remote1.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
        XCTAssertEqual(companion.fontSize, 15, "Resetting remote1 must not reset companion")
        XCTAssertEqual(local.fontSize, 19, "Resetting remote1 must not reset local")

        companion.terminal.resetFontRequested?()
        XCTAssertEqual(companion.host.temporaryFontSizeDelta, 0)
        XCTAssertEqual(companion.fontSize, 16)

        local.resetFont()
        XCTAssertEqual(local.host.temporaryFontSizeDelta, 0)
        XCTAssertEqual(local.fontSize, 16)
        XCTAssertEqual(local.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
    }

    // MARK: - B4: Platform-owned 5 preferences preserved independently of TerminalAppearanceStore

    @MainActor
    func testB4_PlatformFivePreferencesRemainIndependentOfAppearanceStore() throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let store = TerminalAppearanceStore(defaults: defaults)
        let versionBefore = store.version

        SSHTerminalAppearance.savePreferredOptionAsMeta(true, defaults: defaults)
        SSHTerminalAppearance.savePreferredAllowMouseReporting(false, defaults: defaults)
        SSHTerminalAppearance.savePreferredRightClickMouseReporting(true, defaults: defaults)
        SSHTerminalAppearance.savePreferredCopyOnSelect(false, defaults: defaults)
        SSHTerminalAppearance.savePreferredConfirmMultilinePaste(false, defaults: defaults)

        XCTAssertTrue(SSHTerminalAppearance.preferredOptionAsMeta(defaults: defaults))
        XCTAssertFalse(SSHTerminalAppearance.preferredAllowMouseReporting(defaults: defaults))
        XCTAssertTrue(SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: defaults))
        XCTAssertFalse(SSHTerminalAppearance.preferredCopyOnSelect(defaults: defaults))
        XCTAssertFalse(SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: defaults))

        // LocalPTYSession still reads platform 5 preferences from its AirTTYPreferences without mutating Store
        let local = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: false,
            isDark: true,
            defaults: defaults,
            appearanceStore: store
        )
        defer { Task { @MainActor in await local.detach() } }
        XCTAssertTrue(local.terminal.optionAsMetaKey)
        XCTAssertFalse(local.terminal.copyOnSelectEnabled)
        XCTAssertFalse(local.terminal.confirmMultilinePasteEnabled)
        XCTAssertFalse(local.terminal.allowMouseReporting)
        XCTAssertTrue(local.terminal.allowRightClickMouseReporting)

        // Remote session toggles platform 5 preferences and propagates to split companion without bumping Store version
        let server = ServerDefinition(name: "b4-platform", host: "203.0.113.40", username: "deploy")
        let remote = SSHTerminalSession(server: server, isDemo: true, appearanceStore: store)
        let companion = try XCTUnwrap(remote.splitRight())
        defer { remote.stop() }

        remote.host.toggleOptionAsMeta()
        remote.host.toggleAllowMouseReporting()
        remote.host.toggleAllowRightClickMouseReporting()
        remote.host.toggleCopyOnSelect()
        remote.host.toggleConfirmMultilinePaste()

        XCTAssertEqual(companion.host.optionAsMeta, remote.host.optionAsMeta)
        XCTAssertEqual(companion.host.allowMouseReporting, remote.host.allowMouseReporting)
        XCTAssertEqual(companion.host.allowRightClickMouseReporting, remote.host.allowRightClickMouseReporting)
        XCTAssertEqual(companion.host.copyOnSelect, remote.host.copyOnSelect)
        XCTAssertEqual(companion.host.confirmMultilinePaste, remote.host.confirmMultilinePaste)
        XCTAssertEqual(store.version, versionBefore, "Platform 5 preferences must not bump TerminalAppearanceStore.version")
    }

    // MARK: - B5: Host / connection settings (PersistentSessionMode & shellIntegrationAutoInject) preserved

    @MainActor
    func testB5_HostAndConnectionSettingsRemainIndependentOfAppearanceStore() throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let store = TerminalAppearanceStore(defaults: defaults)
        let versionBefore = store.version
        let server = ServerDefinition(name: "b5-host", host: "203.0.113.50", username: "deploy")

        TerminalShellIntegration.savePreferredPersistentSessionMode(.tmux, for: server.id, defaults: defaults)
        XCTAssertEqual(TerminalShellIntegration.preferredPersistentSessionMode(for: server.id, defaults: defaults), .tmux)

        SSHTerminalAppearance.savePreferredShellIntegrationAutoInject(true, defaults: defaults)
        XCTAssertTrue(SSHTerminalAppearance.preferredShellIntegrationAutoInject(defaults: defaults))

        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: store)
        let companion = try XCTUnwrap(session.splitRight())
        defer { session.stop() }

        session.selectPersistentSessionMode(.zellij, saveAsServerDefault: false)
        XCTAssertEqual(session.persistentSessionMode, .zellij)
        XCTAssertEqual(companion.persistentSessionMode, .zellij)

        session.setShellIntegrationAutoInject(true)
        XCTAssertTrue(session.shellIntegrationAutoInject)
        XCTAssertTrue(companion.shellIntegrationAutoInject)

        XCTAssertEqual(store.version, versionBefore, "Host/connection settings must not mutate TerminalAppearanceStore")
        let storeKeys = defaults.isolatedValues.keys.filter { $0.hasPrefix("airtty.terminal.") }
        XCTAssertTrue(storeKeys.isEmpty)
    }
}
