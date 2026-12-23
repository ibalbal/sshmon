import SwiftUI
import SSHMonCore

/// Shared metrics & colors for native diff rows (crisp monospaced gutters, low-chroma tints).
enum DiffRowStyle {
    static let codeFont = Font.system(size: 11, design: .monospaced)
    static let gutterFont = Font.system(size: 10, design: .monospaced)
    static let gutterWidth: CGFloat = 36

    static func background(for kind: DiffLineKind?) -> Color {
        switch kind {
        case .addition: return MonitorColor.mint.opacity(0.13)
        case .deletion: return MonitorColor.coral.opacity(0.13)
        case .meta: return MonitorColor.blue.opacity(0.08)
        case .context, .none: return Color.clear
        }
    }

    static func sign(for kind: DiffLineKind) -> String {
        switch kind {
        case .addition: return "+"
        case .deletion: return "-"
        case .context, .meta: return " "
        }
    }

    static func signColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .addition: return MonitorColor.mint
        case .deletion: return MonitorColor.coral
        case .context, .meta: return MonitorColor.secondary
        }
    }
}

/// Line-number gutter cell (blank when the number is absent on that side).
struct DiffGutterCell: View {
    let number: Int?

    var body: some View {
        Text(verbatim: number.map(String.init) ?? "")
            .font(DiffRowStyle.gutterFont)
            .monospacedDigit()
            .foregroundStyle(SettingsPalette.tertiaryText)
            .frame(width: DiffRowStyle.gutterWidth, alignment: .trailing)
            .padding(.trailing, 4)
            .padding(.vertical, 1)
    }
}

/// Hover-revealed `+` trigger for composing an inline line comment.
struct DiffCommentTrigger: View {
    let visible: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus.bubble.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(SettingsPalette.onBlue)
                .frame(width: 18, height: 16)
                .background(MonitorColor.blue, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .help(Text(verbatim: "添加行级批注"))
        .accessibilityLabel(Text(verbatim: "添加行级批注"))
        .frame(width: 24, height: 18)
    }
}

/// Single unified-mode diff line with old/new gutters and cached syntax highlighting.
struct DiffUnifiedLineRowView: View {
    let rowID: String
    let filePath: String
    let line: DiffLine
    let language: DiffLanguage
    let isDark: Bool
    let onComment: (DiffCommentAnchor) -> Void

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            DiffGutterCell(number: line.oldLineNumber)
            DiffGutterCell(number: line.newLineNumber)
            DiffCommentTrigger(visible: hovering && DiffReviewPanelState.anchor(for: line) != nil) {
                guard let anchor = DiffReviewPanelState.anchor(for: line) else { return }
                onComment(DiffCommentAnchor(filePath: filePath, side: anchor.side, line: anchor.line, anchorText: line.text))
            }
            Text(verbatim: DiffRowStyle.sign(for: line.kind))
                .font(DiffRowStyle.codeFont)
                .foregroundStyle(DiffRowStyle.signColor(for: line.kind))
                .frame(width: 12, alignment: .center)
            Text(DiffSyntaxAttributedBuilder.shared.attributed(rowID: rowID, text: line.text, language: language, isDark: isDark))
                .font(DiffRowStyle.codeFont)
                .foregroundStyle(MonitorColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 1)
        }
        .background(DiffRowStyle.background(for: line.kind))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            if let anchor = DiffReviewPanelState.anchor(for: line) {
                Button {
                    onComment(DiffCommentAnchor(filePath: filePath, side: anchor.side, line: anchor.line, anchorText: line.text))
                } label: {
                    Label("添加行级批注", systemImage: "plus.bubble")
                }
            }
        }
    }
}

/// Aligned side-by-side row (left = old, right = new) sharing the same LRU attributed cache.
struct DiffSplitLineRowView: View {
    let rowID: String
    let filePath: String
    let row: SideBySideDiffRow
    let language: DiffLanguage
    let isDark: Bool
    let onComment: (DiffCommentAnchor) -> Void

    @State private var hoverSide: DiffCommentSide?

    var body: some View {
        if row.isMeta {
            DiffHunkHeaderRowView(text: row.left?.text ?? row.right?.text ?? "")
        } else {
            HStack(alignment: .top, spacing: 0) {
                half(line: row.left, side: .old)
                SettingsPalette.divider.frame(width: 0.75)
                half(line: row.right, side: .new)
            }
        }
    }

    @ViewBuilder
    private func half(line: DiffLine?, side: DiffCommentSide) -> some View {
        let number = side == .old ? line?.oldLineNumber : line?.newLineNumber
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            DiffGutterCell(number: number)
            DiffCommentTrigger(visible: hoverSide == side && number != nil) {
                guard let line, let number else { return }
                onComment(DiffCommentAnchor(filePath: filePath, side: side, line: number, anchorText: line.text))
            }
            if let line {
                Text(DiffSyntaxAttributedBuilder.shared.attributed(
                    rowID: "\(rowID)#\(side.rawValue)", text: line.text, language: language, isDark: isDark
                ))
                .font(DiffRowStyle.codeFont)
                .foregroundStyle(MonitorColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 1)
            } else {
                Color.clear.frame(maxWidth: .infinity, minHeight: 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(line == nil ? SettingsPalette.subtleFill : DiffRowStyle.background(for: line?.kind == .context ? nil : line?.kind))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoverSide = side } else if hoverSide == side { hoverSide = nil }
        }
        .contextMenu {
            if let line, let number {
                Button {
                    onComment(DiffCommentAnchor(filePath: filePath, side: side, line: number, anchorText: line.text))
                } label: {
                    Label("添加行级批注", systemImage: "plus.bubble")
                }
            }
        }
    }
}

/// `@@ -a,b +c,d @@ section` hunk header row.
struct DiffHunkHeaderRowView: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(DiffRowStyle.gutterFont)
            .foregroundStyle(MonitorColor.blue)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(DiffRowStyle.background(for: .meta))
    }
}
