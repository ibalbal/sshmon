import SSHMonCore
import SwiftUI

struct TerminalSplitPaneItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let subtitle: String
    let isFocused: Bool
}

enum TerminalSplitCompanionChoice: String, CaseIterable, Identifiable, Sendable {
    case none = "关闭"
    case diff = "Diff"
    case telemetry = "监控"
    case sftp = "SFTP"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .none: return "rectangle"
        case .diff: return "doc.text.magnifyingglass"
        case .telemetry: return "waveform.path.ecg"
        case .sftp: return "folder"
        }
    }
}

/// iPad 8-pane split control popover: split right/down (`⌘D` / `⇧⌘D`) with explicit 8-pane limit feedback,
/// equalize (`⇧⌘=`), close focused pane (`⌘W`), numbered active pane switcher, independent companion pane
/// picker (outside the 8-pane quota), and broadcast input toggle.
struct TerminalSplitControlsPopover: View {
    let panes: [TerminalSplitPaneItem]
    let maxLeaves: Int
    let companionPane: TerminalSplitCompanionChoice
    let canBroadcastInput: Bool
    let isBroadcastInputEnabled: Bool
    let onSplitRight: () -> Void
    let onSplitDown: () -> Void
    let onEqualize: () -> Void
    let onCloseFocused: () -> Void
    let onFocusPane: (UUID) -> Void
    let onSelectCompanion: (TerminalSplitCompanionChoice) -> Void
    let onToggleBroadcast: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    private var canSplitMore: Bool {
        panes.count > 0 && panes.count < maxLeaves
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("窗格布局")
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Text(verbatim: "\(panes.count) / \(maxLeaves)")
                        .font(MobileType.monoCaptionStrong)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                }

                Divider().overlay(MobilePalette.line)

                VStack(alignment: .leading, spacing: 2) {
                    actionRow("向右拆分", shortcut: "⌘D", symbol: "rectangle.split.2x1", enabled: canSplitMore, action: onSplitRight)
                    actionRow("向下拆分", shortcut: "⇧⌘D", symbol: "rectangle.split.1x2", enabled: canSplitMore, action: onSplitDown)
                    if !canSplitMore {
                        Text("已达 \(maxLeaves) 窗格上限，关闭任一窗格后可继续拆分。")
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    actionRow("等分全部窗格", shortcut: "⇧⌘=", symbol: "square.grid.2x2", enabled: panes.count > 1, action: onEqualize)
                    actionRow("关闭当前窗格", shortcut: "⌘W", symbol: "xmark.rectangle", enabled: panes.count > 1, action: onCloseFocused)
                }

                if !panes.isEmpty {
                    Divider().overlay(MobilePalette.line)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前窗格")
                            .font(MobileType.captionStrong)
                            .foregroundStyle(MobilePalette.secondary)
                            .padding(.horizontal, 8)
                            .accessibilityAddTraits(.isHeader)

                        ForEach(Array(panes.enumerated()), id: \.element.id) { idx, pane in
                            Button {
                                onFocusPane(pane.id)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(verbatim: "\(idx + 1)")
                                        .font(MobileType.monoCaptionStrong)
                                        .monospacedDigit()
                                        .foregroundStyle(MobilePalette.secondary)
                                        .frame(width: 18, alignment: .trailing)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: pane.title)
                                            .font(pane.isFocused ? MobileType.subheadlineStrong : MobileType.subheadline)
                                            .foregroundStyle(MobilePalette.text)
                                            .lineLimit(1)
                                        if !pane.subtitle.isEmpty {
                                            Text(verbatim: pane.subtitle)
                                                .font(MobileType.caption)
                                                .foregroundStyle(MobilePalette.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if pane.isFocused {
                                        Image(systemName: "checkmark")
                                            .font(MobileType.captionStrong)
                                            .foregroundStyle(MobilePalette.accentText)
                                            .accessibilityLabel("当前焦点")
                                    }
                                }
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
                                .background(
                                    pane.isFocused ? MobilePalette.accentSoft : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(pane.isFocused ? .isSelected : [])
                        }
                    }
                }

                Divider().overlay(MobilePalette.line)

                VStack(alignment: .leading, spacing: 4) {
                    Text("伴随面板（不占用 \(maxLeaves) 窗格配额）")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                        .accessibilityAddTraits(.isHeader)

                    ForEach(TerminalSplitCompanionChoice.allCases) { choice in
                        let selected = companionPane == choice
                        Button {
                            onSelectCompanion(choice)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: choice.symbolName)
                                    .font(MobileType.footnoteStrong)
                                    .foregroundStyle(selected ? MobilePalette.accentText : MobilePalette.secondary)
                                    .frame(width: 20)
                                    .accessibilityHidden(true)
                                Text(choice.rawValue)
                                    .font(selected ? MobileType.subheadlineStrong : MobileType.subheadline)
                                    .foregroundStyle(MobilePalette.text)
                                Spacer(minLength: 4)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(MobileType.captionStrong)
                                        .foregroundStyle(MobilePalette.accentText)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
                            .background(
                                selected ? MobilePalette.accentSoft : Color.clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }

                if canBroadcastInput {
                    Divider().overlay(MobilePalette.line)
                    Button(action: onToggleBroadcast) {
                        HStack(spacing: 8) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .foregroundStyle(isBroadcastInputEnabled ? MobilePalette.amber : MobilePalette.secondary)
                                .accessibilityHidden(true)
                            Text(isBroadcastInputEnabled ? "关闭分屏广播输入" : "开启分屏广播输入")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
        }
        .background(MobilePalette.surface)
        .overlay {
            if contrast == .increased {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(MobilePalette.strongLine, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private func actionRow(
        _ title: String,
        shortcut: String,
        symbol: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(enabled ? MobilePalette.text : MobilePalette.muted)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(MobileType.subheadlineMedium)
                    .foregroundStyle(enabled ? MobilePalette.text : MobilePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Text(verbatim: shortcut)
                    .font(MobileType.monoCaption)
                    .foregroundStyle(MobilePalette.secondary)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }
}

private extension MobileType {
    static let subheadlineMedium = Font.system(.subheadline, design: .default, weight: .medium)
}

/// Lossless compact/Stage Manager pane switcher strip shown when a multi-pane split tree
/// collapses to a single visible terminal pane on narrow widths.
struct TerminalCollapsedPaneStrip: View {
    let panes: [TerminalSplitPaneItem]
    let maxLeaves: Int
    let onFocusPane: (UUID) -> Void
    let onOpenSplitPopover: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(panes.enumerated()), id: \.element.id) { idx, pane in
                        Button {
                            onFocusPane(pane.id)
                        } label: {
                            Text(verbatim: "\(idx + 1). \(pane.title)")
                                .font(pane.isFocused ? MobileType.captionStrong : MobileType.captionMedium)
                                .monospacedDigit()
                                .foregroundStyle(pane.isFocused ? MobilePalette.accentText : MobilePalette.secondary)
                                .padding(.horizontal, 10)
                                .frame(minHeight: MobileMetrics.minTapSize)
                                .background(
                                    pane.isFocused ? MobilePalette.accentSoft : MobilePalette.elevated,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(
                                            pane.isFocused
                                                ? MobilePalette.accent.opacity(contrast == .increased ? 0.85 : 0.45)
                                                : (contrast == .increased ? MobilePalette.strongLine : MobilePalette.line),
                                            lineWidth: contrast == .increased ? 1.2 : 0.75
                                        )
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(pane.isFocused ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            }

            Button(action: onOpenSplitPopover) {
                Label("\(panes.count) / \(maxLeaves)", systemImage: "square.grid.2x2")
                    .font(MobileType.monoCaptionStrong)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.text)
                    .padding(.horizontal, 10)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("已折叠 \(panes.count) 个窗格，打开窗格切换列表")
        }
        .padding(.horizontal, 12)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
    }
}
