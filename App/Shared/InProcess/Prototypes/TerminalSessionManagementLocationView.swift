import SSHMonCore
import SwiftUI

struct TerminalSessionManagementMacLocationView: View {
    enum LocationKind { case thisMac, remoteNode }
    enum LoadState { case populated, empty, loading, offline }

    let location: LocationKind
    let loadState: LoadState
    @Bindable var store: TerminalSessionManagementStore

    @Environment(\.colorScheme) private var colorScheme

    private var locationTitle: String {
        location == .thisMac ? "这台 Mac 上的会话" : "Mac Studio 上的会话"
    }

    private var items: [TerminalSessionManagementItem] {
        location == .thisMac ? store.localSessions : store.remoteSessions
    }

    private var selectedID: UUID? {
        get { location == .thisMac ? store.selectedLocalSessionID : store.selectedRemoteSessionID }
    }

    private func setSelected(_ id: UUID) {
        if location == .thisMac {
            store.selectedLocalSessionID = id
        } else {
            store.selectedRemoteSessionID = id
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detailPane
        }
        .background(TerminalSessionManagementStyle.windowBackground)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: "AirTTY")
                .airttyConnectionPromptFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 4) {
                sidebarItem("收件箱", symbol: "tray", badge: "2", selected: false)
                sidebarItem("项目", symbol: "folder", badge: nil, selected: false)
            }

            Divider()

            Text(verbatim: "位置")
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 4) {
                sidebarItem(
                    "这台 Mac", symbol: "desktopcomputer",
                    badge: badgeCount(for: .thisMac, defaultCount: store.localSessions.count),
                    selected: location == .thisMac
                )
                sidebarItem(
                    "Mac Studio", symbol: "point.3.connected.trianglepath.dotted",
                    badge: badgeCount(for: .remoteNode, defaultCount: store.remoteSessions.count),
                    selected: location == .remoteNode
                )
                sidebarItem("prod-eu-01", symbol: "server.rack", badge: nil, selected: false)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: 204, alignment: .topLeading)
        .background(.primary.opacity(0.03))
    }

    private func badgeCount(for target: LocationKind, defaultCount: Int) -> String? {
        guard target == location else { return "\(defaultCount)" }
        switch loadState {
        case .populated: return "\(defaultCount)"
        case .empty: return "0"
        case .loading: return nil
        case .offline: return "1"
        }
    }

    private func sidebarItem(_ title: String, symbol: String, badge: String?, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .airttyConnectionPromptFont(.callout, weight: selected ? .semibold : .regular)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let badge {
                Text(verbatim: badge)
                    .airttyConnectionPromptFont(.caption2, design: .monospaced)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: TerminalSessionManagementStyle.minTarget, alignment: .leading)
        .background(
            selected ? TerminalSessionManagementStyle.selectionFill(colorScheme) : Color.clear,
            in: RoundedRectangle(cornerRadius: 7)
        )
        .foregroundStyle(selected ? .primary : .secondary)
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            toolbarHeader
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    detailContent
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var toolbarHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                titleText
                Spacer(minLength: 8)
                toolbarTrailing
            }
            VStack(alignment: .leading, spacing: 6) {
                titleText
                toolbarTrailing
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private var titleText: some View {
        Text(verbatim: locationTitle)
            .airttyConnectionPromptFont(.headline, weight: .semibold)
            .accessibilityAddTraits(.isHeader)
    }

    private var toolbarTrailing: some View {
        HStack(spacing: 8) {
            if location == .remoteNode {
                RouteBadgeView(
                    route: loadState == .offline ? nil : TerminalSessionManagementFixtureBank.sampleRoute(.lan, rtt: 3, engine: .netd),
                    state: loadState == .offline ? .disconnected : .observing,
                    detailContext: .init(destination: "Mac Studio")
                )
            }
            TerminalSessionManagementToolbarPlusButton {
                store.lastActionBanner = "已新建终端"
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch loadState {
        case .empty:
            TerminalSessionManagementStatePlaceholder(
                kind: .empty(
                    title: "暂无会话",
                    detail: "新建终端后，关闭 App 也会保持运行。"
                ),
                primaryLabel: "新建终端",
                primaryAction: { store.lastActionBanner = "已新建终端" }
            )

        case .loading:
            TerminalSessionManagementStatePlaceholder(
                kind: .loading(title: "正在加载会话…")
            )

        case .offline:
            TerminalSessionManagementStatePlaceholder(
                kind: .offline(
                    title: "无法连接 Mac Studio",
                    detail: "仍可查看本地保存的上次画面。"
                ),
                primaryLabel: "重试",
                primaryAction: { store.lastActionBanner = "正在重试连接" }
            )
            offlineCachedList

        case .populated:
            TerminalSessionManagementListSurface {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    TerminalSessionManagementManagedRow(
                        item: item,
                        showHostName: false,
                        isSelected: selectedID == item.id,
                        onSelect: { setSelected(item.id) },
                        onPrimaryAction: { store.openPrimaryAction(for: item) },
                        onReconnect: { store.reconnectNewShell(for: item) },
                        onRename: { store.requestRename(for: item) },
                        onTerminate: { store.requestTerminate(for: item) },
                        onForget: { store.requestForget(for: item) },
                        onRevokeShare: { store.requestRevokeShare(for: item) },
                        onRetryRemoval: { store.retryRemoval(for: item.id) }
                    )
                    if index < items.count - 1 {
                        Divider().padding(.leading, 14)
                    }
                }
            }
            #if os(macOS)
            .focusable()
            .onKeyPress(.return) {
                if let current = items.first(where: { $0.id == selectedID }) {
                    store.openPrimaryAction(for: current)
                    return .handled
                }
                return .ignored
            }
            #endif
        }
    }

    private var offlineCachedList: some View {
        let offlineItem = TerminalSessionManagementFixtureBank.makeOfflinePreservedItem(
            name: "gpu-train-01", commandSummary: "python · ~/ml/train.py"
        )
        return TerminalSessionManagementListSurface {
            TerminalSessionManagementManagedRow(
                item: offlineItem,
                showHostName: false,
                onPrimaryAction: { store.openPrimaryAction(for: offlineItem) },
                onReconnect: { store.reconnectNewShell(for: offlineItem) },
                onRename: {},
                onTerminate: {},
                onForget: { store.requestForget(for: offlineItem) },
                onRevokeShare: {},
                onRetryRemoval: {}
            )
        }
    }
}
