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

    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.airtty.tests.p205b.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeLocalRequest(directory: String = "~/workspace/airtty") -> WorkbenchLaunchRequest {
        WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: directory,
            preset: .loginShell,
            customCommand: ""
        )
    }

    @MainActor
    private func makeLocalSession(
        request: WorkbenchLaunchRequest? = nil,
        isDemo: Bool,
        isDark: Bool = true,
        defaults: UserDefaults = .standard,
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
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let serverA = ServerDefinition(name: "b1-host-a", host: "203.0.113.10", username: "deploy")
        let serverB = ServerDefinition(name: "b1-host-b", host: "203.0.113.11", username: "ops")
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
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
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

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

        // 8. osc52Policy (mutated via remote2 + allowOSC52Clipboard forwarding setter)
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
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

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
        XCTAssertEqual(remote1.temporaryFontSizeDelta, 2)
        XCTAssertEqual(remote1.terminal.appearanceInput.effectiveFontSize, 15, accuracy: 0.01)
        XCTAssertEqual(store.fontSize, 13, "Per-session zoom must NEVER mutate TerminalAppearanceStore.fontSize")
        XCTAssertEqual(store.version, initialVersion)
        XCTAssertEqual(companion.fontSize, 13, "Per-session zoom must NOT propagate to split companion")
        XCTAssertEqual(remote2.fontSize, 13)
        XCTAssertEqual(local.fontSize, 13)

        // Companion terminal callback zooms ONLY companion (no forwarding back to primary)
        companion.terminal.fontAdjustment?(-1)
        XCTAssertEqual(companion.fontSize, 12)
        XCTAssertEqual(companion.temporaryFontSizeDelta, -1)
        XCTAssertEqual(remote1.fontSize, 15)
        XCTAssertEqual(store.fontSize, 13)

        // Local PTY zooms independently
        local.changeFont(by: 3)
        XCTAssertEqual(local.fontSize, 16)
        XCTAssertEqual(local.temporaryFontSizeDelta, 3)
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
        XCTAssertEqual(remote1.temporaryFontSizeDelta, 0)
        XCTAssertEqual(remote1.fontSize, 16)
        XCTAssertEqual(remote1.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
        XCTAssertEqual(companion.fontSize, 15, "Resetting remote1 must not reset companion")
        XCTAssertEqual(local.fontSize, 19, "Resetting remote1 must not reset local")

        companion.terminal.resetFontRequested?()
        XCTAssertEqual(companion.temporaryFontSizeDelta, 0)
        XCTAssertEqual(companion.fontSize, 16)

        local.resetFont()
        XCTAssertEqual(local.temporaryFontSizeDelta, 0)
        XCTAssertEqual(local.fontSize, 16)
        XCTAssertEqual(local.terminal.appearanceInput.effectiveFontSize, 16, accuracy: 0.01)
    }

    // MARK: - B4: Platform-owned 5 preferences preserved independently of TerminalAppearanceStore

    @MainActor
    func testB4_PlatformFivePreferencesRemainIndependentOfAppearanceStore() throws {
        _ = NSApplication.shared
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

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

        // LocalPTYSession still reads platform 5 preferences from its UserDefaults without mutating Store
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

        remote.toggleOptionAsMeta()
        remote.toggleAllowMouseReporting()
        remote.toggleAllowRightClickMouseReporting()
        remote.toggleCopyOnSelect()
        remote.toggleConfirmMultilinePaste()

        XCTAssertEqual(companion.optionAsMeta, remote.optionAsMeta)
        XCTAssertEqual(companion.allowMouseReporting, remote.allowMouseReporting)
        XCTAssertEqual(companion.allowRightClickMouseReporting, remote.allowRightClickMouseReporting)
        XCTAssertEqual(companion.copyOnSelect, remote.copyOnSelect)
        XCTAssertEqual(companion.confirmMultilinePaste, remote.confirmMultilinePaste)
        XCTAssertEqual(store.version, versionBefore, "Platform 5 preferences must not bump TerminalAppearanceStore.version")
    }

    // MARK: - B5: Host / connection settings (PersistentSessionMode & shellIntegrationAutoInject) preserved

    @MainActor
    func testB5_HostAndConnectionSettingsRemainIndependentOfAppearanceStore() throws {
        _ = NSApplication.shared
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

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
        let storeKeys = (defaults.persistentDomain(forName: suiteName) ?? [:]).keys.filter { $0.hasPrefix("airtty.terminal.") }
        XCTAssertTrue(storeKeys.isEmpty)
    }

    // MARK: - B6: Demo mode TerminalAppearanceStore is isolated from UserDefaults.standard

    @MainActor
    func testB6_DemoModeStoreIsCompletelyIsolatedFromUserDefaultsStandard() async throws {
        _ = NSApplication.shared
        let standard = UserDefaults.standard
        let beforeSnapshot = standard.dictionaryRepresentation().filter {
            $0.key.hasPrefix("airtty.terminal.") || $0.key.hasPrefix("terminal.")
        }

        let demoModel = AppModel(isDemo: true, autoLaunchMeshDaemon: false)
        let server = try XCTUnwrap(demoModel.servers.first)
        let demoRemote = try XCTUnwrap(demoModel.terminalSession(for: server.id))
        let demoLocal = makeLocalSession(
            request: makeLocalRequest(),
            isDemo: true,
            isDark: true,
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

        let afterSnapshot = standard.dictionaryRepresentation().filter {
            $0.key.hasPrefix("airtty.terminal.") || $0.key.hasPrefix("terminal.")
        }
        XCTAssertEqual(
            Set(afterSnapshot.keys),
            Set(beforeSnapshot.keys),
            "Demo mode must never add or remove terminal appearance keys in UserDefaults.standard"
        )
        for (key, beforeVal) in beforeSnapshot {
            guard let afterVal = afterSnapshot[key] else {
                XCTFail("Demo mode unexpectedly removed UserDefaults.standard key \(key)")
                continue
            }
            XCTAssertEqual(
                String(describing: afterVal),
                String(describing: beforeVal),
                "Demo mode must never modify UserDefaults.standard key \(key)"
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
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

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
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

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
        XCTAssertEqual(remote.osc52Policy, .allow)

        XCTAssertEqual(local.fontSize, 13)
        XCTAssertEqual(local.fontFamily, "auto")
        XCTAssertEqual(local.colorTheme, .adaptive)
        XCTAssertTrue(local.fontLigaturesEnabled)
        XCTAssertEqual(local.terminal.appearanceInput.scrollbackLines, 10_000)
        XCTAssertTrue(local.terminal.visualBellEnabled)
        XCTAssertEqual(local.terminal.osc52Policy, .allow)

        // Mutating via remote & local persists ONLY to airtty.terminal.*, never rewriting legacy keys
        remote.selectTheme(.tokyoNight)
        remote.selectFontFamily("sf_mono")
        remote.setFontLigaturesEnabled(false)
        remote.selectScrollbackLimit(25_000)
        remote.setVisualBellEnabled(false)
        remote.setOSC52Policy(.confirmToast)
        local.selectTheme(.solarizedDark)

        XCTAssertEqual(defaults.string(forKey: "airtty.terminal.themeIDLight"), TerminalColorTheme.solarizedDark.rawValue)
        XCTAssertEqual(defaults.string(forKey: "airtty.terminal.themeIDDark"), TerminalColorTheme.solarizedDark.rawValue)
        XCTAssertEqual(defaults.string(forKey: "airtty.terminal.fontFamily"), "sf_mono")
        XCTAssertEqual(defaults.object(forKey: "airtty.terminal.ligaturesEnabled") as? Bool, false)
        XCTAssertEqual(defaults.integer(forKey: "airtty.terminal.scrollbackLines"), 25_000)
        XCTAssertEqual(defaults.object(forKey: "airtty.terminal.visualBell") as? Bool, false)
        XCTAssertEqual(defaults.string(forKey: "airtty.terminal.osc52Policy"), TerminalOSC52Policy.confirmToast.rawValue)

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
        let previousAppearanceKey = UserDefaults.standard.object(forKey: "app.appearance.v1")
        defer {
            AppAppearanceStore.shared.set(previousAppearance)
            if let previousAppearanceKey {
                UserDefaults.standard.set(previousAppearanceKey, forKey: "app.appearance.v1")
            } else {
                UserDefaults.standard.removeObject(forKey: "app.appearance.v1")
            }
        }

        let serverA = ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "deploy")
        let serverB = ServerDefinition(name: "prod-db-02", host: "203.0.113.20", username: "postgres")
        let hostState = HostState(server: serverA, isDemo: true)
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
