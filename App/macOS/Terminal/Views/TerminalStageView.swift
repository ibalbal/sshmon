import AppKit
import Foundation
import SwiftUI
import SwiftTerm
import SSHMonCore

private typealias Color = SwiftUI.Color

/// Pure, chrome-free remote SSH / Mesh terminal stage containing only the split tree / Metal canvas,
/// inline safety & prompt slots, and floating overlay pills.
///
/// Embedded inside `WorkbenchRootView` (which owns the single `38pt` top bar and single `26pt`
/// bottom status bar) and composed by legacy `SSHTerminalPane` for standalone detail columns.
struct TerminalStageView: View {
    let session: SSHTerminalSession
    private let canvasState: SSHTerminalSession.CanvasViewState
    private let splitContainer: TerminalSplitContainer<SSHTerminalSession>
    let hostState: HostState
    var tabs: [SSHTerminalSession] = []
    var availableServers: [ServerDefinition] = []
    var toggleSFTP: () -> Void = {}
    var selectTab: (TerminalTabID) -> Void = { _ in }
    var closeTab: (TerminalTabID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openTabInCurrentDirectory: ((TerminalTabID) -> Void)?
    var openServerTab: (UUID) -> Void = { _ in }
    var stepSession: ((Int) -> Void)?
    var selectSessionIndex: ((Int) -> Void)?
    let connect: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        session: SSHTerminalSession,
        hostState: HostState,
        tabs: [SSHTerminalSession] = [],
        availableServers: [ServerDefinition] = [],
        toggleSFTP: @escaping () -> Void = {},
        selectTab: @escaping (TerminalTabID) -> Void = { _ in },
        closeTab: @escaping (TerminalTabID) -> Void = { _ in },
        addSameServerTab: @escaping () -> Void = {},
        openTabInCurrentDirectory: ((TerminalTabID) -> Void)? = nil,
        openServerTab: @escaping (UUID) -> Void = { _ in },
        stepSession: ((Int) -> Void)? = nil,
        selectSessionIndex: ((Int) -> Void)? = nil,
        connect: @escaping () -> Void
    ) {
        self.session = session
        self.canvasState = session.canvasState
        self.splitContainer = session.splitContainer
        self.hostState = hostState
        self.tabs = tabs
        self.availableServers = availableServers
        self.toggleSFTP = toggleSFTP
        self.selectTab = selectTab
        self.closeTab = closeTab
        self.addSameServerTab = addSameServerTab
        self.openTabInCurrentDirectory = openTabInCurrentDirectory
        self.openServerTab = openServerTab
        self.stepSession = stepSession
        self.selectSessionIndex = selectSessionIndex
        self.connect = connect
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

    private var mint: Color { MonitorColor.mint }

    private var lineSeparator: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10)
    }

    private var pillBackground: Color {
        isDark ? Color(red: 0.16, green: 0.19, blue: 0.22) : Color(red: 0.92, green: 0.94, blue: 0.96)
    }

    func connectPane(_ target: SSHTerminalSession) {
        splitContainer.focus(target.id)
        if target === session && !splitContainer.hasSplits {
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

    var body: some View {
        let focusedPane = activePaneSession
        let singlePaneStarted = focusedPane.canvasState.hasStarted
        ZStack {
            canvasColor
            VStack(spacing: 0) {
                TerminalBroadcastSafetySlot(
                    splitContainer: splitContainer,
                    isDark: isDark,
                    primaryText: primaryText,
                    lineSeparator: lineSeparator
                )

                TerminalMultilinePasteSlot(
                    host: focusedPane.host,
                    isDark: isDark,
                    secondary: secondary,
                    mint: mint,
                    lineSeparator: lineSeparator
                )

                if !splitContainer.hasSplits {
                    TerminalSessionStatusBanner(
                        session: focusedPane,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )

                    TerminalInlineActionPromptsSlot(
                        session: focusedPane,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )

                    TerminalStickyCommandBannerSlot(
                        host: focusedPane.host,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                }

                ZStack(alignment: .bottomTrailing) {
                    if splitContainer.hasSplits, let rootNode = splitContainer.rootNode {
                        SSHSplitTreeView(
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
                            focusPane: { splitContainer.focus(focusedPane.id) }
                        )
                    } else {
                        unstartedEmptyState(for: focusedPane)

                        TerminalFloatingOverlayPills(
                            session: focusedPane,
                            isDark: isDark,
                            primaryText: primaryText,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            focusPane: { splitContainer.focus(focusedPane.id) }
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(primaryText)
        .onChange(of: colorScheme) { _, next in
            splitContainer.refreshAllPaneAppearances(isDark: next == .dark)
        }
        .onChange(of: session.tabID) { _, _ in
            splitContainer.refreshAllPaneAppearances(isDark: colorScheme == .dark)
            bindTabShortcuts()
        }
        .onChange(of: tabs.map(\.tabID)) { _, _ in bindTabShortcuts() }
        .onAppear {
            splitContainer.refreshAllPaneAppearances(isDark: colorScheme == .dark)
            bindTabShortcuts()
        }
    }

    private func bindTabShortcuts() {
        let tabID = session.tabID
        if let openTabInCurrentDirectory {
            session.onOpenTabInCurrentDirectory = { openTabInCurrentDirectory(tabID) }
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
                closeTab(session.tabID)
            case .stepTab(let delta):
                if let stepSession {
                    stepSession(delta)
                    return
                }
                let list = effectiveTabs
                guard list.count > 1,
                      let currentIdx = list.firstIndex(where: { $0.tabID == session.tabID }) else { return }
                let nextIdx = (currentIdx + delta % list.count + list.count) % list.count
                let target = list[nextIdx]
                target.splitContainer.markAllRead()
                selectTab(target.tabID)
            case .selectIndex(let oneBased):
                if let selectSessionIndex {
                    selectSessionIndex(oneBased)
                    return
                }
                let list = effectiveTabs
                guard !list.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (list.count - 1) : (oneBased - 1)
                guard list.indices.contains(targetIdx) else { return }
                let target = list[targetIdx]
                target.splitContainer.markAllRead()
                selectTab(target.tabID)
            }
        }
    }

    private func unstartedEmptyState(for target: SSHTerminalSession) -> some View {
        let server = hostState.server.id == target.server.id ? hostState.server : target.server
        let symbol = server.isPeerDirect ? "point.3.connected.trianglepath.dotted" : (server.jumpChannelID != nil || server.peerNodeID != nil ? "network" : "server.rack")
        return VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(secondary)
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(cleanLabel(server.displayName))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(primaryText)
                Group {
                    if target.isDemo {
                        Text("演示终端不会连接服务器")
                    } else if target.isPeerDirect {
                        Text("组网节点")
                    } else {
                        Text(verbatim: server.username.isEmpty ? server.host : "\(server.username)@\(server.host)")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(secondary)
            }
            Button {
                connectPane(target)
            } label: {
                Text(target.isDemo ? "预览终端" : (target.isPeerDirect ? "启动终端" : "连接 SSH"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SettingsPalette.onAccent)
                    .padding(.horizontal, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(mint)
            .controlSize(.regular)
            .disabled(!target.isDemo && !target.canStartConnection)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
