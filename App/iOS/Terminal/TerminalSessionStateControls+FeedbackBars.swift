import SSHMonCore
import SwiftUI

// MARK: - OSC 52 Clipboard Confirmation & Transient Target/Delivery Feedback Bars

struct TerminalOSC52ClipboardBar: View {
    let preview: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.accentText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("远端程序请求写入剪贴板")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.text)
                Text(verbatim: preview)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            Button(action: onCancel) {
                Text("拒绝")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                    .padding(.horizontal, 10)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: onConfirm) {
                Text("复制")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.ctaForeground)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(MobilePalette.ctaFill, in: Capsule())
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(contrast == .increased ? MobilePalette.strongLine : MobilePalette.line)
                .frame(height: contrast == .increased ? 1 : 0.5)
        }
    }
}

struct TerminalTransientFeedbackBar: View {
    let message: String
    let onDismiss: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.amber)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Text("知道了")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                    .padding(.horizontal, 10)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobilePalette.attentionFill)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(contrast == .increased ? MobilePalette.strongLine : MobilePalette.line)
                .frame(height: contrast == .increased ? 1 : 0.5)
        }
    }
}
