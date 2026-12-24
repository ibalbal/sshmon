import SSHMonCore
import SwiftUI

struct TerminalSessionManagementIPadSplitControlsView: View {
    @Bindable var store: TerminalSessionManagementStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ZStack(alignment: .topTrailing) {
            TerminalSessionManagementIPadMultiPaneView(store: store)
                .allowsHitTesting(false)

            Color.black.opacity(colorScheme == .dark ? 0.35 : 0.14)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            popoverSurface
                .frame(width: dynamicTypeSize.isAccessibilitySize ? 440 : 352)
                .padding(.top, 56)
                .padding(.trailing, 18)
                .padding(.bottom, 18)
        }
    }

    private var popoverSurface: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: "窗格布局")
                        .airttyConnectionPromptFont(.headline, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Text(verbatim: "\(store.paneCount) / \(TerminalSessionManagementSplitTree.maxLeaves)")
                        .airttyConnectionPromptFont(.caption, weight: .semibold, design: .monospaced)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    splitActionRow("向右拆分", shortcut: "⌘D", symbol: "rectangle.split.2x1", enabled: store.canSplitMore) {
                        store.splitFocusedPane(axis: .horizontal)
                    }
                    splitActionRow("向下拆分", shortcut: "⇧⌘D", symbol: "rectangle.split.1x2", enabled: store.canSplitMore) {
                        store.splitFocusedPane(axis: .vertical)
                    }
                    if !store.canSplitMore {
                        Text(verbatim: "已达 8 窗格上限")
                            .airttyConnectionPromptFont(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                    }
                    splitActionRow("等分窗格", shortcut: "⇧⌘=", symbol: "square.grid.2x2", enabled: store.paneCount > 1) {
                        store.equalizePanes()
                    }
                    splitActionRow("关闭当前窗格", shortcut: "⌘W", symbol: "xmark.rectangle", enabled: store.paneCount > 1) {
                        store.closeFocusedPane()
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "当前窗格")
                        .airttyConnectionPromptFont(.caption, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)

                    ForEach(Array(store.splitTree.leaves.enumerated()), id: \.element) { idx, paneID in
                        if let pane = store.panesByID[paneID] {
                            let focused = store.focusedPaneID == paneID
                            Button {
                                store.focusPane(paneID)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(verbatim: "\(idx + 1)")
                                        .airttyConnectionPromptFont(.caption, weight: .semibold, design: .monospaced)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                    Text(verbatim: "\(pane.title) · \(pane.hostLabel)")
                                        .airttyConnectionPromptFont(.callout, weight: focused ? .semibold : .regular)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 4)
                                    if focused {
                                        Image(systemName: "checkmark")
                                            .airttyConnectionPromptFont(.caption, weight: .semibold)
                                            .foregroundStyle(TerminalSessionManagementStyle.actionForeground(colorScheme))
                                            .accessibilityLabel("当前焦点")
                                    }
                                }
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: TerminalSessionManagementStyle.minTarget, alignment: .leading)
                                .background(
                                    focused ? TerminalSessionManagementStyle.selectionFill(colorScheme) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "伴随面板")
                        .airttyConnectionPromptFont(.caption, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)

                    ForEach(TerminalSessionManagementCompanionKind.allCases) { kind in
                        let selected = store.companionPane == kind
                        Button {
                            store.companionPane = kind
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: kind.symbolName)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                Text(verbatim: kind.rawValue)
                                    .airttyConnectionPromptFont(.callout, weight: selected ? .semibold : .regular)
                                Spacer(minLength: 4)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .airttyConnectionPromptFont(.caption, weight: .semibold)
                                        .foregroundStyle(TerminalSessionManagementStyle.actionForeground(colorScheme))
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: TerminalSessionManagementStyle.minTarget, alignment: .leading)
                            .background(
                                selected ? TerminalSessionManagementStyle.selectionFill(colorScheme) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
        }
        .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.primary.opacity(contrast == .increased ? 0.42 : 0.16), lineWidth: 1)
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 18, y: 8)
    }

    private func splitActionRow(
        _ title: String, shortcut: String, symbol: String, enabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(enabled ? .primary : .secondary)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.callout, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Text(verbatim: shortcut)
                    .airttyConnectionPromptFont(.caption, design: .monospaced)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: TerminalSessionManagementStyle.minTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }
}
