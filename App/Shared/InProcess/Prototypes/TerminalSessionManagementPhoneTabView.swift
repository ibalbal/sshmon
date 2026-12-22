import SSHMonCore
import SwiftUI

struct TerminalSessionManagementPhoneTabView: View {
    enum LoadState { case populated, empty, loading, offline }

    let loadState: LoadState
    @Bindable var store: TerminalSessionManagementStore

    @Environment(\.colorScheme) private var colorScheme

    private var activeSessions: [TerminalSessionManagementItem] {
        store.mobileSessions.filter(\.isActiveGroup)
    }

    private var historySessions: [TerminalSessionManagementItem] {
        store.mobileSessions.filter { !$0.isActiveGroup }
    }

    var body: some View {
        VStack(spacing: 0) {
            topNavigationBar
            contentArea
            Divider()
            existingFourTabBar
        }
        .background(TerminalSessionManagementStyle.windowBackground)
    }

    private var topNavigationBar: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(verbatim: "终端")
                .airttyConnectionPromptFont(.largeTitle, weight: .bold)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            TerminalSessionManagementToolbarPlusButton {
                store.lastActionBanner = "已新建终端"
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var contentArea: some View {
        switch loadState {
        case .empty:
            ScrollView {
                TerminalSessionManagementStatePlaceholder(
                    kind: .empty(
                        title: "暂无会话",
                        detail: "打开新终端后，会显示在这里。"
                    ),
                    primaryLabel: "新建终端",
                    primaryAction: { store.lastActionBanner = "已新建终端" }
                )
                .padding(.horizontal, 16)
                .padding(.top, 24)
            }

        case .loading, .offline, .populated:
            sessionList
        }
    }

    private var sessionList: some View {
        List {
            if loadState == .loading {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(verbatim: "正在加载会话…")
                            .airttyConnectionPromptFont(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }

            if loadState == .offline {
                Section {
                    offlineBannerRow
                }
            }

            if loadState == .populated, !activeSessions.isEmpty {
                Section("正在进行") {
                    ForEach(activeSessions) { item in
                        phoneSessionRow(item)
                    }
                }
            }

            if loadState == .offline {
                Section("正在进行") {
                    let offlineItem = TerminalSessionManagementFixtureBank.makeOfflinePreservedItem(
                        name: "prod-db", commandSummary: "psql · main"
                    )
                    phoneSessionRow(offlineItem)
                }
            }

            if !historySessions.isEmpty {
                Section("上次画面") {
                    ForEach(historySessions) { item in
                        phoneSessionRow(item)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .contentMargins(.top, 6, for: .scrollContent)
        #endif
    }

    private var offlineBannerRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                offlineNoticeText
                Spacer(minLength: 6)
                retrySyncButton
            }
            VStack(alignment: .leading, spacing: 8) {
                offlineNoticeText
                retrySyncButton
            }
        }
        .padding(.vertical, 4)
    }

    private var offlineNoticeText: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "当前离线")
                    .airttyConnectionPromptFont(.callout, weight: .semibold)
                Text(verbatim: "无法同步远端会话，仍可查看上次画面。")
                    .airttyConnectionPromptFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var retrySyncButton: some View {
        Button {
            store.lastActionBanner = "正在重试连接"
        } label: {
            Text(verbatim: "重试")
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .padding(.horizontal, 10)
                .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
        }
        .buttonStyle(.bordered)
    }

    private func phoneSessionRow(_ item: TerminalSessionManagementItem) -> some View {
        let cap = item.capabilities
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: item.name)
                    .airttyConnectionPromptFont(.body, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if cap.canAttachOrFocus || cap.canViewLastScreen {
                    Image(systemName: "chevron.right")
                        .airttyConnectionPromptFont(.caption2, weight: .semibold)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }

            let meta = item.metadataLine(includeHost: true)
            if !meta.isEmpty {
                Text(verbatim: meta)
                    .airttyConnectionPromptFont(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            statusAndRouteLine(item)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, minHeight: TerminalSessionManagementStyle.minTarget, alignment: .leading)
        .contentShape(.rect)
        .onTapGesture {
            store.openPrimaryAction(for: item)
        }
        .accessibilityAddTraits((cap.canAttachOrFocus || cap.canViewLastScreen) ? .isButton : [])
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if cap.canForget {
                Button(role: .destructive) { store.requestForget(for: item) } label: {
                    Label("忘记", systemImage: "trash")
                }
            }
            if cap.canTerminate {
                Button(role: .destructive) { store.requestTerminate(for: item) } label: {
                    Label("结束", systemImage: "stop.circle")
                }
            }
            if cap.canRevokeShare {
                Button(role: .destructive) { store.requestRevokeShare(for: item) } label: {
                    Label("撤销共享", systemImage: "person.2.slash")
                }
            }
            if cap.canRename {
                Button { store.requestRename(for: item) } label: {
                    Label("重命名", systemImage: "pencil")
                }
                .tint(.indigo)
            }
        }
        .contextMenu {
            if let primaryTitle = item.primaryActionTitle {
                Button { store.openPrimaryAction(for: item) } label: {
                    Label(primaryTitle, systemImage: cap.canAttachOrFocus ? "arrow.uturn.left.circle" : "clock.arrow.circlepath")
                }
            }
            if cap.canRename {
                Button { store.requestRename(for: item) } label: {
                    Label("重命名", systemImage: "pencil")
                }
            }
            if cap.canRevokeShare || cap.canTerminate || cap.canForget {
                Divider()
            }
            if cap.canRevokeShare {
                Button(role: .destructive) { store.requestRevokeShare(for: item) } label: {
                    Label("撤销共享", systemImage: "person.2.slash")
                }
            }
            if cap.canTerminate {
                Button(role: .destructive) { store.requestTerminate(for: item) } label: {
                    Label("结束会话", systemImage: "stop.circle")
                }
            }
            if cap.canForget {
                Button(role: .destructive) { store.requestForget(for: item) } label: {
                    Label("忘记", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func statusAndRouteLine(_ item: TerminalSessionManagementItem) -> some View {
        let status = Label {
            Text(verbatim: item.controlRole.statusText)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: item.controlRole.symbolName)
                .accessibilityHidden(true)
        }
        .labelStyle(.titleAndIcon)
        .airttyConnectionPromptFont(.caption, weight: item.controlRole == .localController ? .medium : .regular)
        .foregroundStyle(
            item.controlRole == .localController
                ? TerminalSessionManagementStyle.liveForeground(colorScheme)
                : .secondary
        )

        if item.routeState != .hidden {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    status
                    Spacer(minLength: 4)
                    RouteBadgeView(
                        route: item.route,
                        state: item.routeState,
                        detailContext: .init(destination: item.hostLabel)
                    )
                }
                VStack(alignment: .leading, spacing: 4) {
                    status
                    RouteBadgeView(
                        route: item.route,
                        state: item.routeState,
                        detailContext: .init(destination: item.hostLabel)
                    )
                }
            }
        } else {
            status
        }
    }

    private var existingFourTabBar: some View {
        HStack(spacing: 0) {
            tabBarItem("收件箱", symbol: "tray.fill", selected: false)
            tabBarItem("终端", symbol: "terminal.fill", selected: true)
            tabBarItem("节点", symbol: "server.rack", selected: false)
            tabBarItem("设置", symbol: "gearshape.fill", selected: false)
        }
        .padding(.top, 8)
        .padding(.bottom, 20)
        .background(TerminalSessionManagementStyle.surfaceBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("标签栏")
    }

    private func tabBarItem(_ title: String, symbol: String, selected: Bool) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol)
                .imageScale(.medium)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .airttyConnectionPromptFont(.caption2, weight: selected ? .semibold : .regular)
        }
        .foregroundStyle(selected ? TerminalSessionManagementStyle.actionForeground(colorScheme) : .secondary)
        .frame(maxWidth: .infinity, minHeight: 44)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
