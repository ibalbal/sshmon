import SSHMonCore
import SwiftUI

/// Tap target describing which diff line (or existing thread) the comment sheet edits.
struct MobileDiffCommentTarget: Identifiable, Equatable {
    let filePath: String
    let side: DiffCommentSide
    let line: Int
    let anchorText: String
    var existingCommentID: String?

    var id: String { existingCommentID ?? "\(side.rawValue):\(line):\(filePath)" }
    var anchorLabel: String { "\(filePath):\(line)\(side == .old ? " (old)" : "")" }
}

/// Single unified-diff row: `old | new` gutter (tap to comment), +/- marker, and syntax-highlighted text.
struct MobileDiffUnifiedLineRow: View {
    let line: DiffLine
    let filePath: String
    let rendered: AttributedString
    let commentCount: Int
    let onComment: (MobileDiffCommentTarget) -> Void
    @State private var commentTapHaptic = 0

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Button {
                if let target = MobileDiffLineStyle.target(for: line, filePath: filePath) {
                    commentTapHaptic += 1
                    onComment(target)
                }
            } label: {
                HStack(spacing: 2) {
                    MobileDiffLineStyle.number(line.oldLineNumber)
                    MobileDiffLineStyle.number(line.newLineNumber)
                    MobileDiffCommentGutterBadge(count: commentCount)
                }
                .frame(minWidth: 84, maxWidth: 84, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(line.kind == .meta)
            .accessibilityLabel(Text("为此行添加批注"))
            .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: commentTapHaptic)

            Text(MobileDiffLineStyle.marker(line.kind))
                .font(MobileType.monoCaption)
                .foregroundStyle(MobileDiffLineStyle.markerColor(line.kind))
                .frame(width: 12, alignment: .leading)
            Text(rendered)
                .font(MobileType.monoCaption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 1.5)
        .padding(.trailing, 6)
        .background(MobileDiffLineStyle.background(line.kind))
        .contextMenu {
            if let target = MobileDiffLineStyle.target(for: line, filePath: filePath) {
                Button {
                    commentTapHaptic += 1
                    onComment(target)
                } label: {
                    Label("添加批注", systemImage: "plus.bubble")
                }
            }
        }
    }
}

/// Side-by-side row: left (old) and right (new) half, each with its own tap-to-comment gutter.
struct MobileDiffSplitLineRow: View {
    let row: SideBySideDiffRow
    let filePath: String
    let renderer: (DiffLine) -> AttributedString
    let commentCount: (DiffLine, DiffCommentSide) -> Int
    let onComment: (MobileDiffCommentTarget) -> Void

    var body: some View {
        if row.isMeta, let meta = row.left ?? row.right {
            MobileDiffHunkHeaderRow(text: meta.text)
        } else {
            HStack(alignment: .top, spacing: 1) {
                half(row.left, side: .old)
                half(row.right, side: .new)
            }
        }
    }

    @ViewBuilder
    private func half(_ line: DiffLine?, side: DiffCommentSide) -> some View {
        HStack(alignment: .top, spacing: 4) {
            if let line {
                Button {
                    if let target = MobileDiffLineStyle.target(for: line, filePath: filePath, preferredSide: side) {
                        onComment(target)
                    }
                } label: {
                    HStack(spacing: 2) {
                        MobileDiffLineStyle.number(side == .old ? line.oldLineNumber : line.newLineNumber)
                        MobileDiffCommentGutterBadge(count: commentCount(line, side))
                    }
                    .frame(minWidth: 52, maxWidth: 52, minHeight: 28, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("为此行添加批注"))
                Text(renderer(line))
                    .font(MobileType.monoCaption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .contextMenu {
                        if let target = MobileDiffLineStyle.target(for: line, filePath: filePath, preferredSide: side) {
                            Button { onComment(target) } label: {
                                Label("添加批注", systemImage: "plus.bubble")
                            }
                        }
                    }
            } else {
                Color.clear.frame(maxWidth: .infinity, minHeight: 14)
            }
        }
        .padding(.vertical, 1.5)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(line.map { MobileDiffLineStyle.background($0.kind) } ?? MobilePalette.elevated.opacity(0.35))
    }
}

struct MobileDiffHunkHeaderRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(MobileType.monoMicro)
            .foregroundStyle(MobilePalette.cyan)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(MobilePalette.cyan.opacity(0.08))
    }
}

struct MobileDiffCommentGutterBadge: View {
    let count: Int

    var body: some View {
        Group {
            if count > 0 {
                Image(systemName: "text.bubble.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MobilePalette.amber)
            } else {
                Image(systemName: "plus.bubble")
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(MobilePalette.muted.opacity(0.55))
            }
        }
        .frame(width: 14)
    }
}

/// Shared colors, markers, and comment anchors for diff rows.
enum MobileDiffLineStyle {
    static func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .font(MobileType.monoMicro)
            .monospacedDigit()
            .foregroundStyle(MobilePalette.muted)
            .frame(width: 32, alignment: .trailing)
    }

    static func marker(_ kind: DiffLineKind) -> String {
        switch kind {
        case .addition: return "+"
        case .deletion: return "-"
        case .context, .meta: return " "
        }
    }

    static func markerColor(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .addition: return MobilePalette.pulse
        case .deletion: return MobilePalette.coral
        case .context, .meta: return MobilePalette.muted
        }
    }

    static func background(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .addition: return MobilePalette.pulse.opacity(0.12)
        case .deletion: return MobilePalette.coral.opacity(0.12)
        case .context: return Color.clear
        case .meta: return MobilePalette.cyan.opacity(0.06)
        }
    }

    /// Deletions anchor on the old side; additions / context anchor on the new side (GitHub semantics).
    static func target(
        for line: DiffLine,
        filePath: String,
        preferredSide: DiffCommentSide? = nil
    ) -> MobileDiffCommentTarget? {
        guard line.kind != .meta else { return nil }
        let side: DiffCommentSide = preferredSide ?? (line.kind == .deletion ? .old : .new)
        guard let number = side == .old ? line.oldLineNumber : line.newLineNumber else { return nil }
        return MobileDiffCommentTarget(
            filePath: filePath,
            side: side,
            line: number,
            anchorText: String(line.text.prefix(200))
        )
    }

    static func commentSide(for line: DiffLine) -> DiffCommentSide {
        line.kind == .deletion ? .old : .new
    }

    static func lineNumber(for line: DiffLine, side: DiffCommentSide) -> Int? {
        side == .old ? line.oldLineNumber : line.newLineNumber
    }
}
