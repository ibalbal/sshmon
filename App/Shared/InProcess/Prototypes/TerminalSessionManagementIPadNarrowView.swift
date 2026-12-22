import SSHMonCore
import SwiftUI

struct TerminalSessionManagementIPadNarrowView: View {
    @Bindable var store: TerminalSessionManagementStore
    @Environment(\.colorScheme) private var colorScheme

    private var focusedPane: TerminalSessionManagementPaneFixture? {
        guard let id = store.focusedPaneID else { return store.panesByID.values.first }
        return store.panesByID[id]
    }

    var body: some View {
        VStack(spacing: 0) {
            paneSwitcherBar
            Divider()
            if let pane = focusedPane {
                VStack(alignment: .leading, spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            paneHeaderLabels(pane)
                            Spacer(minLength: 4)
                            paneTrailingStatus(pane)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            paneHeaderLabels(pane)
                            paneTrailingStatus(pane)
                        }
                    }

                    TerminalSessionManagementTerminalPreview(
                        lines: pane.commandSample,
                        statusTitle: pane.title,
                        activePrompt: pane.activePrompt
                    )
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(TerminalSessionManagementStyle.windowBackground)
    }

    private var paneSwitcherBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(store.splitTree.leaves.enumerated()), id: \.element) { idx, paneID in
                        if let pane = store.panesByID[paneID] {
                            let focused = store.focusedPaneID == paneID
                            Button {
                                store.focusPane(paneID)
                            } label: {
                                Text(verbatim: "\(idx + 1). \(pane.title)")
                                    .airttyConnectionPromptFont(.caption, weight: focused ? .semibold : .medium)
                                    .monospacedDigit()
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: TerminalSessionManagementStyle.minTarget)
                                    .background(
                                        focused ? TerminalSessionManagementStyle.selectionFill(colorScheme) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8)
                                    )
                                    .foregroundStyle(
                                        focused ? TerminalSessionManagementStyle.actionForeground(colorScheme) : .secondary
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8)
                                            .strokeBorder(.primary.opacity(focused ? 0.28 : 0.14), lineWidth: 1)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(focused ? .isSelected : [])
                        }
                    }
                }
                .padding(.vertical, 8)
            }

            Text(verbatim: "\(store.paneCount) 窗格")
                .airttyConnectionPromptFont(.caption2, design: .monospaced)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .background(TerminalSessionManagementStyle.surfaceBackground)
    }

    private func paneHeaderLabels(_ pane: TerminalSessionManagementPaneFixture) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: pane.title)
                .airttyConnectionPromptFont(.headline, weight: .semibold)
            Text(verbatim: pane.hostLabel)
                .airttyConnectionPromptFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func paneTrailingStatus(_ pane: TerminalSessionManagementPaneFixture) -> some View {
        if let degraded = pane.degradedStatus {
            Text(verbatim: degraded)
                .airttyConnectionPromptFont(.caption)
                .foregroundStyle(.secondary)
        } else if pane.routeState != .hidden {
            RouteBadgeView(route: pane.route, state: pane.routeState, detailContext: .init(destination: pane.hostLabel))
        }
    }
}
