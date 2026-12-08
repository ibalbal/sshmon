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

            Menu {
                Button(action: onInstantNewShell) {
                    Label("新建终端  ⌘T", systemImage: "terminal")
                }
                Button(action: onNewTabInCurrentDirectory) {
                    Label("在当前路径新建标签页  ⇧⌘T", systemImage: "plus.rectangle.on.folder")
                }
                .disabled(activeRemoteTerminal == nil && activeLocalPTY == nil)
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
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .medium))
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
        .padding(.trailing, 2)
    }

    @ViewBuilder
    private var splitPaneControl: some View {
        if let remote = activeRemoteTerminal {
            let splitContainer = remote.splitContainer
            let focusedPane = splitContainer.activeSession(fallback: remote)
            let servers = availableServers.isEmpty ? [remote.server] : availableServers
            Menu {
                Button { _ = splitContainer.split(axis: .horizontal, from: focusedPane.id) } label: {
                    Label("向右分屏  ⌘D", systemImage: "rectangle.split.2x1")
                }
                .disabled(!splitContainer.canSplit)

                Button { _ = splitContainer.split(axis: .vertical, from: focusedPane.id) } label: {
                    Label("向下分屏  ⇧⌘D", systemImage: "rectangle.split.1x2")
                }
                .disabled(!splitContainer.canSplit)

                if servers.count > 1 && splitContainer.canSplit {
                    Divider()
                    Menu("跨主机向右分屏") {
                        ForEach(servers) { server in
                            Button(cleanLabel(server.displayName)) {
                                _ = splitContainer.split(axis: .horizontal, from: focusedPane.id, server: server)
                            }
                        }
                    }
                    Menu("跨主机向下分屏") {
                        ForEach(servers) { server in
                            Button(cleanLabel(server.displayName)) {
                                _ = splitContainer.split(axis: .vertical, from: focusedPane.id, server: server)
                            }
                        }
                    }
                }

                if splitContainer.hasSplits {
                    Divider()
                    Toggle(isOn: Binding(
                        get: { splitContainer.isBroadcastInputEnabled },
                        set: { splitContainer.setBroadcastInputEnabled($0) }
                    )) {
                        Label("广播输入到所有分屏  ⌥⌘I", systemImage: "dot.radiowaves.left.and.right")
                    }
                    Button { splitContainer.focusPreviousPane() } label: {
                        Label("聚焦上一分屏  ⌥⌘←", systemImage: "arrow.left.square")
                    }
                    Button { splitContainer.focusNextPane() } label: {
                        Label("聚焦下一分屏  ⌥⌘→", systemImage: "arrow.right.square")
                    }
                    Divider()
                    Button(role: .destructive) { _ = splitContainer.closePane(focusedPane.id) } label: {
                        Label("关闭当前分屏", systemImage: "xmark.rectangle")
                    }
                }
            } label: {
                Image(systemName: splitContainer.isBroadcastInputEnabled ? "dot.radiowaves.left.and.right" : "rectangle.split.2x1")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(splitContainer.hasSplits ? MonitorColor.text : MonitorColor.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("分屏与广播输入 (⌘D / ⇧⌘D / ⌥⌘I)")
            .accessibilityLabel("分屏菜单")
        } else {
            Button {} label: {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(true)
            .help("打开远端终端后可分屏 (⌘D / ⇧⌘D)")
            .accessibilityLabel("分屏（当前不可用）")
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
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .regular))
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
            let focused = remote.splitContainer.activeSession(fallback: remote)
            appearanceSubmenus(
                currentTheme: remote.canvasState.colorTheme,
                currentFont: remote.fontFamily,
                ligatures: Binding(get: { remote.fontLigaturesEnabled }, set: { remote.setFontLigaturesEnabled($0) }),
                onTheme: { remote.selectTheme($0) },
                onFont: { remote.selectFontFamily($0) },
                onZoom: { remote.changeFont(by: $0) },
                onResetFont: { remote.resetFont() },
                onClear: { focused.clearScreen() }
            )
            if !focused.isDemo {
                if focused.tabState.status == .connected || focused.tabState.status == .connecting {
                    if focused.isRelayFallback && focused.canTriggerDirectUpgrade {
                        Button("升级直连通道") { focused.triggerDirectUpgrade() }
                    }
                    Button("断开当前连接", role: .destructive) { focused.stopSinglePane() }
                } else {
                    Button("重新连接  ⇧⌘R") { focused.start(focusOnConnect: true) }
                }
            }
        } else if let local = activeLocalPTY {
            appearanceSubmenus(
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
        Divider()
        Button("清屏  ⌥⌘K", action: onClear)
    }
}
