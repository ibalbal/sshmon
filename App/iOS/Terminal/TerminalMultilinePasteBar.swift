import SSHMonCore
import SwiftUI
import SwiftTerm
import UIKit

public struct PendingMultilinePasteItem: Equatable, Sendable {
    public let text: String
    public let lineCount: Int
    public let byteCount: Int
    public let strippedControlSequences: Bool
    public let writeTarget: TerminalWriteTarget

    public init(text: String, lineCount: Int, writeTarget: TerminalWriteTarget) {
        let inspected = MobileTerminalPasteSanitizer.inspect(text)
        self.text = inspected.sanitizedText.isEmpty ? text : inspected.sanitizedText
        self.lineCount = max(lineCount, inspected.lineCount)
        self.byteCount = self.text.utf8.count
        self.strippedControlSequences = inspected.strippedDangerousControls
        self.writeTarget = writeTarget
    }
}

/// Inline Multiline Paste Preview & Confirm Bar docked directly inside the terminal session page.
struct TerminalMultilinePasteBar: View {
    let item: PendingMultilinePasteItem
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @State private var isExpanded: Bool = false

    private var previewLines: [String] {
        let rawLines = item.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        return Array(rawLines.prefix(isExpanded ? 12 : 3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MobilePalette.amber)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("多行粘贴预览 (\(item.lineCount) 行)")
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.text)
                        if item.strippedControlSequences {
                            Text("已净化控制符")
                                .font(MobileType.monoMicro)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(MobilePalette.amber.opacity(0.18), in: Capsule())
                                .foregroundStyle(MobilePalette.amber)
                        }
                    }
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file)) · 粘贴包含换行可能立即执行命令")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    isExpanded.toggle()
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(width: 28, height: 28)
                        .background(MobilePalette.wellBackground, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收起预览" : "展开完整预览")
            }

            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(previewLines.enumerated()), id: \.offset) { idx, line in
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(idx + 1)")
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.muted)
                            .frame(width: 18, alignment: .trailing)
                        Text(line.isEmpty ? " " : line)
                            .font(MobileType.monoCaption)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(isExpanded ? 2 : 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if item.lineCount > previewLines.count {
                    Text("… 其余 \(item.lineCount - previewLines.count) 行")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.muted)
                        .padding(.leading, 26)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(MobilePalette.terminalPreviewSurface.opacity(0.85), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(MobilePalette.line, lineWidth: 0.5)
            )

            HStack(spacing: 10) {
                Button(action: onCancel) {
                    Text("取消")
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 36)
                        .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())

                Button(action: onConfirm) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.doc.on.clipboard")
                            .font(.system(size: 12, weight: .semibold))
                        Text("确认粘贴 \(item.lineCount) 行")
                            .font(MobileType.footnoteStrong)
                    }
                    .foregroundStyle(MobilePalette.ctaForeground)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 36)
                    .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(12)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.amber.opacity(0.45)).frame(height: 0.75)
        }
    }
}
