import Foundation
import SwiftUI
import SSHMonCore

struct TerminalTopToolbar: View {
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
        if index < 8 { return "⌘\(index + 1)" }
        if index == total - 1 { return "⌘9" }
        return nil
    }

    var body: some View {
        let serverTabCounts: [UUID: Int] = {
            var counts: [UUID: Int] = [:]
            for t in effectiveTabs { counts[t.server.id, default: 0] += 1 }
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
                                        for otherID in otherIDs { closeTab(otherID) }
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
                                .font(.system(size: 10, weight: .semibold))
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
                TerminalTopToolbarConnectionSlot(
                    session: activeSession,
                    mint: mint,
                    secondary: secondary,
                    connect: connect
                )

                TerminalCommandPaletteButton(
                    session: activeSession,
                    secondary: secondary
                )

                TerminalFindActionButton(
                    session: activeSession,
                    secondary: secondary
                )

                TerminalSplitMenuButton(
                    activeSession: activeSession,
                    splitContainer: splitContainer,
                    availableServers: availableServers.isEmpty ? [session.server] : availableServers,
                    mint: mint,
                    secondary: secondary
                )

                Button(action: toggleSFTP) {
                    Image(systemName: sftpExpanded ? "folder.fill" : "folder")
                        .foregroundStyle(sftpExpanded ? mint : secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help(sftpExpanded ? "收起 SFTP 文件面板" : "打开此服务器的 SFTP 文件管理")
                .accessibilityLabel(sftpExpanded ? "收起 SFTP 文件面板" : "打开 SFTP 文件面板")

                TerminalAppearanceMenuButton(
                    session: session,
                    activeSession: activeSession,
                    mint: mint,
                    secondary: secondary,
                    openTabInCurrentDirectory: openTabInCurrentDirectory,
                    connect: connect
                )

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
}
