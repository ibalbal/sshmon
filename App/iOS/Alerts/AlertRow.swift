import SwiftUI
import SSHMonShared

struct AlertRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let event: MobileAlertEventItem
    let isRead: Bool
    var now: Date = Date()

    private var badgeStyle: (symbol: String, foreground: Color, background: Color) {
        if !event.isTriggered {
            return ("checkmark", MobilePalette.pulse, MobilePalette.pulse.opacity(0.12))
        }
        if event.metric == "offline" {
            return ("wifi.slash", MobilePalette.coral, MobilePalette.coral.opacity(0.14))
        }
        return ("exclamationmark.triangle", MobilePalette.amber, MobilePalette.amber.opacity(0.14))
    }

    private var detailText: String {
        if !event.message.isEmpty {
            return event.message
        }
        if event.metric == "offline" {
            return event.isTriggered ? "节点心跳中断" : "节点已恢复在线"
        }
        if let value = event.value {
            if event.isTriggered, let threshold = event.threshold {
                return "\(event.metricTitle) \(Int(value.rounded()))% · 阈值 \(Int(threshold.rounded()))%"
            }
            return "\(event.metricTitle)已恢复 · \(Int(value.rounded()))%"
        }
        return event.isTriggered ? "\(event.metricTitle)触发告警" : "\(event.metricTitle)已恢复"
    }

    var body: some View {
        let style = badgeStyle
        HStack(spacing: 12) {
            Image(systemName: style.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(style.foreground)
                .frame(width: 34, height: 34)
                .background(style.background, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !isRead && event.isTriggered {
                        Circle()
                            .fill(style.foreground)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }

                    Text(event.hostName)
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .truncationMode(.middle)

                    Spacer(minLength: 6)

                    if !dynamicTypeSize.isAccessibilitySize {
                        Text(AlertTimeFormat.label(for: event.eventDate, now: now))
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.muted)
                            .fixedSize()
                    }
                }

                Text(detailText)
                    .font(MobileType.monoCaption)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)

                if dynamicTypeSize.isAccessibilitySize {
                    Text(AlertTimeFormat.label(for: event.eventDate, now: now))
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MobilePalette.muted)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .frame(minHeight: MobileMetrics.minTapSize)
        .opacity(isRead ? 0.60 : 1.0)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(event.hostName)，\(detailText)，\(AlertTimeFormat.label(for: event.eventDate, now: now))\(isRead ? "，已读" : "")")
    }
}
