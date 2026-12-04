import Foundation
import SwiftUI
import SSHMonCore

/// Isolated appearance/session menu so 5-12s RTT ticks and direct-upgrade state changes
/// never invalidate `TerminalTopToolbar` or diff the tab strip.
struct TerminalAppearanceMenuButton: View {
    let session: SSHTerminalSession
    let activeSession: SSHTerminalSession
    let mint: Color
    let secondary: Color
    let openTabInCurrentDirectory: (UUID) -> Void
    let connect: () -> Void

    var body: some View {
        let activeTabState = activeSession.tabState
        let activeOverlay = activeSession.overlayState
        let activeCanvas = activeSession.canvasState
        Menu {
            connectionSection(activeTabState: activeTabState, activeOverlay: activeOverlay)

            Button {
                activeSession.onOpenCommandPalette?()
            } label: {
                Label("打开命令面板与代码片段库…  ⇧⌘P", systemImage: "command.square")
            }
            Divider()

            appearanceSection
            Divider()
            shellIntegrationAndPersistentSection
            interactionAndClipboardSection
            reconnectAndKeepaliveSection
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(activeCanvas.colorTheme == .adaptive ? secondary : mint)
                .frame(width: 24, height: 24)
                .overlay(alignment: .bottomTrailing) {
                    if activeTabState.status == .connected {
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
        .help("终端会话控制、外观、Shell 语义集成与剪贴板策略")
        .accessibilityLabel("终端会话与外观设置")
    }

    @ViewBuilder
    private func connectionSection(
        activeTabState: TerminalTabState,
        activeOverlay: SSHTerminalSession.ViewportOverlayState
    ) -> some View {
        if activeTabState.status == .connected || activeTabState.status == .connecting {
            let statusPrefix = AppLanguageStore.shared.tr(activeTabState.status == .connecting ? "正在连接" : "已连接")
            let linkKind = activeSession.localizedLinkModeText
            let rttSuffix = activeTabState.latencyMilliseconds.map { " (\($0) ms)" } ?? ""
            Text("\(statusPrefix) · \(linkKind)\(rttSuffix)")
            if activeSession.isRelayFallback && activeSession.canTriggerDirectUpgrade {
                Button {
                    activeSession.triggerDirectUpgrade()
                } label: {
                    if case .upgrading = activeOverlay.directUpgradePhase {
                        Label("正在升级协议…", systemImage: "arrow.triangle.2.circlepath")
                    } else {
                        Label("升级直连", systemImage: "arrow.up.right.circle")
                    }
                }
                .disabled(activeOverlay.directUpgradePhase == .upgrading)
            }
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
        } else if activeTabState.status == .preview {
            Button {
                openTabInCurrentDirectory(session.id)
            } label: {
                Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
            }
            Divider()
        }
    }

    @ViewBuilder
    private var appearanceSection: some View {
        Menu("终端配色方案") {
            ForEach(TerminalColorTheme.allCases) { item in
                Button {
                    session.selectTheme(item)
                } label: {
                    HStack {
                        Text(item.title)
                        if session.canvasState.colorTheme == item {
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

        Toggle("编程字体连字 (Ligatures)", isOn: Binding(
            get: { session.fontLigaturesEnabled },
            set: { session.setFontLigaturesEnabled($0) }
        ))

        Menu("回滚历史行数 (\(session.scrollbackLimit.formatted()) 行)") {
            ForEach(SSHTerminalAppearance.scrollbackLimitOptions, id: \.self) { limit in
                Button {
                    session.selectScrollbackLimit(limit)
                } label: {
                    HStack {
                        Text("\(limit.formatted()) 行\(limit == SSHTerminalAppearance.defaultScrollbackLimit ? "（默认）" : "")")
                        if session.scrollbackLimit == limit {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }

        Toggle("GPU 硬件加速渲染 (Metal)", isOn: Binding(
            get: { session.canvasState.metalRendererEnabled },
            set: { session.setMetalRendererEnabled($0) }
        ))
        .disabled(!SSHTerminalSession.isMetalHardwareSupported)

        Toggle("视觉响铃闪烁 (Visual Bell)", isOn: Binding(
            get: { session.visualBellEnabled },
            set: { session.setVisualBellEnabled($0) }
        ))
    }

    @ViewBuilder
    private var shellIntegrationAndPersistentSection: some View {
        Menu("Shell 语义集成 (OSC 133)") {
            Button("跳转到上一条命令提示符  ⇧⌘↑") {
                _ = activeSession.terminal.jumpToPreviousCommandPrompt()
            }
            Button("跳转到下一条命令提示符  ⇧⌘↓") {
                _ = activeSession.terminal.jumpToNextCommandPrompt()
            }
            Divider()
            Button("复制上一条命令输出  ⌥⇧⌘C") {
                _ = activeSession.terminal.copyLastCommandOutput(includeCommand: false)
            }
            Button("复制上一条命令及输出") {
                _ = activeSession.terminal.copyLastCommandOutput(includeCommand: true)
            }
            Divider()
            Button("立即注入零侵入 Shell 集成钩子") {
                activeSession.injectShellIntegrationHook()
            }
            Toggle("连接后自动注入 Shell 集成 (zsh/bash/fish)", isOn: Binding(
                get: { session.shellIntegrationAutoInject },
                set: { session.setShellIntegrationAutoInject($0) }
            ))
        }

        if !activeSession.isPeerDirect {
            Menu("持久化远程会话 (tmux / zellij)") {
                ForEach(TerminalPersistentSessionMode.allCases, id: \.self) { mode in
                    Button {
                        activeSession.selectPersistentSessionMode(mode)
                    } label: {
                        HStack {
                            Text(mode.title)
                            if activeSession.persistentSessionMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var interactionAndClipboardSection: some View {
        Menu("交互与剪贴板") {
            Menu("OSC 52 远程剪贴板策略") {
                ForEach(SSHTerminalSession.TerminalOSC52Policy.allCases, id: \.self) { policy in
                    Button {
                        session.setOSC52Policy(policy)
                    } label: {
                        HStack {
                            Text(policy.title)
                            if session.osc52Policy == policy {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Divider()
            Toggle("将 Option 作为 Meta 键", isOn: Binding(
                get: { session.optionAsMeta },
                set: { enabled in if session.optionAsMeta != enabled { session.toggleOptionAsMeta() } }
            ))
            Toggle("划选松手自动复制", isOn: Binding(
                get: { session.copyOnSelect },
                set: { enabled in if session.copyOnSelect != enabled { session.toggleCopyOnSelect() } }
            ))
            Toggle("向远程上报鼠标事件（关闭可在 tmux/vim 直接划选）", isOn: Binding(
                get: { session.allowMouseReporting },
                set: { enabled in if session.allowMouseReporting != enabled { session.toggleAllowMouseReporting() } }
            ))
            Toggle("右键透传给远程应用（Shift+右键仍弹菜单）", isOn: Binding(
                get: { session.allowRightClickMouseReporting },
                set: { enabled in if session.allowRightClickMouseReporting != enabled { session.toggleAllowRightClickMouseReporting() } }
            ))
            Toggle("粘贴多行命令前确认", isOn: Binding(
                get: { session.confirmMultilinePaste },
                set: { enabled in if session.confirmMultilinePaste != enabled { session.toggleConfirmMultilinePaste() } }
            ))
        }
    }

    @ViewBuilder
    private var reconnectAndKeepaliveSection: some View {
        Menu("连接保持与重连") {
            Toggle("断线或恢复网络后自动重连", isOn: Binding(
                get: { session.autoReconnectEnabled },
                set: { enabled in if session.autoReconnectEnabled != enabled { session.toggleAutoReconnect() } }
            ))
            Toggle("防空闲超时断开 (Anti-Idle)", isOn: Binding(
                get: { session.antiIdleEnabled },
                set: { enabled in if session.antiIdleEnabled != enabled { session.toggleAntiIdle() } }
            ))
        }
    }
}
