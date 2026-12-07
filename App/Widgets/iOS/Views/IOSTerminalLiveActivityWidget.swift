#if canImport(ActivityKit)
import ActivityKit
import SSHMonShared
import SwiftUI
import WidgetKit

struct IOSTerminalLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MobileTerminalLiveActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: context.state.isWaitingApproval ? "exclamationmark.bubble.fill" : "terminal.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(context.state.isWaitingApproval ? .orange : .green)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(context.state.primaryHostTitle)
                            .font(.system(size: 14, weight: .bold))
                            .lineLimit(1)
                        if !context.state.linkBadge.isEmpty {
                            Text(context.state.linkBadge)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.10), in: Capsule())
                        }
                    }
                    Text(context.state.statusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text("\(context.state.activeSessionCount) 会话")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .widgetURL(URL(string: "\(BrandConstants.urlSchemePrefix)terminal"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.state.primaryHostTitle, systemImage: "terminal.fill")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.linkBadge.isEmpty ? "\(context.state.activeSessionCount) 终端" : context.state.linkBadge)
                        .font(.caption2.monospaced())
                        .foregroundStyle(context.state.isWaitingApproval ? .orange : .green)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Circle()
                            .fill(context.state.isWaitingApproval ? Color.orange : Color.green)
                            .frame(width: 7, height: 7)
                        Text(context.state.statusText)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.isWaitingApproval ? "exclamationmark.bubble.fill" : "terminal.fill")
                    .foregroundStyle(context.state.isWaitingApproval ? .orange : .green)
            } compactTrailing: {
                Text(context.state.isWaitingApproval ? "待拍板" : "\(context.state.activeSessionCount)")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(context.state.isWaitingApproval ? .orange : .green)
            } minimal: {
                Image(systemName: "terminal.fill")
                    .foregroundStyle(context.state.isWaitingApproval ? .orange : .green)
            }
            .widgetURL(URL(string: "\(BrandConstants.urlSchemePrefix)terminal"))
        }
    }
}
#endif
