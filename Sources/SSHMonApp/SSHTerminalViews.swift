import AppKit
import QuartzCore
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
    private var mint: Color {
        isDark ? Color(red: 0.49, green: 0.89, blue: 0.68) : Color(red: 0.08, green: 0.51, blue: 0.34)
    }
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
            target.terminal.window?.makeFirstResponder(target.terminal)
        } else if target.isPresented, let window = target.terminal.window ?? session.terminal.window, window.isVisible {
            target.activate(in: window, focus: true)
        } else {
            target.start(focusOnConnect: true)
        }
    }

    var body: some View {
        let focusedPane = activePaneSession
        let singlePaneStarted = (focusedPane === session) ? canvasState.hasStarted : focusedPane.hasStarted
        ZStack {
            TerminalGlass(isDark: isDark)
                .equatable()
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

                TerminalMultilinePasteSlot(
                    session: focusedPane,
                    isDark: isDark,
                    secondary: secondary,
                    mint: mint,
                    lineSeparator: lineSeparator
                )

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
        .onChange(of: tabs.map(\.id)) { _, _ in
            bindTabShortcuts()
        }
        .onAppear {
            splitContainer.refreshAllPaneAppearances(isDark: colorScheme == .dark)
            bindTabShortcuts()
        }
    }

    private func bindTabShortcuts() {
        let sessionID = session.id
        if let openTabInCurrentDirectory {
            session.onOpenTabInCurrentDirectory = {
                openTabInCurrentDirectory(sessionID)
            }
        }
        session.onOpenSFTP = toggleSFTP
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

private struct TerminalTopToolbar: View {
    let session: SSHTerminalSession
    let activeSession: SSHTerminalSession
    let splitContainer: TerminalSplitContainer
    let workspaceHostID: UUID
    let effectiveTabs: [SSHTerminalSession]
    let availableServers: [ServerDefinition]
    let monitorCollapsed: Bool
    let sftpExpanded: Bool
    let visibleColumns: [WorkspaceColumn]
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let toggleMonitorCollapsed: () -> Void
    let toggleSFTP: () -> Void
    let selectTab: (UUID) -> Void
    let closeTab: (UUID) -> Void
    let addSameServerTab: () -> Void
    let openTabInCurrentDirectory: (UUID) -> Void
    let openServerTab: (UUID) -> Void
    let connect: () -> Void
    let collapse: () -> Void
    var isStandardWindow: Bool = false
    var showsTrafficLightInset: Bool = false

    private var chipWidth: CGFloat {
        switch effectiveTabs.count {
        case ...2: return 168
        case 3: return 150
        default: return 132
        }
    }

    private var tabsContentWidth: CGFloat {
        let count = effectiveTabs.count
        guard count > 0 else { return 0 }
        return CGFloat(count) * chipWidth + CGFloat(max(0, count - 1)) * 5 + 2
    }

    private func shortcutLabel(forIndex index: Int, total: Int) -> String? {
        guard total > 1 else { return nil }
        if index < 8 {
            return "⌘\(index + 1)"
        }
        if index == total - 1 {
            return "⌘9"
        }
        return nil
    }

    var body: some View {
        let serverTabCounts: [UUID: Int] = {
            var counts: [UUID: Int] = [:]
            for t in effectiveTabs {
                counts[t.server.id, default: 0] += 1
            }
            return counts
        }()
        let sameServerOrdinals: [UUID: Int] = {
            var seenPerServer: [UUID: Int] = [:]
            var ordinals: [UUID: Int] = [:]
            for t in effectiveTabs {
                let next = (seenPerServer[t.server.id] ?? 0) + 1
                seenPerServer[t.server.id] = next
                ordinals[t.id] = next
            }
            return ordinals
        }()
        let hasMultipleServersInBar: Bool = {
            guard let firstID = effectiveTabs.first?.server.id else { return false }
            return effectiveTabs.contains { $0.server.id != firstID }
        }()

        HStack(spacing: 6) {
            Button(action: toggleMonitorCollapsed) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(monitorCollapsed ? secondary : mint)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help(monitorCollapsed ? "显示服务器监控面板" : "隐藏服务器监控面板（推宽终端）")
            .accessibilityLabel(monitorCollapsed ? "显示服务器监控" : "隐藏服务器监控")

            lineSeparator.frame(width: 1, height: 14)

            HStack(spacing: 3) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(Array(effectiveTabs.enumerated()), id: \.element.id) { index, tab in
                                if index > 0 {
                                    let prevTab = effectiveTabs[index - 1]
                                    let hideDivider = (prevTab.id == session.id) || (tab.id == session.id)
                                    lineSeparator
                                        .opacity(hideDivider ? 0 : 0.85)
                                        .frame(width: 1, height: 13)
                                }
                                TerminalTabChip(
                                    tab: tab,
                                    chipWidth: chipWidth,
                                    totalTabCount: effectiveTabs.count,
                                    sameServerTabCount: serverTabCounts[tab.server.id] ?? 1,
                                    sameServerOrdinal: sameServerOrdinals[tab.id] ?? 1,
                                    isWorkspaceServer: tab.server.id == workspaceHostID,
                                    hasMultipleServersInBar: hasMultipleServersInBar,
                                    shortcutLabel: shortcutLabel(forIndex: index, total: effectiveTabs.count),
                                    isSelected: tab.id == session.id,
                                    isDark: isDark,
                                    mint: mint,
                                    primaryText: primaryText,
                                    secondary: secondary,
                                    reduceMotion: reduceMotion,
                                    select: {
                                        tab.splitContainer.markAllRead()
                                        selectTab(tab.id)
                                    },
                                    openTabInCurrentDirectory: { openTabInCurrentDirectory(tab.id) },
                                    addSameServerTab: {
                                        if tab.id != session.id {
                                            tab.splitContainer.markAllRead()
                                            selectTab(tab.id)
                                        }
                                        addSameServerTab()
                                    },
                                    reconnectTab: {
                                        tab.splitContainer.markAllRead()
                                        selectTab(tab.id)
                                        tab.splitContainer.reconnectDisconnectedPanes(focusOnPrimaryTarget: true)
                                    },
                                    closeOtherTabs: {
                                        let otherIDs = effectiveTabs.filter { $0.id != tab.id }.map(\.id)
                                        if tab.id != session.id {
                                            tab.splitContainer.markAllRead()
                                            selectTab(tab.id)
                                        }
                                        for otherID in otherIDs {
                                            closeTab(otherID)
                                        }
                                    },
                                    close: { closeTab(tab.id) }
                                )
                                .id(tab.id)
                            }
                        }
                        .padding(.vertical, 5)
                    }
                    .frame(maxWidth: tabsContentWidth, alignment: .leading)
                    .onChange(of: session.id) { _, activeID in
                        session.splitContainer.markAllRead()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                            proxy.scrollTo(activeID, anchor: .center)
                        }
                    }
                }

                HStack(spacing: 1) {
                    Button(action: addSameServerTab) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(secondary)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help("在当前服务器（\(cleanLabel(session.server.displayName))）再开一个终端标签页（⌘T）")
                    .accessibilityLabel("当前服务器新开终端")

                    Menu {
                        Section("选择服务器打开终端（同步切换左侧监控）") {
                            ForEach(availableServers.isEmpty ? [session.server] : availableServers) { server in
                                Button {
                                    openServerTab(server.id)
                                } label: {
                                    HStack {
                                        Text(cleanLabel(server.displayName))
                                        if server.id == session.server.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "server.rack")
                                .font(.system(size: 10, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7, weight: .bold))
                        }
                        .foregroundStyle(secondary)
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("选择其他服务器打开终端标签页")
                    .accessibilityLabel("打开其他服务器终端")
                }
                .fixedSize()

                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            lineSeparator.frame(width: 1, height: 14)

            HStack(spacing: 2) {
                if !activeSession.isDemo && activeSession.status != .connected && activeSession.status != .preview {
                    TerminalConnectionActionButton(
                        session: activeSession,
                        mint: mint,
                        secondary: secondary,
                        connect: connect
                    )
                }

                Button(action: activeSession.findInOutput) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .disabled(!activeSession.hasStarted)
                .help("查找输出（⌘F）")
                .accessibilityLabel("查找终端输出")

                splitMenu

                Button(action: toggleSFTP) {
                    Image(systemName: sftpExpanded ? "folder.fill" : "folder")
                        .foregroundStyle(sftpExpanded ? mint : secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help(sftpExpanded ? "收起 SFTP 文件面板" : "打开此服务器的 SFTP 文件管理")
                .accessibilityLabel(sftpExpanded ? "收起 SFTP 文件面板" : "打开 SFTP 文件面板")

                appearanceMenu

                if !isStandardWindow || sftpExpanded {
                    Button(action: collapse) {
                        Image(systemName: "chevron.right.2")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(secondary)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help("收起终端面板（后台保持连接）")
                    .accessibilityLabel("收起终端面板")
                }
            }
        }
        .font(.system(size: 11))
        .padding(.leading, showsTrafficLightInset ? 74 : 10)
        .padding(.trailing, 10)
        .frame(height: 38)
    }

    private var splitMenu: some View {
        Menu {
            Button {
                _ = splitContainer.split(axis: .horizontal, from: activeSession.id)
            } label: {
                Label("向右分屏  ⌘D", systemImage: "rectangle.split.2x1")
            }
            .disabled(!splitContainer.canSplit)

            Button {
                _ = splitContainer.split(axis: .vertical, from: activeSession.id)
            } label: {
                Label("向下分屏  ⌘⇧D", systemImage: "rectangle.split.1x2")
            }
            .disabled(!splitContainer.canSplit)

            if splitContainer.hasSplits {
                Divider()
                Button {
                    splitContainer.focusNextPane()
                } label: {
                    Label("聚焦下一分屏  ⌥⌘→", systemImage: "arrow.right.square")
                }
                Button {
                    splitContainer.focusPreviousPane()
                } label: {
                    Label("聚焦上一分屏  ⌥⌘←", systemImage: "arrow.left.square")
                }
                Divider()
                Button(role: .destructive) {
                    _ = splitContainer.closePane(activeSession.id)
                } label: {
                    Label("关闭当前分屏  ⌘W", systemImage: "xmark.rectangle")
                }
            }
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(splitContainer.hasSplits ? mint : secondary)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("终端分屏（⌘D 向右分屏 / ⌘⇧D 向下分屏）")
        .accessibilityLabel("终端分屏菜单")
    }

    private var appearanceMenu: some View {
        Menu {
            if activeSession.status == .connected || activeSession.status == .connecting {
                let statusPrefix = activeSession.status == .connecting ? "正在连接" : "已连接"
                let linkKind = activeSession.connectionModeLabel
                let rttSuffix = activeSession.latencyMilliseconds.map { " (\($0) ms)" } ?? ""
                Text("\(statusPrefix) · \(linkKind)\(rttSuffix)")
                Button {
                    openTabInCurrentDirectory(session.id)
                } label: {
                    Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
                }
                Button(role: .destructive) {
                    activeSession.stopSinglePane()
                } label: {
                    Label(activeSession.isPeerDirect ? "断开当前直连连接" : "断开当前 SSH 连接", systemImage: "bolt.slash")
                }
                Divider()
            } else if !activeSession.isDemo {
                Button(action: connect) {
                    Label("重新连接终端", systemImage: "bolt.fill")
                }
                Divider()
            } else if activeSession.status == .preview {
                Button {
                    openTabInCurrentDirectory(session.id)
                } label: {
                    Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
                }
                Divider()
            }
            Menu("终端配色方案") {
                ForEach(TerminalColorTheme.allCases) { item in
                    Button {
                        session.selectTheme(item)
                    } label: {
                        HStack {
                            Text(item.title)
                            if session.colorTheme == item {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Menu("终端字体") {
                ForEach(SSHTerminalAppearance.availableFontOptions()) { option in
                    Button {
                        session.selectFontFamily(option.id)
                    } label: {
                        HStack {
                            Text(option.title)
                            if session.fontFamily == option.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Button("放大字号  ⌘+") { session.changeFont(by: 1) }
            Button("缩小字号  ⌘−") { session.changeFont(by: -1) }
            Button("恢复默认字号 (\(Int(SSHTerminalAppearance.defaultFontSize))pt)  ⌘0", action: session.resetFont)
            Toggle("GPU 硬件加速渲染 (Metal)", isOn: Binding(
                get: { session.metalRendererEnabled },
                set: { enabled in
                    session.setMetalRendererEnabled(enabled)
                }
            ))
            Divider()
            Menu("交互与剪贴板") {
                Toggle("将 Option 作为 Meta 键", isOn: Binding(
                    get: { session.optionAsMeta },
                    set: { enabled in
                        if session.optionAsMeta != enabled {
                            session.toggleOptionAsMeta()
                        }
                    }
                ))
                Toggle("划选松手自动复制", isOn: Binding(
                    get: { session.copyOnSelect },
                    set: { enabled in
                        if session.copyOnSelect != enabled {
                            session.toggleCopyOnSelect()
                        }
                    }
                ))
                Toggle("允许远程应用写入剪贴板 (OSC 52)", isOn: Binding(
                    get: { session.allowOSC52Clipboard },
                    set: { enabled in
                        if session.allowOSC52Clipboard != enabled {
                            session.toggleAllowOSC52Clipboard()
                        }
                    }
                ))
                Toggle("向远程上报鼠标事件（关闭可在 tmux/vim 直接划选）", isOn: Binding(
                    get: { session.allowMouseReporting },
                    set: { enabled in
                        if session.allowMouseReporting != enabled {
                            session.toggleAllowMouseReporting()
                        }
                    }
                ))
                Toggle("右键透传给远程应用（Shift+右键仍弹菜单）", isOn: Binding(
                    get: { session.allowRightClickMouseReporting },
                    set: { enabled in
                        if session.allowRightClickMouseReporting != enabled {
                            session.toggleAllowRightClickMouseReporting()
                        }
                    }
                ))
                Toggle("粘贴多行命令前确认", isOn: Binding(
                    get: { session.confirmMultilinePaste },
                    set: { enabled in
                        if session.confirmMultilinePaste != enabled {
                            session.toggleConfirmMultilinePaste()
                        }
                    }
                ))
            }
            Menu("连接保持与重连") {
                Toggle("断线或恢复网络后自动重连", isOn: Binding(
                    get: { session.autoReconnectEnabled },
                    set: { enabled in
                        if session.autoReconnectEnabled != enabled {
                            session.toggleAutoReconnect()
                        }
                    }
                ))
                Toggle("防空闲超时断开 (Anti-Idle)", isOn: Binding(
                    get: { session.antiIdleEnabled },
                    set: { enabled in
                        if session.antiIdleEnabled != enabled {
                            session.toggleAntiIdle()
                        }
                    }
                ))
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(activeSession.colorTheme == .adaptive ? secondary : mint)
                .frame(width: 24, height: 24)
                .overlay(alignment: .bottomTrailing) {
                    if activeSession.status == .connected {
                        Circle()
                            .fill(mint)
                            .frame(width: 5, height: 5)
                            .padding(2.5)
                    }
                }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("终端会话控制、配色与字体选项")
        .accessibilityLabel("终端会话与外观设置")
    }
}

private struct TerminalMultilinePasteSlot: View {
    let session: SSHTerminalSession
    let isDark: Bool
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        if let pending = session.pendingMultilinePaste {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("确认粘贴 \(pending.lineCount) 行内容到终端？")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !pending.preview.isEmpty {
                        Text(pending.preview)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                Button("粘贴") {
                    session.confirmPendingMultilinePaste()
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .controlSize(.mini)

                Button("粘贴且不再提示") {
                    session.confirmPendingMultilinePaste(disableFuturePrompts: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("取消") {
                    session.cancelPendingMultilinePaste()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(isDark ? 0.12 : 0.09))
            .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
        }
    }
}

private struct TerminalFloatingOverlayPills: View {
    let session: SSHTerminalSession
    let isDark: Bool
    let primaryText: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let connect: () -> Void

    private var isDisconnectedAfterStart: Bool {
        !session.isDemo && session.hasStarted && (session.status == .ended || session.status == .failed)
    }

    var body: some View {
        HStack(spacing: 8) {
            if session.copiedBannerVisible {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text("已复制")
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .foregroundStyle(isDark ? Color.white : primaryText)
                .background(mint.opacity(isDark ? 0.24 : 0.16), in: Capsule())
                .overlay { Capsule().strokeBorder(mint.opacity(0.55), lineWidth: 0.75) }
                .transition(.opacity)
            }

            if session.isAutoReconnecting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("自动重连中 (\(max(1, session.autoReconnectAttempt))/5)…")
                    Button("取消") {
                        session.cancelAutoReconnect()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(mint)
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .foregroundStyle(primaryText)
                .background(pillBackground, in: Capsule())
                .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
                .transition(.opacity)
            }

            if isDisconnectedAfterStart && LocalNetworkPermissionService.isLikelyLocalNetworkPermissionError(session.message) {
                Button {
                    LocalNetworkPermissionService.shared.openLocalNetworkSettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "network.badge.shield.half.filled")
                        Text("打开本地网络设置…")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .foregroundStyle(isDark ? Color.white : primaryText)
                    .background(Color.orange.opacity(isDark ? 0.24 : 0.15), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.orange.opacity(0.55), lineWidth: 0.75) }
                }
                .buttonStyle(.plain)
                .help("在 macOS 系统设置中授予 SSH Mon「本地网络」访问权限")
                .transition(.opacity)
            }

            if isDisconnectedAfterStart {
                Button(action: connect) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text(session.status == .failed ? "连接已中断 · 点击重连" : "会话已结束 · 点击重连")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .foregroundStyle(isDark ? Color.white : primaryText)
                    .background(mint.opacity(isDark ? 0.22 : 0.14), in: Capsule())
                    .overlay { Capsule().strokeBorder(mint.opacity(0.55), lineWidth: 0.75) }
                }
                .buttonStyle(.plain)
                .help("立即重新连接 SSH 终端（或直接按回车键）")
                .accessibilityLabel("重新连接终端")
                .transition(.opacity)
            }

            if session.historyOffset > 0 {
                Button(action: session.returnToLatest) {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.down")
                        Text(session.hasNewOutput ? "有新输出 · 返回最新" : "返回最新")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .foregroundStyle(primaryText)
                    .background(pillBackground, in: Capsule())
                    .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
                }
                .buttonStyle(.plain)
                .help("返回最新输出并恢复跟随")
                .accessibilityLabel(session.hasNewOutput ? "有新输出，返回最新" : "返回最新输出")
                .transition(.opacity)
            }
        }
        .padding(.trailing, 16)
        .padding(.bottom, 8)
        .animation(
            reduceMotion ? nil : .easeOut(duration: 0.16),
            value: session.historyOffset > 0 || isDisconnectedAfterStart || session.copiedBannerVisible || session.isAutoReconnecting
        )
    }
}

private struct TerminalBottomStatusBar: View {
    let session: SSHTerminalSession
    var splitPaneCount: Int = 1
    let hostState: HostState
    let monitorCollapsed: Bool
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color
    let reduceMotion: Bool

    private var warmAmber: Color {
        Color(red: 0.98, green: 0.62, blue: 0.22)
    }
    private var skyBlue: Color {
        Color(red: 0.33, green: 0.68, blue: 0.98)
    }

    var body: some View {
        HStack(spacing: 8) {
            SSHLightningStatusIndicator(
                session: session,
                primaryText: primaryText,
                mint: mint,
                secondary: secondary,
                reduceMotion: reduceMotion
            )

            if monitorCollapsed {
                Spacer(minLength: 6)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    CollapsedMonitorTelemetryStrip(
                        hostState: hostState,
                        now: context.date,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                }
                .transition(.opacity)
            }

            Spacer(minLength: 6)

            HStack(spacing: 8) {
                foregroundActivityStatusPill

                if splitPaneCount > 1 {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 8.5, weight: .medium))
                        Text("\(splitPaneCount) 分屏")
                            .monospacedDigit()
                    }
                    .foregroundStyle(mint.opacity(0.9))
                    .fixedSize(horizontal: true, vertical: false)
                }

                if session.historyOffset > 0 {
                    Text("历史 · 距最新 \(session.historyOffset) 行")
                        .foregroundStyle(mint)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if session.hasStarted {
                    TerminalDimensionsReadout(dimensionsState: session.dimensionsState)
                }
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(secondary)
        .padding(.horizontal, 14)
        .frame(height: 26)
        .overlay(alignment: .top) { lineSeparator.frame(height: 0.5) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: monitorCollapsed)
    }

    @ViewBuilder
    private var foregroundActivityStatusPill: some View {
        switch session.tabActivityState {
        case .runningCommand:
            HStack(spacing: 4) {
                Circle()
                    .fill(warmAmber)
                    .frame(width: 5.5, height: 5.5)
                Text("运行中\(session.activeCommand.isEmpty ? "" : " · " + session.activeCommand)")
                    .foregroundStyle(warmAmber)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .interactiveIdle:
            HStack(spacing: 3.5) {
                Text("✦")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(skyBlue)
                Text("待输入\(session.activeCommand.isEmpty ? "" : " · " + session.activeCommand)")
                    .foregroundStyle(skyBlue)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .interactiveTUI:
            HStack(spacing: 4) {
                Image(systemName: "apple.terminal")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)
                Text("全屏交互\(session.activeCommand.isEmpty ? "" : " · " + session.activeCommand)")
                    .foregroundStyle(MonitorColor.blue)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .idlePrompt:
            Text("空闲")
                .foregroundStyle(secondary)
                .fixedSize(horizontal: true, vertical: false)

        case .unstarted, .connecting, .abnormal:
            EmptyView()
        }
    }
}

private struct TerminalDimensionsReadout: View {
    let dimensionsState: SSHTerminalSession.ViewportDimensionsState

    var body: some View {
        Text("\(dimensionsState.columns) × \(dimensionsState.rows)")
            .monospacedDigit()
            .fixedSize(horizontal: true, vertical: false)
    }
}

private struct CollapsedMonitorTelemetryStrip: View {
    let hostState: HostState
    let now: Date
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        let hasLiveOrCached = hostState.isDemo || hostState.isMonitoring || hostState.snapshot != nil
        if hasLiveOrCached {
            let fresh = hostState.isDemo || (hostState.isMonitoring && !hostState.isStale(at: now))
            let cpuVal: Double? = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 24.6)
                : hostState.snapshot?.cpu?.overallPercent
            let memUsage = hostState.snapshot?.memory.flatMap { $0.totalBytes > 0 ? $0 : nil }
            let memVal: Double? = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 38.2)
                : memUsage?.usedPercent
            let cpuPoints: [MetricPoint] = hostState.isDemo
                ? HostState.demoSparklinePoints(
                    hostState.demoMaximum
                        ? [98.0, 99.0, 100.0, 99.0, 100.0, 100.0]
                        : [18.0, 17.0, 22.0, 20.0, 25.0, 19.0, 23.0, 26.0, 22.0, 24.6],
                    endingAt: now
                )
                : hostState.cpuHistory
            let memPoints: [MetricPoint] = hostState.isDemo
                ? HostState.demoSparklinePoints(
                    hostState.demoMaximum
                        ? [99.0, 100.0, 100.0, 100.0, 100.0, 100.0]
                        : [36.5, 36.8, 37.1, 37.4, 37.9, 38.0, 38.1, 38.2],
                    endingAt: now
                )
                : hostState.memoryHistory
            let cpuChartColor: Color = !fresh ? secondary : ((cpuVal ?? 0) >= 85 ? MonitorColor.copper : mint)
            let cpuValueColor: Color = !fresh ? secondary : ((cpuVal ?? 0) >= 85 ? MonitorColor.copper : mint)
            let memChartColor: Color = !fresh ? secondary : ((memVal ?? 0) >= 90 ? MonitorColor.copper : MonitorColor.blue)
            let memValueColor: Color = !fresh ? secondary : ((memVal ?? 0) >= 90 ? MonitorColor.copper : primaryText)
            let upText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "1.2 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.transmitBytesPerSecond)
            let downText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "8.6 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.receiveBytesPerSecond)

            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("CPU")
                        .foregroundStyle(secondary)
                        .fixedSize()
                    Sparkline(points: cpuPoints, color: cpuChartColor, ceiling: 100, lineWidth: 1.25, showBaseline: true)
                        .frame(width: 54, height: 13)
                    Text(MetricFormat.percent(cpuVal))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(cpuValueColor)
                        .frame(width: 44, alignment: .trailing)
                }
                .help(cpuVal.map { "CPU 使用率 \(MetricFormat.percent($0))" } ?? "CPU 使用率")

                lineSeparator.frame(width: 1, height: 11)

                HStack(spacing: 4) {
                    Text("内存")
                        .foregroundStyle(secondary)
                        .fixedSize()
                    Sparkline(points: memPoints, color: memChartColor, ceiling: 100, lineWidth: 1.25, showBaseline: true)
                        .frame(width: 54, height: 13)
                    Text(MetricFormat.percent(memVal))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(memValueColor)
                        .frame(width: 44, alignment: .trailing)
                }
                .help(memUsage.map { "已用 \(MetricFormat.bytes($0.usedBytes)) / 总量 \(MetricFormat.bytes($0.totalBytes))" } ?? "内存使用率")

                lineSeparator.frame(width: 1, height: 11)

                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 8, weight: .semibold))
                        Text(upText)
                            .monospacedDigit()
                            .frame(width: 58, alignment: .trailing)
                    }
                    .foregroundStyle(fresh ? mint : secondary)

                    HStack(spacing: 2) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 8, weight: .semibold))
                        Text(downText)
                            .monospacedDigit()
                            .frame(width: 58, alignment: .trailing)
                    }
                    .foregroundStyle(fresh ? MonitorColor.blue : secondary)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background((isDark ? Color.white : Color.black).opacity(0.045), in: Capsule())
        } else {
            Button {
                hostState.connectSelected?()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "play.fill").font(.system(size: 7.5))
                    Text(hostState.connecting ? "正在连接监控…" : "开启实时监控指标")
                }
                .foregroundStyle(hostState.connecting ? MonitorColor.copper : mint)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(mint.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(hostState.connecting)
            .help("开启 \(cleanLabel(hostState.title)) 的 CPU / 内存 / 网络实时采集")
        }
    }
}

private struct TerminalTabChip: View {
    let tab: SSHTerminalSession
    let chipWidth: CGFloat
    let totalTabCount: Int
    let sameServerTabCount: Int
    let sameServerOrdinal: Int
    let isWorkspaceServer: Bool
    let hasMultipleServersInBar: Bool
    let shortcutLabel: String?
    let isSelected: Bool
    let isDark: Bool
    let mint: Color
    let primaryText: Color
    let secondary: Color
    let reduceMotion: Bool
    let select: () -> Void
    let openTabInCurrentDirectory: () -> Void
    let addSameServerTab: () -> Void
    let reconnectTab: () -> Void
    let closeOtherTabs: () -> Void
    let close: () -> Void
    @State private var hovered = false
    @State private var closeHovered = false

    private var displayPane: SSHTerminalSession {
        tab.splitContainer.displaySession
    }
    private var activityState: SSHTerminalSession.TabActivityState {
        displayPane.tabActivityState
    }
    private var isAbnormal: Bool {
        activityState == .abnormal
    }
    private var coralRed: Color {
        Color(red: 0.95, green: 0.37, blue: 0.37)
    }
    private var skyBlue: Color {
        Color(red: 0.33, green: 0.68, blue: 0.98)
    }
    private var warmAmber: Color {
        Color(red: 0.98, green: 0.62, blue: 0.22)
    }
    private var showsUnreadCompletionHighlight: Bool {
        !isSelected
            && tab.splitContainer.anyCompletedUnreadTask
            && (activityState == .interactiveIdle || activityState == .idlePrompt)
    }
    private var tooltipServerTitle: String {
        guard sameServerTabCount > 1 else { return tab.tabServerTitle }
        let badgeIndex = tab.instanceNumber > 1 ? tab.instanceNumber : sameServerOrdinal
        return "\(tab.tabServerTitle) #\(badgeIndex)"
    }
    private func isPathLabel(_ primary: String) -> Bool {
        guard displayPane.activeCommand.isEmpty else { return false }
        return primary.hasPrefix("~/") || primary.hasPrefix("/") || primary.contains("\\")
    }
    private var surfaceFill: Color {
        if isSelected {
            return isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.065)
        }
        if showsUnreadCompletionHighlight {
            return hovered ? mint.opacity(0.12) : mint.opacity(0.08)
        }
        if hovered {
            return isDark ? Color.white.opacity(0.048) : Color.black.opacity(0.038)
        }
        return .clear
    }
    private var borderStroke: Color {
        if showsUnreadCompletionHighlight {
            return mint.opacity(0.24)
        }
        guard isSelected else { return .clear }
        if isAbnormal {
            return coralRed.opacity(0.32)
        }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.075)
    }
    private var activeUnderlineTint: Color {
        switch activityState {
        case .abnormal:
            return coralRed
        case .connecting, .runningCommand:
            return warmAmber
        case .interactiveIdle:
            return skyBlue
        case .interactiveTUI:
            return MonitorColor.blue
        case .idlePrompt, .unstarted:
            return mint
        }
    }

    var body: some View {
        let pane = displayPane
        let label = pane.tabDisplayLabel(
            ordinal: sameServerOrdinal,
            sameServerCount: sameServerTabCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )

        HStack(spacing: 4) {
            Button(action: select) {
                HStack(spacing: 5) {
                    statusIndicator
                        .frame(width: 14, height: 14, alignment: .center)

                    HStack(spacing: 3.5) {
                        if let badge = label.badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(secondary.opacity(0.75))
                                .fixedSize()
                        }

                        if let serverPrefix = label.serverPrefix {
                            Text(serverPrefix)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(secondary.opacity(0.72))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("·")
                                .font(.system(size: 10))
                                .foregroundStyle(secondary.opacity(0.45))
                                .fixedSize()
                        }

                        Text(label.primary)
                            .font(.system(size: 11.5, weight: isSelected ? .medium : .regular, design: label.isMonospaced ? .monospaced : .default))
                            .foregroundStyle(isSelected ? primaryText : secondary.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(isPathLabel(label.primary) ? .middle : .tail)
                            .layoutPriority(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltipText)

            ZStack {
                if hovered {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(closeHovered ? primaryText : secondary.opacity(0.78))
                            .frame(width: 15, height: 15)
                            .background(
                                Circle()
                                    .fill(closeHovered ? (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)) : .clear)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { closeHovered = $0 }
                    .help("关闭标签页并断开此连接（⌘W）")
                    .accessibilityLabel("关闭并断开 \(tab.tabServerTitle) 标签页")
                } else if let shortcutLabel {
                    Text(shortcutLabel)
                        .font(.system(size: 9, weight: .regular, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(secondary.opacity(isSelected ? 0.50 : 0.34))
                        .lineLimit(1)
                }
            }
            .frame(width: 18, height: 18, alignment: .center)
            .padding(.trailing, 5)
        }
        .frame(width: chipWidth, height: 27)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(surfaceFill)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 0.65)
        }
        .overlay(alignment: .bottom) {
            if isSelected {
                Capsule()
                    .fill(activeUnderlineTint.opacity(isDark ? 0.85 : 0.92))
                    .frame(height: 1.5)
                    .padding(.horizontal, 9)
            }
        }
        .onHover { isHovering in
            hovered = isHovering
            if !isHovering { closeHovered = false }
        }
        .contextMenu {
            Button {
                openTabInCurrentDirectory()
            } label: {
                Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
            }
            .disabled(!pane.hasStarted)
            Button {
                addSameServerTab()
            } label: {
                Label("新建空白标签页", systemImage: "plus.square.on.square")
            }
            Divider()
            if let currentPath = tab.currentWorkingDirectoryForNewTab, !currentPath.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(currentPath, forType: .string)
                } label: {
                    Label("复制当前远程路径", systemImage: "doc.on.doc")
                }
            }
            Button {
                pane.clearScreen()
            } label: {
                Label("清屏并清空回滚", systemImage: "eraser")
            }
            .disabled(!pane.hasStarted)
            if !pane.isDemo && (pane.status == .ended || pane.status == .failed || pane.status == .idle) {
                Button {
                    reconnectTab()
                } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }
            }
            Divider()
            if totalTabCount > 1 {
                Button(role: .destructive) {
                    closeOtherTabs()
                } label: {
                    Label("关闭其他标签页", systemImage: "xmark.square")
                }
            }
            Button(role: .destructive) {
                close()
            } label: {
                Label("关闭标签页", systemImage: "xmark.circle")
            }
        }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if tab.splitContainer.anyBellActive {
            Image(systemName: "bell.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(warmAmber)
        } else {
            switch activityState {
            case .connecting:
                ITermMicroSpinner(tint: warmAmber, paused: reduceMotion)

            case .runningCommand:
                ITermMicroSpinner(tint: warmAmber, paused: reduceMotion)

            case .interactiveIdle:
                if !isSelected && tab.splitContainer.anyCompletedUnreadTask {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(mint)
                        .help("后台任务已完成，等待输入")
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(skyBlue)
                        .help("交互式 CLI 空闲等待输入")
                }

            case .interactiveTUI:
                Image(systemName: "apple.terminal")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)

            case .idlePrompt:
                if !isSelected && tab.splitContainer.anyCompletedUnreadTask {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(mint)
                        .help("后台命令已执行完成")
                } else if !isSelected && tab.splitContainer.anyUnreadOutput {
                    Circle()
                        .fill(skyBlue)
                        .frame(width: 6, height: 6)
                        .shadow(color: skyBlue.opacity(0.45), radius: 2)
                        .help("后台终端有新输出")
                } else {
                    Circle()
                        .fill(isSelected ? mint.opacity(0.9) : secondary.opacity(0.40))
                        .frame(width: 5.5, height: 5.5)
                }

            case .abnormal:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(coralRed)

            case .unstarted:
                Circle()
                    .strokeBorder(secondary.opacity(0.45), lineWidth: 1.2)
                    .frame(width: 6, height: 6)
            }
        }
    }

    private var tooltipText: String {
        let pane = displayPane
        var parts = [tooltipServerTitle, pane.tabActivitySubtitle]
        if !pane.remoteDirectory.isEmpty && !pane.tabActivitySubtitle.contains(pane.remoteDirectory) {
            parts.append(pane.remoteDirectory)
        }
        return parts.joined(separator: " · ")
    }
}

/// Crisp 8-spoke macOS / iTerm2 micro-activity wheel (`11×11` pt).
/// Only mounted while `.connecting` or `.runningCommand`, consuming 0% CPU when idle.
private struct ITermMicroSpinner: View {
    let tint: Color
    let paused: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: paused)) { context in
            let step = paused
                ? 0
                : Int(floor(context.date.timeIntervalSinceReferenceDate * 12.0)) % 8
            Canvas { graphics, size in
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                let innerR = min(size.width, size.height) * 0.24
                let outerR = min(size.width, size.height) * 0.46
                for index in 0..<8 {
                    let age = (step - index + 8) % 8
                    let alpha = max(0.16, 1.0 - Double(age) * 0.115)
                    let angle = Double(index) * (.pi / 4.0) - (.pi / 2.0)
                    let p0 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * innerR,
                        y: center.y + CGFloat(sin(angle)) * innerR
                    )
                    let p1 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * outerR,
                        y: center.y + CGFloat(sin(angle)) * outerR
                    )
                    var spoke = Path()
                    spoke.move(to: p0)
                    spoke.addLine(to: p1)
                    graphics.stroke(
                        spoke,
                        with: .color(tint.opacity(alpha)),
                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
                    )
                }
            }
            .frame(width: 11, height: 11)
        }
    }
}

private struct TerminalConnectionActionButton: View {
    let session: SSHTerminalSession
    let mint: Color
    let secondary: Color
    let connect: () -> Void
    @State private var hovered = false

    var body: some View {
        switch session.status {
        case .connecting:
            Button { session.stopSinglePane() } label: {
                if hovered {
                    Image(systemName: "nosign")
                        .foregroundStyle(.red)
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("正在建立 SSH 连接 · 点击取消")
            .accessibilityLabel("取消正在进行的 SSH 连接")

        case .connected:
            Button { session.stopSinglePane() } label: {
                Image(systemName: hovered ? "nosign" : "powerplug.fill")
                    .foregroundStyle(hovered ? .red : mint)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help(session.isPeerDirect ? "直连终端已连接 · 点击中断连接" : "SSH 已连接 · 点击中断连接")
            .accessibilityLabel(session.isPeerDirect ? "中断直连终端" : "中断 SSH 连接")

        case .ended, .failed:
            Button(action: connect) {
                Image(systemName: hovered ? "powerplug.fill" : "nosign")
                    .foregroundStyle(hovered ? mint : (session.status == .failed ? .red : .orange))
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("SSH 连接已中断 · 点击重新连接")
            .accessibilityLabel("重新连接 SSH")

        case .idle, .preview:
            Button(action: connect) {
                Image(systemName: hovered ? "powerplug.fill" : "powerplug")
                    .foregroundStyle(hovered ? mint : secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("连接 SSH 终端")
            .accessibilityLabel("连接 SSH 终端")
        }
    }
}

private struct SSHLightningStatusIndicator: View {
    let session: SSHTerminalSession
    let primaryText: Color
    let mint: Color
    let secondary: Color
    let reduceMotion: Bool
    @State private var blinking = false

    private var isAbnormal: Bool {
        !session.isDemo && (session.status == .failed || (session.hasStarted && session.status == .ended))
    }
    private var shouldBlinkAlert: Bool {
        !reduceMotion && isAbnormal
    }

    private var iconName: String {
        switch session.status {
        case .connected, .connecting, .preview:
            return "bolt.fill"
        case .ended, .failed:
            return "bolt.slash.fill"
        case .idle:
            return "bolt.fill"
        }
    }

    private var iconTint: Color {
        if session.bellActive { return MonitorColor.text }
        if isAbnormal { return .red }
        switch session.status {
        case .connected, .preview: return mint
        case .connecting: return .orange
        case .failed, .ended: return .red
        case .idle: return secondary.opacity(0.45)
        }
    }

    private func latencyTint(for ms: Int) -> Color {
        if ms < 50 {
            return mint
        }
        if ms <= 150 {
            return Color(red: 0.98, green: 0.62, blue: 0.22)
        }
        return Color(red: 0.95, green: 0.37, blue: 0.37)
    }

    private var connectedEndpointLabel: String {
        if session.isPeerDirect {
            return cleanLabel(session.server.displayName)
        }
        let hostPart = (session.isDemo && session.server.host == "demo.invalid")
            ? cleanLabel(session.server.displayName)
            : cleanLabel(session.server.host)
        return "\(session.userLabel)@\(hostPart)"
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(iconTint)
                .scaleEffect(session.bellActive ? 1.25 : 1.0)
                .opacity(shouldBlinkAlert ? (blinking ? 0.22 : 1.0) : 1.0)
                .shadow(color: isAbnormal ? Color.red.opacity(shouldBlinkAlert && blinking ? 0.1 : 0.55) : .clear, radius: 2.5)

            if session.status == .connected || session.status == .preview {
                let ms = session.latencyMilliseconds
                Text(ms.map { "\(min($0, 9999)) ms" } ?? "-- ms")
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .foregroundStyle(ms.map { latencyTint(for: $0) } ?? secondary.opacity(0.75))
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)
                    .help(ms.map { "终端实时往返延迟：\($0) ms" } ?? "正在测量终端往返延迟…")

                Text("·")
                    .foregroundStyle(secondary.opacity(0.55))

                Text(session.connectionModeLabel)
                    .fontWeight(.medium)
                    .foregroundStyle(
                        session.isRelayFallback
                            ? Color(red: 0.98, green: 0.62, blue: 0.22)
                            : primaryText.opacity(0.88)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(connectedEndpointLabel)

                if session.isRelayFallback, let upgradeAction = session.onUpgradePeerDirect {
                    Button {
                        upgradeAction()
                    } label: {
                        Text("尝试直连")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.98, green: 0.62, blue: 0.22))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("立即发起 P2P 打洞并无缝切换直连")
                }

                if !session.remoteDirectory.isEmpty {
                    Text("·")
                        .foregroundStyle(secondary.opacity(0.55))
                    Text(session.remoteDirectory)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(session.remoteDirectory)
                }
            } else {
                Text(session.statusText)
                    .foregroundStyle(isAbnormal ? Color.red.opacity(0.92) : secondary)
                    .lineLimit(1)
                if !session.message.isEmpty {
                    Text("·")
                    Text(session.message)
                        .foregroundStyle(isAbnormal ? Color.red.opacity(0.85) : secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(session.message)
                }
            }
        }
        .onAppear { syncBlink() }
        .onChange(of: shouldBlinkAlert) { _, _ in syncBlink() }
        .onChange(of: session.status) { _, _ in syncBlink() }
    }

    private func syncBlink() {
        guard shouldBlinkAlert else {
            withAnimation(nil) { blinking = false }
            return
        }
        blinking = false
        withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
            blinking = true
        }
    }
}

private struct TerminalSplitTreeView: View {
    let node: SplitNode
    let splitContainer: TerminalSplitContainer
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let connectPane: (SSHTerminalSession) -> Void

    @State private var dragStartRatio: CGFloat?

    private func beginInteractiveSplitResize(initialRatio: CGFloat) {
        dragStartRatio = initialRatio
        for pane in splitContainer.panes {
            pane.terminal.isInteractiveDividerResizing = true
        }
    }

    private func endInteractiveSplitResize() {
        dragStartRatio = nil
        for pane in splitContainer.panes {
            pane.terminal.isInteractiveDividerResizing = false
            pane.terminal.flushPendingWindowSizeIfNeeded()
            pane.refreshDimensions()
        }
    }

    private func resetSplitRatio(splitID: UUID) {
        dragStartRatio = nil
        for pane in splitContainer.panes {
            pane.terminal.isInteractiveDividerResizing = false
        }
        splitContainer.resetRatio(splitID: splitID)
        for pane in splitContainer.panes {
            pane.terminal.flushPendingWindowSizeIfNeeded()
            pane.refreshDimensions()
        }
    }

    var body: some View {
        switch node {
        case .leaf(let paneSession):
            let isFocused = (splitContainer.focusedSessionID == paneSession.id)
            ZStack(alignment: .bottomTrailing) {
                if paneSession.hasStarted {
                    TerminalEmulatorSurface(sessionID: paneSession.id, view: paneSession.terminal)
                        .equatable()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "terminal")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(secondary)
                        Text("连接到 " + cleanLabel(paneSession.server.displayName))
                            .font(.system(size: 12, weight: .medium))
                        Button(paneSession.isDemo ? "预览分屏" : (paneSession.isPeerDirect ? "打开直连分屏" : "连接 SSH")) {
                            connectPane(paneSession)
                        }
                        .buttonStyle(.bordered)
                        .tint(mint)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        splitContainer.focus(paneSession.id)
                    }
                }

                TerminalFloatingOverlayPills(
                    session: paneSession,
                    isDark: isDark,
                    primaryText: primaryText,
                    mint: mint,
                    pillBackground: pillBackground,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion,
                    connect: { connectPane(paneSession) }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(isFocused ? mint.opacity(isDark ? 0.72 : 0.82) : Color.clear)
                    .frame(height: 1.5)
                    .allowsHitTesting(false)
            }
            .overlay {
                Rectangle()
                    .strokeBorder(isFocused ? mint.opacity(isDark ? 0.24 : 0.30) : Color.clear, lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .clipped()

        case .split(let splitID, let axis, let first, let second, let ratio):
            GeometryReader { geo in
                let totalSpan = max(1, (axis == .horizontal ? geo.size.width : geo.size.height) - 1)
                let firstSpan = max(0, floor(totalSpan * ratio))
                let secondSpan = max(0, totalSpan - firstSpan)

                if axis == .horizontal {
                    HStack(spacing: 0) {
                        TerminalSplitTreeView(
                            node: first,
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
                        .frame(width: firstSpan, height: geo.size.height)

                        TerminalSplitDividerView(
                            axis: .horizontal,
                            mint: mint,
                            lineSeparator: lineSeparator,
                            onDragStart: { beginInteractiveSplitResize(initialRatio: ratio) },
                            onDragDelta: { delta in
                                let base = dragStartRatio ?? ratio
                                splitContainer.updateRatio(splitID: splitID, ratio: base + delta / totalSpan)
                            },
                            onDragEnd: {
                                endInteractiveSplitResize()
                            },
                            onDoubleClickReset: {
                                resetSplitRatio(splitID: splitID)
                            }
                        )
                        .zIndex(4)

                        TerminalSplitTreeView(
                            node: second,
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
                        .frame(width: secondSpan, height: geo.size.height)
                    }
                } else {
                    VStack(spacing: 0) {
                        TerminalSplitTreeView(
                            node: first,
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
                        .frame(width: geo.size.width, height: firstSpan)

                        TerminalSplitDividerView(
                            axis: .vertical,
                            mint: mint,
                            lineSeparator: lineSeparator,
                            onDragStart: { beginInteractiveSplitResize(initialRatio: ratio) },
                            onDragDelta: { delta in
                                let base = dragStartRatio ?? ratio
                                splitContainer.updateRatio(splitID: splitID, ratio: base + delta / totalSpan)
                            },
                            onDragEnd: {
                                endInteractiveSplitResize()
                            },
                            onDoubleClickReset: {
                                resetSplitRatio(splitID: splitID)
                            }
                        )
                        .zIndex(4)

                        TerminalSplitTreeView(
                            node: second,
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
                        .frame(width: geo.size.width, height: secondSpan)
                    }
                }
            }
        }
    }
}

private struct TerminalSplitDividerView: View {
    let axis: SplitAxis
    let mint: Color
    let lineSeparator: Color
    let onDragStart: () -> Void
    let onDragDelta: (CGFloat) -> Void
    let onDragEnd: () -> Void
    let onDoubleClickReset: () -> Void

    @State private var hovered = false
    @State private var dragging = false

    var body: some View {
        let activeColor = (dragging || hovered) ? mint.opacity(dragging ? 0.85 : 0.48) : lineSeparator
        Rectangle()
            .fill(activeColor)
            .frame(width: axis == .horizontal ? 1 : nil, height: axis == .vertical ? 1 : nil)
            .overlay {
                SplitDividerHandleRepresentable(
                    axis: axis,
                    onHoverChanged: { hovered = $0 },
                    onDragStart: {
                        dragging = true
                        onDragStart()
                    },
                    onDragDelta: onDragDelta,
                    onDragEnd: {
                        dragging = false
                        onDragEnd()
                    },
                    onDoubleClick: onDoubleClickReset
                )
                .frame(width: axis == .horizontal ? 8 : nil, height: axis == .vertical ? 8 : nil)
            }
            .help(axis == .horizontal ? "左右拖动调整分屏宽度（双击恢复均分）" : "上下拖动调整分屏高度（双击恢复均分）")
    }
}

private struct SplitDividerHandleRepresentable: NSViewRepresentable {
    let axis: SplitAxis
    let onHoverChanged: (Bool) -> Void
    let onDragStart: () -> Void
    let onDragDelta: (CGFloat) -> Void
    let onDragEnd: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> SplitDividerGrabNSView {
        let view = SplitDividerGrabNSView()
        view.axis = axis
        view.onHoverChanged = onHoverChanged
        view.onDragStart = onDragStart
        view.onDragDelta = onDragDelta
        view.onDragEnd = onDragEnd
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: SplitDividerGrabNSView, context: Context) {
        if nsView.axis != axis {
            nsView.axis = axis
            nsView.window?.invalidateCursorRects(for: nsView)
        }
        nsView.onHoverChanged = onHoverChanged
        nsView.onDragStart = onDragStart
        nsView.onDragDelta = onDragDelta
        nsView.onDragEnd = onDragEnd
        nsView.onDoubleClick = onDoubleClick
    }
}

final class SplitDividerGrabNSView: NSView, FloatingDragExcluding {
    var axis: SplitAxis = .horizontal
    var onHoverChanged: ((Bool) -> Void)?
    var onDragStart: (() -> Void)?
    var onDragDelta: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    private var tracking: NSTrackingArea?
    private var startScreenPoint: NSPoint?

    var isDragging: Bool { startScreenPoint != nil }

    override var mouseDownCanMoveWindow: Bool { false }

    private var targetCursor: NSCursor {
        axis == .horizontal ? .resizeLeftRight : .resizeUpDown
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: targetCursor)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .cursorUpdate, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) {
        targetCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
        targetCursor.set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if startScreenPoint == nil {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            startScreenPoint = nil
            onDoubleClick?()
            return
        }
        startScreenPoint = NSEvent.mouseLocation
        targetCursor.set()
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = startScreenPoint else { return }
        let current = NSEvent.mouseLocation
        // Screen Y increases upward while SwiftUI VStack Y increases downward.
        let delta = axis == .horizontal ? (current.x - start.x) : (start.y - current.y)
        targetCursor.set()
        onDragDelta?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        guard startScreenPoint != nil else { return }
        startScreenPoint = nil
        onDragEnd?()
        let local = convert(event.locationInWindow, from: nil)
        if !bounds.contains(local) {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            if startScreenPoint != nil {
                startScreenPoint = nil
                onDragEnd?()
            }
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }
}

private struct TerminalEmulatorSurface: View, Equatable {
    let sessionID: UUID
    let view: SSHShellView

    nonisolated static func == (lhs: TerminalEmulatorSurface, rhs: TerminalEmulatorSurface) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.view === rhs.view
    }

    var body: some View {
        TerminalEmulator(view: view)
            .id(sessionID)
    }
}

private struct TerminalEmulator: NSViewRepresentable {
    let view: SSHShellView
    func makeNSView(context: Context) -> TerminalContainer { TerminalContainer(terminal: view) }
    func updateNSView(_ nsView: TerminalContainer, context: Context) {
        nsView.install(terminal: view)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalContainer, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 700, height: proposal.height ?? 350)
    }
}

final class TerminalContainer: NSView, FloatingDragExcluding {
    private static let horizontalInset: CGFloat = 12
    private static let compactHorizontalInset: CGFloat = 6
    private static let verticalInset: CGFloat = 4
    private var terminal: SSHShellView

    init(terminal: SSHShellView) {
        self.terminal = terminal
        super.init(frame: terminal.frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layerContentsPlacement = .topLeft
        layer?.masksToBounds = true
        syncBackgroundColor()
        addSubview(terminal)
    }

    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { false }

    func syncBackgroundColor() {
        layer?.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "backgroundColor": NSNull(),
            "sublayers": NSNull()
        ]
        layer?.backgroundColor = terminal.nativeBackgroundColor.cgColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackgroundColor()
    }

    func install(terminal next: SSHShellView) {
        syncBackgroundColor()
        guard terminal !== next else { return }
        terminal.removeFromSuperview()
        terminal = next
        syncBackgroundColor()
        addSubview(next)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        syncBackgroundColor()
        guard !terminal.geometrySuspended else { return }
        let dx = bounds.width >= 224 ? Self.horizontalInset : Self.compactHorizontalInset
        let insetBounds = bounds.insetBy(dx: dx, dy: Self.verticalInset)
        let targetFrame = (insetBounds.width >= 60 && insetBounds.height >= 36) ? insetBounds : bounds
        if targetFrame.width >= 60, targetFrame.height >= 36, terminal.frame != targetFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            terminal.frame = targetFrame
            CATransaction.commit()
            if inLiveResize || terminal.inLiveResize || terminal.isInteractiveDividerResizing {
                terminal.displayIfNeeded()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== terminal {
            window?.makeFirstResponder(terminal)
        }
        terminal.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        terminal.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        terminal.menu(for: event)
    }
}

private struct TerminalGlass: NSViewRepresentable, Equatable {
    let isDark: Bool

    nonisolated static func == (lhs: TerminalGlass, rhs: TerminalGlass) -> Bool {
        lhs.isDark == rhs.isDark
    }
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = isDark ? .hudWindow : .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        let targetMaterial: NSVisualEffectView.Material = isDark ? .hudWindow : .underWindowBackground
        if nsView.material != targetMaterial {
            nsView.material = targetMaterial
        }
    }
}
