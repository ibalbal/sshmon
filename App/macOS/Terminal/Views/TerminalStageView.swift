import AppKit
import Foundation
import SwiftUI
import SwiftTerm
import SSHMonCore

private typealias Color = SwiftUI.Color

/// Pure, chrome-free remote SSH / Mesh terminal stage containing only the unified split tree /
/// Metal canvas, inline safety & prompt slots, and floating overlay pills.
///
/// Always renders through `SSHSplitTreeView` (whether single-pane `.leaf` or multi-pane `.split`)
/// so started/unstarted and single/split transitions share one stable leaf host identity.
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

                if let rootNode = splitContainer.rootNode {
                    SSHSplitTreeView(
                        node: rootNode,
                        splitContainer: splitContainer,
                        hostState: hostState,
                        canvasColor: canvasColor,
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
                }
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
        Self.bindShortcuts(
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

    static func bindShortcuts(
        session: SSHTerminalSession,
        effectiveTabs: [SSHTerminalSession],
        availableServers: [ServerDefinition],
        toggleSFTP: @escaping () -> Void,
        selectTab: @escaping (TerminalTabID) -> Void,
        closeTab: @escaping (TerminalTabID) -> Void,
        addSameServerTab: @escaping () -> Void,
        openTabInCurrentDirectory: ((TerminalTabID) -> Void)?,
        openServerTab: @escaping (UUID) -> Void,
        stepSession: ((Int) -> Void)?,
        selectSessionIndex: ((Int) -> Void)?
    ) {
        let tabID = session.tabID
        if let openTabInCurrentDirectory {
            session.onOpenTabInCurrentDirectory = { openTabInCurrentDirectory(tabID) }
        }
        session.onOpenSFTP = toggleSFTP
        if session.onOpenCommandPalette == nil {
            session.onOpenCommandPalette = { [weak session] in
                guard let session else { return }
                TerminalCommandPaletteController.shared.present(
                    activeSession: session.splitContainer.displaySession,
                    tabs: effectiveTabs,
                    availableServers: availableServers,
                    selectTab: selectTab,
                    openServerTab: openServerTab,
                    toggleSFTP: toggleSFTP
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
                guard effectiveTabs.count > 1,
                      let currentIdx = effectiveTabs.firstIndex(where: { $0.tabID == session.tabID }) else { return }
                let nextIdx = (currentIdx + delta % effectiveTabs.count + effectiveTabs.count) % effectiveTabs.count
                let target = effectiveTabs[nextIdx]
                target.splitContainer.markAllRead()
                selectTab(target.tabID)
            case .selectIndex(let oneBased):
                if let selectSessionIndex {
                    selectSessionIndex(oneBased)
                    return
                }
                guard !effectiveTabs.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (effectiveTabs.count - 1) : (oneBased - 1)
                guard effectiveTabs.indices.contains(targetIdx) else { return }
                let target = effectiveTabs[targetIdx]
                target.splitContainer.markAllRead()
                selectTab(target.tabID)
            }
        }
    }
}
