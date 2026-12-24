import Foundation
import SwiftUI
import SSHMonCore

/// Isolated connection action slot so `TerminalTopToolbar` never observes `activeSession.status`.
struct TerminalTopToolbarConnectionSlot: View {
    let session: SSHTerminalSession
    let mint: Color
    let secondary: Color
    let connect: () -> Void

    var body: some View {
        // The recovery banner already owns elapsed time, queued input and reconnectNow.
        if !session.isAutoReconnecting && session.status != .daemonRestarting {
            RouteBadgeView(source: session.routeSource, destination: session.tabServerTitle)
                .fixedSize()
        }
        if !session.isDemo && session.tabState.status != .connected && session.tabState.status != .preview {
            TerminalConnectionActionButton(
                session: session,
                mint: mint,
                secondary: secondary,
                connect: connect
            )
        }
    }
}

/// Isolated Command Palette (`⇧⌘P` / `⌘O`) launcher button.
struct TerminalCommandPaletteButton: View {
    let session: SSHTerminalSession
    let secondary: Color

    var body: some View {
        Button {
            session.onOpenCommandPalette?()
        } label: {
            Image(systemName: "command.square")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(secondary)
        }
        .buttonStyle(MonitorControlStyle(icon: true))
        .help("命令面板与代码片段库（⇧⌘P / ⌘O）")
        .accessibilityLabel("打开命令面板")
    }
}

/// Isolated find button observing only `canvasState.hasStarted`.
struct TerminalFindActionButton: View {
    let session: SSHTerminalSession
    let secondary: Color

    var body: some View {
        Button(action: session.findInOutput) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(secondary)
        }
        .buttonStyle(MonitorControlStyle(icon: true))
        .disabled(!session.canvasState.hasStarted)
        .help("查找输出（⌘F）")
        .accessibilityLabel("查找终端输出")
    }
}

/// Isolated split & broadcast menu button supporting both same-server and cross-server splits.
struct TerminalSplitMenuButton: View {
    let activeSession: SSHTerminalSession
    let splitContainer: TerminalSplitContainer<SSHTerminalSession>
    var availableServers: [ServerDefinition] = []
    let mint: Color
    let secondary: Color

    var body: some View {
        let isBroadcast = splitContainer.isBroadcastInputEnabled
        Menu {
            Button {
                _ = splitContainer.split(axis: .horizontal, from: activeSession.id)
            } label: {
                Label("向右分屏（当前服务器）  ⌘D", systemImage: "rectangle.split.2x1")
            }
            .disabled(!splitContainer.canSplit)

            Button {
                _ = splitContainer.split(axis: .vertical, from: activeSession.id)
            } label: {
                Label("向下分屏（当前服务器）  ⌘⇧D", systemImage: "rectangle.split.1x2")
            }
            .disabled(!splitContainer.canSplit)

            if availableServers.count > 1 && splitContainer.canSplit {
                Divider()
                Menu("跨服务器向右分屏") {
                    ForEach(availableServers) { server in
                        Button {
                            _ = splitContainer.split(axis: .horizontal, from: activeSession.id, server: server)
                        } label: {
                            Text(cleanLabel(server.displayName))
                        }
                    }
                }
                Menu("跨服务器向下分屏") {
                    ForEach(availableServers) { server in
                        Button {
                            _ = splitContainer.split(axis: .vertical, from: activeSession.id, server: server)
                        } label: {
                            Text(cleanLabel(server.displayName))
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
                    splitContainer.requestClosePane(activeSession.id)
                } label: {
                    Label("关闭当前分屏  ⌘W", systemImage: "xmark.rectangle")
                }
            }
        } label: {
            Image(systemName: isBroadcast ? "dot.radiowaves.left.and.right" : "rectangle.split.2x1")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    isBroadcast
                        ? TerminalActivityPalette.broadcastAmber
                        : (splitContainer.hasSplits ? mint : secondary)
                )
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("终端分屏、跨主机对比分屏与广播输入（⌘D / ⌘⇧D / ⌥⌘I）")
        .accessibilityLabel("终端分屏菜单")
    }
}
