import Foundation
import SwiftUI

struct TerminalMultilinePasteSlot: View {
    let host: MacTerminalHostBinding
    let isDark: Bool
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        if let pending = host.overlay.pendingMultilinePaste {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("确认粘贴 \(pending.lineCount) 行内容到终端？")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !pending.preview.isEmpty {
                        Text(pending.preview)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                Button("粘贴") {
                    host.confirmPendingMultilinePaste()
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .controlSize(.mini)

                Button("粘贴且不再提示") {
                    host.confirmPendingMultilinePaste(disableFuturePrompts: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("取消") {
                    host.cancelPendingMultilinePaste()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(isDark ? 0.12 : 0.09))
            .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
        }
    }
}
