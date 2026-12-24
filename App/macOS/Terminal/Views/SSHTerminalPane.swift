import Foundation
import SwiftUI
import SSHMonCore

private typealias Color = SwiftUI.Color

/// Standalone terminal column composing `TerminalTopToolbar` + pure `TerminalStageView` +
/// `TerminalBottomStatusBar` for legacy `ServerDetailColumnsStage` callers.
/// `WorkbenchRootView` mounts `WorkbenchRemoteTerminalStageHost` (`TerminalStageView`) directly
/// to avoid double toolbars and double bottom status bars.
struct SSHTerminalPane: View {
    let session: SSHTerminalSession
    private let canvasState: SSHTerminalSession.CanvasViewState
    private let splitContainer: TerminalSplitContainer<SSHTerminalSession>
    let hostState: HostState
    var tabs: [SSHTerminalSession] = []
    var availableServers: [ServerDefinition] = []
    var monitorCollapsed = false
    var sftpExpanded = false
    var visibleColumns: [WorkspaceColumn] = [.monitor, .terminal]
    var toggleMonitorCollapsed: () -> Void = {}
    var toggleSFTP: () -> Void = {}
    var selectTab: (TerminalTabID) -> Void = { _ in }
    var closeTab: (TerminalTabID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openTabInCurrentDirectory: ((TerminalTabID) -> Void)?
    var openServerTab: (UUID) -> Void = { _ in }
    let connect: () -> Void
    let collapse: () -> Void
    var showsPin: Bool = false
    var isStandardWindow: Bool = false
    var showsTrafficLightInset: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        session: SSHTerminalSession,
        hostState: HostState,
        tabs: [SSHTerminalSession] = [],
        availableServers: [ServerDefinition] = [],
        monitorCollapsed: Bool = false,
        sftpExpanded: Bool = false,
        visibleColumns: [WorkspaceColumn] = [.monitor, .terminal],
        toggleMonitorCollapsed: @escaping () -> Void = {},
        toggleSFTP: @escaping () -> Void = {},
        selectTab: @escaping (TerminalTabID) -> Void = { _ in },
        closeTab: @escaping (TerminalTabID) -> Void = { _ in },
        addSameServerTab: @escaping () -> Void = {},
        openTabInCurrentDirectory: ((TerminalTabID) -> Void)? = nil,
        openServerTab: @escaping (UUID) -> Void = { _ in },
        connect: @escaping () -> Void,
        collapse: @escaping () -> Void,
        showsPin: Bool = false,
        isStandardWindow: Bool = false,
        showsTrafficLightInset: Bool = false
    ) {
        self.session = session
        self.canvasState = session.canvasState
        self.splitContainer = session.splitContainer
        self.hostState = hostState
        self.tabs = tabs
        self.availableServers = availableServers
        self.monitorCollapsed = monitorCollapsed
        self.sftpExpanded = sftpExpanded
        self.visibleColumns = visibleColumns
        self.toggleMonitorCollapsed = toggleMonitorCollapsed
        self.toggleSFTP = toggleSFTP
        self.selectTab = selectTab
        self.closeTab = closeTab
        self.addSameServerTab = addSameServerTab
        self.openTabInCurrentDirectory = openTabInCurrentDirectory
        self.openServerTab = openServerTab
        self.connect = connect
        self.collapse = collapse
        self.showsPin = showsPin
        self.isStandardWindow = isStandardWindow
        self.showsTrafficLightInset = showsTrafficLightInset
    }

    private var activePaneSession: SSHTerminalSession {
        splitContainer.displaySession
    }

    private var effectiveTabs: [SSHTerminalSession] {
        tabs.isEmpty ? [session] : tabs
    }

    private var appIsDark: Bool { colorScheme == .dark }
    private var isDark: Bool { canvasState.colorTheme.resolvesDark(appIsDark: appIsDark) }

    private var canvasColor: Color {
        Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(theme: canvasState.colorTheme, appIsDark: appIsDark))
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

    var body: some View {
        let focusedPane = activePaneSession
        ZStack {
            canvasColor
            VStack(spacing: 0) {
                TerminalTopToolbar(
                    session: session,
                    activeSession: focusedPane,
                    splitContainer: splitContainer,
                    workspaceHostID: hostState.server.id,
                    effectiveTabs: effectiveTabs,
                    availableServers: availableServers,
                    monitorCollapsed: monitorCollapsed,
                    sftpExpanded: sftpExpanded,
                    visibleColumns: visibleColumns,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: MonitorColor.mint,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion,
                    toggleMonitorCollapsed: toggleMonitorCollapsed,
                    toggleSFTP: toggleSFTP,
                    selectTab: selectTab,
                    closeTab: closeTab,
                    addSameServerTab: addSameServerTab,
                    openTabInCurrentDirectory: openTabInCurrentDirectory ?? { _ in },
                    openServerTab: openServerTab,
                    connect: {
                        splitContainer.focus(focusedPane.id)
                        if focusedPane === session && !splitContainer.hasSplits {
                            connect()
                        } else {
                            focusedPane.start(focusOnConnect: true)
                        }
                    },
                    collapse: collapse,
                    isStandardWindow: isStandardWindow,
                    showsTrafficLightInset: showsTrafficLightInset
                )
                .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }

                TerminalStageView(
                    session: session,
                    hostState: hostState,
                    tabs: tabs,
                    availableServers: availableServers,
                    toggleSFTP: toggleSFTP,
                    selectTab: selectTab,
                    closeTab: closeTab,
                    addSameServerTab: addSameServerTab,
                    openTabInCurrentDirectory: openTabInCurrentDirectory,
                    openServerTab: openServerTab,
                    connect: connect
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                TerminalBottomStatusBar(
                    session: focusedPane,
                    splitPaneCount: splitContainer.paneCount,
                    isBroadcastInputEnabled: splitContainer.isBroadcastInputEnabled,
                    hostState: hostState,
                    monitorCollapsed: monitorCollapsed,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: MonitorColor.mint,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion
                )
            }
        }
        .foregroundStyle(primaryText)
        .ignoresSafeArea(.container, edges: .top)
    }
}
