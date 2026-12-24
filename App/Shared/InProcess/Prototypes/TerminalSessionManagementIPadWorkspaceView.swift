import SSHMonCore
import SwiftUI

struct TerminalSessionManagementIPadMultiPaneView: View {
    @Bindable var store: TerminalSessionManagementStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            topWorkspaceBar
            Divider()
            HStack(spacing: 0) {
                if store.companionPane != .none {
                    companionSidePanel
                    Divider()
                }
                paneGridCanvas
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(TerminalSessionManagementStyle.windowBackground)
    }

    private var topWorkspaceBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                leadingTitle
                Spacer(minLength: 8)
                trailingControls
            }
            VStack(alignment: .leading, spacing: 8) {
                leadingTitle
                trailingControls
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(TerminalSessionManagementStyle.surfaceBackground)
    }

    private var leadingTitle: some View {
        HStack(spacing: 6) {
            Image(systemName: "sidebar.left")
                .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
                .accessibilityLabel("切换侧边栏")
            Text(verbatim: "airtty")
                .airttyConnectionPromptFont(.headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var trailingControls: some View {
        HStack(spacing: 8) {
            Button {
                store.splitFocusedPane(axis: .horizontal)
            } label: {
                Label("\(store.paneCount) / \(TerminalSessionManagementSplitTree.maxLeaves)", systemImage: "square.grid.2x2")
                    .airttyConnectionPromptFont(.callout, weight: .medium)
                    .monospacedDigit()
                    .padding(.horizontal, 10)
                    .frame(minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("窗格布局，已用 \(store.paneCount) / \(TerminalSessionManagementSplitTree.maxLeaves)")

            Button {
                store.companionPane = store.companionPane == .none ? .diff : .none
            } label: {
                Label(store.companionPane.rawValue, systemImage: store.companionPane.symbolName)
                    .airttyConnectionPromptFont(.callout, weight: .medium)
                    .padding(.horizontal, 10)
                    .frame(minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("伴随面板，\(store.companionPane.rawValue)")

            TerminalSessionManagementToolbarPlusButton {
                store.lastActionBanner = "已新建终端"
            }
        }
    }

    private var companionSidePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: store.companionPane.symbolName)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(verbatim: "Diff · TerminalSplitTree.swift")
                        .airttyConnectionPromptFont(.callout, weight: .semibold)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "@@ -12,6 +12,7 @@")
                        .foregroundStyle(.secondary)
                    Text(verbatim: " public struct TerminalSplitTree {")
                        .foregroundStyle(.secondary)
                    Text(verbatim: "+    public static let maxLeaves = 8")
                        .foregroundStyle(TerminalSessionManagementStyle.liveForeground(colorScheme))
                    Text(verbatim: "     public var root: Node?")
                        .foregroundStyle(.secondary)
                    Text(verbatim: "     public var focused: UUID?")
                        .foregroundStyle(.secondary)
                }
                .airttyConnectionPromptFont(.caption, design: .monospaced)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.1), lineWidth: 1)
                }
            }
            .padding(12)
        }
        .frame(width: 248)
        .background(.primary.opacity(0.03))
    }

    @ViewBuilder
    private var paneGridCanvas: some View {
        if let root = store.splitTree.root {
            splitNodeView(root)
        }
    }

    private func splitNodeView(_ node: TerminalSessionManagementSplitTree.Node) -> AnyView {
        switch node {
        case let .leaf(paneID):
            return AnyView(paneTile(paneID))
        case let .split(_, axis, first, second, _):
            if axis == .horizontal {
                return AnyView(
                    HStack(spacing: 4) {
                        splitNodeView(first)
                        dividerVisual(horizontal: false)
                        splitNodeView(second)
                    }
                )
            } else {
                return AnyView(
                    VStack(spacing: 4) {
                        splitNodeView(first)
                        dividerVisual(horizontal: true)
                        splitNodeView(second)
                    }
                )
            }
        }
    }

    private func paneTile(_ paneID: UUID) -> some View {
        let pane = store.panesByID[paneID]
        let isFocused = store.focusedPaneID == paneID
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    paneHeaderIdentity(pane: pane)
                    Spacer(minLength: 4)
                    paneHeaderTrailing(pane: pane)
                }
                VStack(alignment: .leading, spacing: 4) {
                    paneHeaderIdentity(pane: pane)
                    paneHeaderTrailing(pane: pane)
                }
            }
            TerminalSessionManagementTerminalPreview(
                lines: pane?.commandSample ?? [],
                statusTitle: pane?.title ?? "shell",
                activePrompt: pane?.activePrompt
            )
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isFocused ? TerminalSessionManagementStyle.actionForeground(colorScheme) : .primary.opacity(0.14),
                    lineWidth: isFocused ? 2 : 1
                )
        }
        .onTapGesture { store.focusPane(paneID) }
    }

    private func paneHeaderIdentity(pane: TerminalSessionManagementPaneFixture?) -> some View {
        Text(verbatim: pane?.title ?? "shell")
            .airttyConnectionPromptFont(.caption, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func paneHeaderTrailing(pane: TerminalSessionManagementPaneFixture?) -> some View {
        if let degraded = pane?.degradedStatus {
            Text(verbatim: degraded)
                .airttyConnectionPromptFont(.caption2)
                .foregroundStyle(.secondary)
        } else if let pane, pane.routeState != .hidden {
            RouteBadgeView(route: pane.route, state: pane.routeState, detailContext: .init(destination: pane.hostLabel))
        }
    }

    private func dividerVisual(horizontal: Bool) -> some View {
        ZStack {
            Capsule()
                .fill(.primary.opacity(0.28))
                .frame(width: horizontal ? 40 : 4, height: horizontal ? 4 : 40)
        }
        .frame(maxWidth: horizontal ? .infinity : 10, maxHeight: horizontal ? 10 : .infinity)
        .accessibilityHidden(true)
    }
}
