import SwiftUI
import SSHMonShared

struct AlertRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let event: MobileAlertEventItem
    let isRead: Bool
    var now: Date = Date()

    private var badgeStyle: (symbol: String, foreground: Color, background: Color) {
        if !event.isTriggered {
            return ("checkmark", MobilePalette.pulse, MobilePalette.pulse.opacity(0.14))
        }
        if event.metric == "offline" {
            return ("xmark", MobilePalette.coral, MobilePalette.coral.opacity(0.16))
        }
        return ("exclamationmark", MobilePalette.amber, MobilePalette.amber.opacity(0.16))
    }

    private var detailText: String {
        if !event.message.isEmpty {
            return event.message
        }
        if event.metric == "offline" {
            return event.isTriggered ? "节点已离线" : "节点已恢复在线"
        }
        if let value = event.value {
            if event.isTriggered, let threshold = event.threshold {
                return "\(event.metricTitle) \(Int(value.rounded()))%（阈值 \(Int(threshold.rounded()))%）"
            }
            return "\(event.metricTitle)已恢复 · \(Int(value.rounded()))%"
        }
        return event.isTriggered ? "\(event.metricTitle)触发告警" : "\(event.metricTitle)已恢复"
    }

    var body: some View {
        let style = badgeStyle
        HStack(spacing: 12) {
            Image(systemName: style.symbol)
                .font(.system(size: 13, weight: .heavy))
                .foregroundStyle(style.foreground)
                .frame(width: 30, height: 30)
                .background(style.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(event.hostName)
                    .font(MobileType.bodyStrong)
                    .foregroundStyle(MobilePalette.text)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.middle)

                Text(detailText)
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)

                if dynamicTypeSize.isAccessibilitySize {
                    Text(AlertTimeFormat.label(for: event.eventDate, now: now))
                        .font(MobileType.footnote)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(AlertTimeFormat.label(for: event.eventDate, now: now))
                        .font(MobileType.footnote)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                        .fixedSize()
                }

                Image(systemName: "chevron.right")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: MobileMetrics.minTapSize)
        .opacity(isRead ? 0.62 : 1.0)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(event.hostName)，\(detailText)，\(AlertTimeFormat.label(for: event.eventDate, now: now))\(isRead ? "，已读" : "")")
    }
}
