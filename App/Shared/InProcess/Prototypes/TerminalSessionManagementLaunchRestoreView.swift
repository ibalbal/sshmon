import SSHMonCore
import SwiftUI

struct TerminalSessionManagementMacLaunchRestoreView: View {
    @Bindable var store: TerminalSessionManagementStore
    @Environment(\.colorScheme) private var colorScheme

    private var activeTab: TerminalSessionManagementTabFixture {
        store.launchTabs.first(where: { $0.id == store.selectedLaunchTabID }) ?? store.launchTabs[0]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            tabBar
            Divider()
            splitWorkspace
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(TerminalSessionManagementStyle.windowBackground)
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.launchTabs) { tab in
                        tabButton(tab)
                    }
                }
            }
            TerminalSessionManagementToolbarPlusButton {
                store.lastActionBanner = "已新建终端"
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func tabButton(_ tab: TerminalSessionManagementTabFixture) -> some View {
        let isSelected = tab.id == activeTab.id
        return Button {
            store.selectLaunchTab(tab.id)
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: tab.title)
                    .airttyConnectionPromptFont(.callout, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                if tab.panes.count > 1 {
                    Text(verbatim: "\(tab.panes.count)")
                        .airttyConnectionPromptFont(.caption2, design: .monospaced)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                }
                if let degraded = tab.phase.degradedLabel {
                    Text(verbatim: degraded)
                        .airttyConnectionPromptFont(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(minHeight: TerminalSessionManagementStyle.minTarget)
            .background(
                isSelected ? TerminalSessionManagementStyle.surfaceBackground : Color.clear,
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.primary.opacity(0.16), lineWidth: 1)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var splitWorkspace: some View {
        if activeTab.panes.count <= 1, let single = activeTab.panes.first {
            paneView(single)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    ForEach(activeTab.panes) { pane in
                        paneView(pane)
                    }
                }
                VStack(spacing: 10) {
                    ForEach(activeTab.panes) { pane in
                        paneView(pane)
                    }
                }
            }
        }
    }

    private func paneView(_ pane: TerminalSessionManagementPaneFixture) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    paneIdentity(pane)
                    Spacer(minLength: 6)
                    paneTrailing(pane)
                }
                VStack(alignment: .leading, spacing: 4) {
                    paneIdentity(pane)
                    paneTrailing(pane)
                }
            }
            .frame(minHeight: TerminalSessionManagementStyle.minTarget + 6)
            .padding(.horizontal, 2)

            TerminalSessionManagementTerminalPreview(
                lines: pane.commandSample,
                statusTitle: pane.title,
                activePrompt: pane.activePrompt
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func paneIdentity(_ pane: TerminalSessionManagementPaneFixture) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: pane.title)
                .airttyConnectionPromptFont(.caption, weight: .semibold)
            Text(verbatim: pane.hostLabel)
                .airttyConnectionPromptFont(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func paneTrailing(_ pane: TerminalSessionManagementPaneFixture) -> some View {
        if let degraded = pane.degradedStatus {
            HStack(spacing: 8) {
                Label {
                    Text(verbatim: degraded)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "clock.arrow.circlepath")
                        .accessibilityHidden(true)
                }
                .airttyConnectionPromptFont(.caption2, weight: .medium)
                .foregroundStyle(.secondary)

                Button {
                    store.lastActionBanner = "正在重新连接「\(pane.title)」"
                } label: {
                    Text(verbatim: "重新连接")
                        .airttyConnectionPromptFont(.caption2, weight: .semibold)
                        .padding(.horizontal, 8)
                        .frame(minHeight: TerminalSessionManagementStyle.minTarget)
                }
                .buttonStyle(.bordered)
                .tint(TerminalSessionManagementStyle.actionForeground(colorScheme))
            }
        } else if pane.routeState != .hidden {
            RouteBadgeView(
                route: pane.route,
                state: pane.routeState,
                detailContext: .init(destination: pane.hostLabel)
            )
        }
    }
}
