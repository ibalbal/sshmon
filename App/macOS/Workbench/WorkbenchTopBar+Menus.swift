import SwiftUI
import SSHMonCore

extension WorkbenchTopBar {
    // MARK: - Trailing Borderless Monochrome SF Symbols (28×28pt)

    var trailingControls: some View {
        HStack(spacing: 2) {
            newSessionSplitControl

            Button(action: onOpenCommandPalette) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("命令面板与快速跳转 (⌘O)")
            .accessibilityLabel("命令面板")

            splitPaneControl

            moreActionsMenu

            Button(action: onToggleCompanion) {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(companionVisible ? MonitorColor.text : MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("显示 / 隐藏右侧检查器 (⌥⌘])")
            .accessibilityLabel(companionVisible ? "隐藏右侧检查器" : "显示右侧检查器")
        }
        .fixedSize()
    }

    private var newSessionSplitControl: some View {
        HStack(spacing: 0) {
            Button(action: onInstantNewShell) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minWidth: 24, minHeight: 28))
            .help("在 \(activeNode.name) 新建纯终端 (⌘T)")
            .accessibilityLabel("新建终端")

            AirTTYPalette.Border.divider
                .frame(width: 1, height: 12)
                .padding(.horizontal, 1)

            WorkbenchNewSessionMenu(
                canOpenInCurrentDirectory: activeRemoteTerminal != nil || activeLocalPTY != nil,
                onInstantNewShell: onInstantNewShell, onNewTabInCurrentDirectory: onNewTabInCurrentDirectory,
                onCreateNewBot: onCreateNewBot, onOpenQuickLauncher: onOpenQuickLauncher, onNewWindow: onNewWindow)
        }
        .padding(.trailing, 2)
    }

    private var activeSplit: (any TerminalSplitCommands)? {
        if let remote = activeRemoteTerminal { return remote.splitContainer }
        return activeLocalPTY?.tab
    }

    @ViewBuilder
    private var splitPaneControl: some View {
        if let splitContainer = activeSplit {
            Menu {
                Button { splitContainer.splitFocused(.horizontal) } label: {
                    Label("向右分屏  ⌘D", systemImage: "rectangle.split.2x1")
                }
                .disabled(!splitContainer.canSplit)

                Button { splitContainer.splitFocused(.vertical) } label: {
                    Label("向下分屏  ⇧⌘D", systemImage: "rectangle.split.1x2")
                }
                .disabled(!splitContainer.canSplit)

                if let remote = activeRemoteTerminal, availableServers.count > 1 && splitContainer.canSplit {
                    Divider()
                    Menu("跨主机向右分屏") {
                        ForEach(availableServers) { server in
                            Button(cleanLabel(server.displayName)) {
                                remote.splitContainer.split(axis: .horizontal, server: server)
                            }
                        }
                    }
                    Menu("跨主机向下分屏") {
                        ForEach(availableServers) { server in
                            Button(cleanLabel(server.displayName)) {
                                remote.splitContainer.split(axis: .vertical, server: server)
                            }
                        }
                    }
                }

                if splitContainer.hasSplits {
                    Divider()
                    if let remote = activeRemoteTerminal {
                        Toggle(isOn: Binding(
                            get: { remote.splitContainer.isBroadcastInputEnabled },
                            set: { remote.splitContainer.setBroadcastInputEnabled($0) }
                        )) {
                            Label("广播输入到所有分屏  ⌥⌘I", systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                    Button { splitContainer.focusPreviousPane() } label: {
                        Label("聚焦上一分屏  ⌥⌘←", systemImage: "arrow.left.square")
                    }
                    Button { splitContainer.focusNextPane() } label: {
                        Label("聚焦下一分屏  ⌥⌘→", systemImage: "arrow.right.square")
                    }
                    Divider()
                    Button(role: .destructive) { splitContainer.requestClosePane(nil, in: nil) } label: {
                        Label("关闭当前分屏", systemImage: "xmark.rectangle")
                    }
                }
            } label: {
                WorkbenchMenuSymbol(
                    systemName: activeRemoteTerminal?.splitContainer.isBroadcastInputEnabled == true
                        ? "dot.radiowaves.left.and.right" : "rectangle.split.2x1",
                    label: "分屏菜单", pointSize: 12.5)
                    .foregroundStyle(splitContainer.hasSplits ? MonitorColor.text : MonitorColor.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(activeRemoteTerminal == nil ? "分屏 (⌘D / ⇧⌘D)" : "分屏与广播输入 (⌘D / ⇧⌘D / ⌥⌘I)")
            .accessibilityLabel("分屏菜单")
        } else {
            Image(systemName: "rectangle.split.2x1")
                .foregroundStyle(.tertiary)
                .frame(width: 28, height: 28)
                .help("打开终端后可分屏 (⌘D / ⇧⌘D)")
        }
    }

    private var moreActionsMenu: some View {
        Menu {
            Button(action: onCreateNewBot) {
                Label("新建 Bot…  ⇧⌘B", systemImage: "sparkles")
            }
            Button(action: onToggleCommandBar) {
                Label(
                    activeBot != nil ? "聚焦 Bot 指令栏  ⌘K" : "召唤 Bot 接手当前目录  ⌘K",
                    systemImage: "text.bubble"
                )
            }
            Button(action: onToggleCopilotBar) {
                Label("灵魂副驾指令栏  ⇧⌘L", systemImage: "cpu")
            }
            Divider()
            Button(action: onOpenWorktrees) {
                Label("Git Worktrees…  ⌥⌘W", systemImage: "arrow.triangle.branch")
            }
            Button(action: onOpenOrchestration) {
                Label("查看 DAG 步骤图…  ⌥⌘G", systemImage: "point.3.connected.trianglepath.dotted")
            }
            Button(action: onOpenSandboxPlanner) {
                Label("沙盒隔离计划…", systemImage: "shippingbox.and.arrow.backward")
            }
            Button(action: onOpenTeamGovernance) {
                Label("团队治理与审计…", systemImage: "person.2.badge.key")
            }
            Button(action: onOpenAuditSheet) {
                Label("审批审计日志…", systemImage: "checkmark.shield")
            }
            Divider()
            terminalThemeAndFontMenu
        } label: {
            WorkbenchMenuSymbol(systemName: "ellipsis", label: "更多操作", pointSize: 13)
                .foregroundStyle(MonitorColor.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多工具与终端外观")
        .accessibilityLabel("更多操作")
    }

    @ViewBuilder
    private var terminalThemeAndFontMenu: some View {
        if let remote = activeRemoteTerminal {
            let focused = remote.splitContainer.displaySession
            appearanceSubmenus(
                appearance: focused.appearanceStore, selectLimit: focused.selectScrollbackLimit,
                currentTheme: focused.canvasState.colorTheme,
                currentFont: focused.fontFamily,
                ligatures: Binding(get: { focused.fontLigaturesEnabled }, set: { focused.setFontLigaturesEnabled($0) }),
                onTheme: { focused.selectTheme($0) },
                onFont: { focused.selectFontFamily($0) },
                onZoom: { focused.changeFont(by: $0) },
                onResetFont: { focused.resetFont() },
                onClear: { focused.clearScreen() }
            )
            MacSessionMenu(commands: focused.terminal.sessionCommands())
        } else if let local = activeLocalPTY {
            MacSessionMenu(commands: local.terminal.sessionCommands())
            appearanceSubmenus(
                appearance: local.appearanceStore, selectLimit: { local.appearanceStore.scrollbackLines = $0 },
                currentTheme: local.colorTheme,
                currentFont: local.fontFamily,
                ligatures: Binding(get: { local.fontLigaturesEnabled }, set: { local.setFontLigaturesEnabled($0) }),
                onTheme: { local.selectTheme($0) },
                onFont: { local.selectFontFamily($0) },
                onZoom: { local.changeFont(by: $0) },
                onResetFont: { local.resetFont() },
                onClear: { local.clearScreen() }
            )
        }
    }

    @ViewBuilder
    private func appearanceSubmenus(
        appearance: TerminalAppearanceStore,
        selectLimit: @escaping (Int) -> Void,
        currentTheme: TerminalColorTheme,
        currentFont: String,
        ligatures: Binding<Bool>,
        onTheme: @escaping (TerminalColorTheme) -> Void,
        onFont: @escaping (String) -> Void,
        onZoom: @escaping (CGFloat) -> Void,
        onResetFont: @escaping () -> Void,
        onClear: @escaping () -> Void
    ) -> some View {
        Menu("终端配色方案") {
            ForEach(TerminalColorTheme.allCases) { theme in
                Button { onTheme(theme) } label: {
                    HStack {
                        Text(theme.title)
                        if currentTheme == theme { Image(systemName: "checkmark") }
                    }
                }
            }
        }
        Menu("终端字体") {
            ForEach(SSHTerminalAppearance.availableFontOptions()) { option in
                Button { onFont(option.id) } label: {
                    HStack {
                        Text(option.title)
                        if currentFont == option.id { Image(systemName: "checkmark") }
                    }
                }
            }
            Divider()
            Button("放大字号  ⌘+") { onZoom(1) }
            Button("缩小字号  ⌘−") { onZoom(-1) }
            Button("默认字号  ⌘0", action: onResetFont)
            Divider()
            Toggle("编程字体连字", isOn: ligatures)
        }
        TerminalScrollSettings(appearance: appearance, selectLimit: selectLimit)
        Divider()
        Button("清屏  ⌥⌘K", action: onClear)
    }
}

/// The chevron beside "+" in the toolbar. Its accessible name comes from the label
/// itself, so the borderless pop-up button carries it instead of the symbol's name.
struct WorkbenchNewSessionMenu: View {
    let canOpenInCurrentDirectory: Bool
    let onInstantNewShell: () -> Void
    let onNewTabInCurrentDirectory: () -> Void
    let onCreateNewBot: () -> Void
    let onOpenQuickLauncher: () -> Void
    let onNewWindow: () -> Void

    var body: some View {
        Menu {
            Button(action: onInstantNewShell) {
                Label("新建终端  ⌘T", systemImage: "terminal")
            }
            Button(action: onNewTabInCurrentDirectory) {
                Label("在当前路径新建标签页  ⇧⌘T", systemImage: "plus.rectangle.on.folder")
            }
            .disabled(!canOpenInCurrentDirectory)
            Divider()
            Button(action: onCreateNewBot) {
                Label("新建 Bot  ⇧⌘B", systemImage: "sparkles")
            }
            Button(action: onOpenQuickLauncher) {
                Label("自定义目录与命令…  ⌥⌘T", systemImage: "slider.horizontal.below.rectangle")
            }
            Divider()
            Button(action: onNewWindow) {
                Label("新窗口  ⌘N", systemImage: "macwindow.badge.plus")
            }
        } label: {
            WorkbenchMenuSymbol(systemName: "chevron.down", label: "更多新建选项", pointSize: 10, weight: .medium)
                .foregroundStyle(MonitorColor.secondary)
                .frame(width: 20, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("新建终端 / 新建 Bot / 新窗口")
        .accessibilityLabel("更多新建选项")
    }
}
