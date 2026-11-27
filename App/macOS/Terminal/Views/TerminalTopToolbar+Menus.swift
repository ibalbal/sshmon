import Foundation
import SwiftUI

extension TerminalTopToolbar {
    var splitMenu: some View {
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

    var appearanceMenu: some View {
        Menu {
            if activeSession.status == .connected || activeSession.status == .connecting {
                let statusPrefix = activeSession.status == .connecting
                    ? String(localized: "正在连接")
                    : String(localized: "已连接")
                let linkKind = activeSession.localizedLinkModeText
                let rttSuffix = activeSession.latencyMilliseconds.map { " (\($0) ms)" } ?? ""
                Text("\(statusPrefix) · \(linkKind)\(rttSuffix)")
                if activeSession.isRelayFallback && activeSession.canTriggerDirectUpgrade {
                    Button {
                        activeSession.triggerDirectUpgrade()
                    } label: {
                        if case .upgrading = activeSession.directUpgradePhase {
                            Label("正在升级协议…", systemImage: "arrow.triangle.2.circlepath")
                        } else {
                            Label("升级直连", systemImage: "arrow.up.right.circle")
                        }
                    }
                    .disabled(activeSession.directUpgradePhase == .upgrading)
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
