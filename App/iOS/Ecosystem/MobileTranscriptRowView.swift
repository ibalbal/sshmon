import SSHMonCore
import SwiftUI
import UIKit

/// Single solid content-layer row representing one sanitized `StructuredTranscriptEntry`.
/// Never applies `glassEffect` inside scrolling lists (`apple-design-polish-spec` §A.1).
struct MobileTranscriptRowView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let entry: StructuredTranscriptEntry
    let onCopyRedacted: (String) -> Void

    @State private var isExpanded: Bool = false

    private var safeEntry: StructuredTranscriptEntry { entry.sanitized() }

    private var isCollapsibleKind: Bool {
        switch entry.kind {
        case .toolCall, .toolResult, .thoughtSummary:
            return true
        default:
            return false
        }
    }

    private var kindMeta: (icon: String, label: LocalizedStringKey, tint: Color) {
        switch entry.kind {
        case .turnStart:
            return ("play.circle.fill", "回合开始", MobilePalette.accentText)
        case .thoughtSummary:
            return ("brain.head.profile", "思考摘要", MobilePalette.badgePurple)
        case .assistantText:
            return ("text.bubble.fill", "输出摘要", MobilePalette.cyan)
        case .toolCall:
            return ("wrench.and.screwdriver.fill", "工具调用", MobilePalette.accentText)
        case .toolResult:
            return ("checkmark.rectangle.stack.fill", "工具结果", MobilePalette.pulse)
        case .approval:
            return ("hand.raised.fill", "审批记录", MobilePalette.amber)
        case .turnStop:
            return ("stop.circle.fill", "回合结束", MobilePalette.muted)
        case .error:
            return ("xmark.octagon.fill", "异常错误", MobilePalette.coral)
        }
    }

    private var timestampText: String {
        guard entry.occurredAtUnixMs > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(entry.occurredAtUnixMs) / 1000.0)
        return Self.timeFormatter.string(from: date)
    }

    private var copyableText: String {
        let s = safeEntry
        let header = "#\(s.seq) [\(s.kind.rawValue)] \(s.title)"
        return s.bodyRedacted.isEmpty ? header : "\(header)\n\(s.bodyRedacted)"
    }

    var body: some View {
        let s = safeEntry
        let meta = kindMeta
        VStack(alignment: .leading, spacing: 8) {
            if isCollapsibleKind && !s.bodyRedacted.isEmpty {
                Button {
                    MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                        isExpanded.toggle()
                    }
                } label: {
                    headerBlock(entry: s, meta: meta, showChevron: true)
                        .frame(minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(isExpanded ? "收起脱敏详情" : "展开脱敏详情")
            } else {
                headerBlock(entry: s, meta: meta, showChevron: false)
            }

            if !s.bodyRedacted.isEmpty && (!isCollapsibleKind || isExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: s.bodyRedacted)
                        .font(entry.kind == .toolCall || entry.kind == .toolResult ? MobileType.monoFootnote : MobileType.footnote)
                        .foregroundStyle(entry.kind == .error ? MobilePalette.coral : MobilePalette.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    HStack(spacing: 8) {
                        if !s.adapterId.isEmpty {
                            Text(verbatim: s.adapterId)
                                .font(MobileType.monoMicro)
                                .foregroundStyle(MobilePalette.muted)
                        }
                        Spacer(minLength: 4)
                        Button {
                            onCopyRedacted(copyableText)
                        } label: {
                            Label("复制脱敏片段", systemImage: "doc.on.doc")
                                .font(MobileType.captionStrong)
                                .foregroundStyle(MobilePalette.accentText)
                                .padding(.horizontal, 10)
                                .frame(minHeight: MobileMetrics.minTapSize)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .motionAwareTransition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .serverCard(
            cornerRadius: 16,
            border: entry.kind == .error
                ? MobilePalette.coral.opacity(0.32)
                : (entry.kind == .approval ? MobilePalette.attentionBorder : nil)
        )
        .contextMenu {
            Button {
                onCopyRedacted(copyableText)
            } label: {
                Label("复制脱敏片段", systemImage: "doc.on.doc")
            }
        }
    }

    private func headerBlock(
        entry s: StructuredTranscriptEntry,
        meta: (icon: String, label: LocalizedStringKey, tint: Color),
        showChevron: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: meta.icon)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(meta.tint)
                    .accessibilityHidden(true)

                Text(meta.label)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(meta.tint)

                if let tool = s.toolName, !tool.isEmpty {
                    Text(verbatim: tool)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(MobilePalette.elevated, in: Capsule())
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text(verbatim: "#\(s.seq)")
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)

                if !timestampText.isEmpty {
                    Text(verbatim: timestampText)
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }

                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(MobileType.captionBold)
                        .foregroundStyle(MobilePalette.muted)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .motionAware(MobileMotion.springSnappy, value: isExpanded)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !s.title.isEmpty {
                    Text(verbatim: s.title)
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .multilineTextAlignment(.leading)
                        .lineLimit(isExpanded ? nil : 2)
                }
                Spacer(minLength: 4)
                if !s.status.isEmpty {
                    Text(verbatim: s.status)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(statusColor(s.status))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(statusColor(s.status).opacity(0.12), in: Capsule())
                }
            }
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "passed", "ok", "completed": return MobilePalette.pulse
        case "waiting", "warn", "paused": return MobilePalette.amber
        case "failed", "error", "denied": return MobilePalette.coral
        case "running": return MobilePalette.accentText
        default: return MobilePalette.secondary
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
