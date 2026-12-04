import AppKit
import Foundation
import SwiftUI
import SwiftTerm
import SSHMonCore

private typealias Color = SwiftUI.Color

struct SSHTerminalPane: View {
    let session: SSHTerminalSession
    private let canvasState: SSHTerminalSession.CanvasViewState
    private let splitContainer: TerminalSplitContainer
    let hostState: HostState
    var tabs: [SSHTerminalSession] = []
    var availableServers: [ServerDefinition] = []
    var monitorCollapsed = false
    var sftpExpanded = false
    var visibleColumns: [WorkspaceColumn] = [.monitor, .terminal]
    var toggleMonitorCollapsed: () -> Void = {}
    var toggleSFTP: () -> Void = {}
    var selectTab: (UUID) -> Void = { _ in }
    var closeTab: (UUID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openTabInCurrentDirectory: ((UUID) -> Void)?
    var openServerTab: (UUID) -> Void = { _ in }
    let connect: () -> Void
    let collapse: () -> Void
    var showsPin: Bool = false
    var isStandardWindow: Bool = false
    var showsTrafficLightInset: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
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
        selectTab: @escaping (UUID) -> Void = { _ in },
        closeTab: @escaping (UUID) -> Void = { _ in },
        addSameServerTab: @escaping () -> Void = {},
        openTabInCurrentDirectory: ((UUID) -> Void)? = nil,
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
        splitContainer.activeSession(fallback: session)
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
    private var mint: Color { MonitorColor.mint }
    private var lineSeparator: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10)
    }
    private var pillBackground: Color {
        isDark ? Color(red: 0.16, green: 0.19, blue: 0.22) : Color(red: 0.92, green: 0.94, blue: 0.96)
    }

    private func connectPane(_ target: SSHTerminalSession) {
        splitContainer.focus(target.id)
        if target === session && !splitContainer.hasSplits {
            connect()
            return
        }
        if target.isDemo {
            target.showPreview()
            target.terminal.requestFocusWhenAttached()
        } else if splitContainer.paneCount > 1 {
            target.start(focusOnConnect: true)
        } else if target.isPresented, let window = target.terminal.window ?? session.terminal.window, window.isVisible {
            target.activate(in: window, focus: true)
        } else {
            target.start(focusOnConnect: true)
        }
    }

    var body: some View {
        let focusedPane = activePaneSession
        let singlePaneStarted = focusedPane.canvasState.hasStarted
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
                    mint: mint,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion,
                    toggleMonitorCollapsed: toggleMonitorCollapsed,
                    toggleSFTP: toggleSFTP,
                    selectTab: selectTab,
                    closeTab: closeTab,
                    addSameServerTab: addSameServerTab,
                    openTabInCurrentDirectory: openTabInCurrentDirectory ?? { _ in },
                    openServerTab: openServerTab,
                    connect: { connectPane(focusedPane) },
                    collapse: collapse,
                    isStandardWindow: isStandardWindow,
                    showsTrafficLightInset: showsTrafficLightInset
                )
                .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }

                TerminalBroadcastSafetySlot(
                    splitContainer: splitContainer,
                    isDark: isDark,
                    primaryText: primaryText,
                    lineSeparator: lineSeparator
                )

                TerminalMultilinePasteSlot(
                    session: focusedPane,
                    isDark: isDark,
                    secondary: secondary,
                    mint: mint,
                    lineSeparator: lineSeparator
                )

                if !splitContainer.hasSplits {
                    TerminalInlineActionPromptsSlot(
                        session: focusedPane,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )

                    TerminalStickyCommandBannerSlot(
                        session: focusedPane,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                }

                ZStack(alignment: .bottomTrailing) {
                    if splitContainer.hasSplits, let rootNode = splitContainer.rootNode {
                        TerminalSplitTreeView(
                            node: rootNode,
                            splitContainer: splitContainer,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondary: secondary,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            connectPane: connectPane
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if singlePaneStarted {
                        TerminalEmulatorSurface(sessionID: focusedPane.id, view: focusedPane.terminal)
                            .equatable()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        TerminalFloatingOverlayPills(
                            session: focusedPane,
                            isDark: isDark,
                            primaryText: primaryText,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            connect: { connectPane(focusedPane) }
                        )
                    } else {
                        emptyState(for: focusedPane)

                        TerminalFloatingOverlayPills(
                            session: focusedPane,
                            isDark: isDark,
                            primaryText: primaryText,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            connect: { connectPane(focusedPane) }
                        )
                    }
                }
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
                    mint: mint,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion
                )
            }
        }
        .foregroundStyle(primaryText)
        .ignoresSafeArea()
        .onChange(of: colorScheme) { _, next in
            splitContainer.refreshAllPaneAppearances(isDark: next == .dark)
        }
        .onChange(of: session.id) { _, _ in
            splitContainer.refreshAllPaneAppearances(isDark: colorScheme == .dark)
            bindTabShortcuts()
        }
        .onChange(of: tabs.map(\.id)) { _, _ in bindTabShortcuts() }
        .onAppear {
            splitContainer.refreshAllPaneAppearances(isDark: colorScheme == .dark)
            bindTabShortcuts()
        }
    }

    private func bindTabShortcuts() {
        let sessionID = session.id
        if let openTabInCurrentDirectory {
            session.onOpenTabInCurrentDirectory = { openTabInCurrentDirectory(sessionID) }
        }
        session.onOpenSFTP = toggleSFTP
        if session.onOpenCommandPalette == nil {
            session.onOpenCommandPalette = {
                TerminalCommandPaletteController.shared.present(
                    activeSession: self.activePaneSession,
                    tabs: self.effectiveTabs,
                    availableServers: self.availableServers,
                    selectTab: self.selectTab,
                    openServerTab: self.openServerTab,
                    toggleSFTP: self.toggleSFTP
                )
            }
        }
        session.onTabShortcut = { action in
            switch action {
            case .newSameServerTab:
                addSameServerTab()
            case .closeCurrentTab:
                closeTab(session.id)
            case .stepTab(let delta):
                let list = effectiveTabs
                guard list.count > 1,
                      let currentIdx = list.firstIndex(where: { $0.id == session.id }) else { return }
                let nextIdx = (currentIdx + delta % list.count + list.count) % list.count
                let target = list[nextIdx]
                target.splitContainer.markAllRead()
                selectTab(target.id)
            case .selectIndex(let oneBased):
                let list = effectiveTabs
                guard !list.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (list.count - 1) : (oneBased - 1)
                guard list.indices.contains(targetIdx) else { return }
                let target = list[targetIdx]
                target.splitContainer.markAllRead()
                selectTab(target.id)
            }
        }
    }

    private func emptyState(for target: SSHTerminalSession) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal").font(.system(size: 24, weight: .light)).foregroundStyle(secondary)
            Text("连接到 " + cleanLabel(target.server.displayName)).font(.system(size: 13, weight: .medium))
            Text(target.isDemo ? "演示终端不会连接服务器" : (target.isPeerDirect ? "通过加密直连通道接入对端终端（无需配置 SSHD）" : "使用此服务器已保存的 SSH 配置"))
                .font(.system(size: 11)).foregroundStyle(secondary)
            Button(target.isDemo ? "预览终端" : (target.isPeerDirect ? "打开直连终端" : "连接 SSH")) {
                connectPane(target)
            }
            .buttonStyle(.bordered).tint(mint).controlSize(.regular)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
