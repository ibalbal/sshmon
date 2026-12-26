import SSHMonCore
import SwiftUI

/// Unified visible-only Workbench terminal stage host sharing ONE stable leaf host identity
/// (`TerminalStageLeafHost` → `TerminalEmulatorSurface`) across local ↔ remote switches,
/// single ↔ split tabs, and started ↔ unstarted remote panes.
///
/// Hidden tabs are never mounted (zero background `SIGWINCH` fan-out, zero extra GPU drawables).
/// Conforms to `Equatable` so 1 Hz telemetry publications from other servers never re-evaluate
/// the live Metal terminal hierarchy inside `WorkbenchRootView`.
struct WorkbenchTerminalStageHost: View, Equatable {
    struct RemoteConfiguration {
        let session: SSHTerminalSession
        let hostState: HostState
        let tabs: [SSHTerminalSession]
        let availableServers: [ServerDefinition]
        let toggleSFTP: () -> Void
        let selectTab: (TerminalTabID) -> Void
        let closeTab: (TerminalTabID) -> Void
        let addSameServerTab: () -> Void
        let openTabInCurrentDirectory: (TerminalTabID) -> Void
        let openServerTab: (UUID) -> Void
        let stepSession: (Int) -> Void
        let selectSessionIndex: (Int) -> Void
        let connect: () -> Void

        var effectiveTabs: [SSHTerminalSession] {
            tabs.isEmpty ? [session] : tabs
        }

        @MainActor
        func connectPane(_ target: SSHTerminalSession) {
            session.splitContainer.focus(target.id)
            if target === session && !session.splitContainer.hasSplits {
                connect()
                return
            }
            if target.isDemo {
                target.showPreview()
                target.terminal.requestFocusWhenAttached()
            } else {
                target.start(focusOnConnect: true)
            }
        }

        @MainActor
        func bindShortcuts() {
            TerminalStageView.bindShortcuts(
                session: session,
                effectiveTabs: effectiveTabs,
                availableServers: availableServers,
                toggleSFTP: toggleSFTP,
                selectTab: selectTab,
                closeTab: closeTab,
                addSameServerTab: addSameServerTab,
                openTabInCurrentDirectory: openTabInCurrentDirectory,
                openServerTab: openServerTab,
                stepSession: stepSession,
                selectSessionIndex: selectSessionIndex
            )
        }
    }

    enum Configuration {
        case remote(RemoteConfiguration)
        case local(tab: TerminalSplitContainer<LocalPTYSession>, restart: (TerminalPaneID) -> Void)

        @MainActor
        var rootNode: TerminalSplitTree.Node? {
            switch self {
            case .remote(let cfg): cfg.session.splitContainer.rootNode
            case .local(let tab, _): tab.rootNode
            }
        }

        @MainActor
        var tabID: TerminalTabID {
            switch self {
            case .remote(let cfg): cfg.session.tabID
            case .local(let tab, _): tab.id
            }
        }

        @MainActor
        var remoteTabIDs: [TerminalTabID] {
            switch self {
            case .remote(let cfg): cfg.tabs.map(\.tabID)
            case .local: []
            }
        }

        @MainActor
        var focusedPaneID: TerminalPaneID {
            switch self {
            case .remote(let cfg): cfg.session.splitContainer.displaySession.id
            case .local(let tab, _): tab.displaySession.id
            }
        }
    }

    let configuration: Configuration

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: WorkbenchTerminalStageHost, rhs: WorkbenchTerminalStageHost) -> Bool {
        switch (lhs.configuration, rhs.configuration) {
        case (.remote(let a), .remote(let b)):
            guard a.session === b.session,
                  a.hostState === b.hostState,
                  a.tabs.count == b.tabs.count,
                  a.availableServers.count == b.availableServers.count else {
                return false
            }
            for (x, y) in zip(a.tabs, b.tabs) where x !== y { return false }
            for (x, y) in zip(a.availableServers, b.availableServers)
                where x.id != y.id || x.name != y.name {
                return false
            }
            return true
        case (.local(let tabA, _), .local(let tabB, _)):
            return tabA === tabB
        default:
            return false
        }
    }

    private var appIsDark: Bool { colorScheme == .dark }

    private var isDark: Bool {
        switch configuration {
        case .remote(let cfg):
            cfg.session.canvasState.colorTheme.resolvesDark(appIsDark: appIsDark)
        case .local:
            appIsDark
        }
    }

    private var stageBackgroundColor: Color {
        switch configuration {
        case .remote(let cfg):
            Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(
                theme: cfg.session.canvasState.colorTheme,
                appIsDark: appIsDark
            ))
        case .local(let tab, _):
            WorkbenchLocalTerminalPane.canvasColor(for: tab.displaySession, colorScheme: colorScheme)
        }
    }

    private var primaryText: Color {
        isDark ? Color.white.opacity(0.93) : Color(red: 0.12, green: 0.15, blue: 0.18)
    }

    private var secondary: Color {
        isDark ? Color(red: 0.68, green: 0.71, blue: 0.74) : Color(red: 0.35, green: 0.39, blue: 0.42)
    }

    private var lineSeparator: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10)
    }

    private var pillBackground: Color {
        isDark ? Color(red: 0.16, green: 0.19, blue: 0.22) : Color(red: 0.92, green: 0.94, blue: 0.96)
    }

    var body: some View {
        ZStack {
            stageBackgroundColor
            VStack(spacing: 0) {
                stageTopSlots
                if let rootNode = configuration.rootNode {
                    WorkbenchUnifiedSplitTreeView(
                        node: rootNode,
                        configuration: configuration,
                        colorScheme: colorScheme,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        pillBackground: pillBackground,
                        lineSeparator: lineSeparator,
                        reduceMotion: reduceMotion
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .foregroundStyle(primaryText)
        .accessibilityIdentifier(WorkbenchStageAccessibility.terminalIdentifier(for: configuration.focusedPaneID))
        .onChange(of: colorScheme) { _, next in syncAppearance(isDark: next == .dark) }
        .onChange(of: configuration.tabID) { _, _ in
            syncAppearance(isDark: colorScheme == .dark)
            bindRemoteShortcutsIfNeeded()
        }
        .onChange(of: configuration.remoteTabIDs) { _, _ in bindRemoteShortcutsIfNeeded() }
        .onAppear {
            syncAppearance(isDark: colorScheme == .dark)
            bindRemoteShortcutsIfNeeded()
        }
    }

    @ViewBuilder
    private var stageTopSlots: some View {
        if case .remote(let cfg) = configuration {
            TerminalBroadcastSafetySlot(
                splitContainer: cfg.session.splitContainer,
                isDark: isDark,
                primaryText: primaryText,
                lineSeparator: lineSeparator
            )
            TerminalMultilinePasteSlot(
                host: cfg.session.splitContainer.displaySession.host,
                isDark: isDark,
                secondary: secondary,
                mint: MonitorColor.mint,
                lineSeparator: lineSeparator
            )
        }
    }

    private func syncAppearance(isDark: Bool) {
        switch configuration {
        case .remote(let cfg):
            cfg.session.splitContainer.refreshAllPaneAppearances(isDark: isDark)
        case .local(let tab, _):
            for pane in tab.panes {
                pane.refreshAppearance(isDark: isDark)
            }
        }
    }

    private func bindRemoteShortcutsIfNeeded() {
        if case .remote(let cfg) = configuration {
            cfg.bindShortcuts()
        }
    }
}
