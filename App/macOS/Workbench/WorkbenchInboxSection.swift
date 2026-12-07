import SwiftUI

/// Compact collapsible `Inbox` section at the top of `WorkbenchSidebarView`.
/// Automatically collapses to a single quiet row when `pendingApprovals` is empty.
/// Uses `coral` ONLY when a Tier C high-risk approval is present; otherwise `copper`.
struct WorkbenchInboxSection: View {
    let pendingApprovals: [WorkbenchPendingApproval]
    @Binding var inboxExpanded: Bool
    let onSelectApproval: (WorkbenchPendingApproval) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let count = pendingApprovals.count
        let hasTierC = pendingApprovals.contains { $0.riskTier == .tierC }
        let badgeTint: Color = count == 0 ? SettingsPalette.tertiaryText : (hasTierC ? MonitorColor.coral : MonitorColor.copper)
        let showItems = count > 0 && inboxExpanded

        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard count > 0 else { return }
                withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                    inboxExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: count > 0 ? "tray.full.fill" : "tray")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(count > 0 ? badgeTint : MonitorColor.secondary)

                    Text("待处理 Inbox")
                        .font(.system(size: 11.5, weight: count > 0 ? .semibold : .medium))
                        .foregroundStyle(count > 0 ? MonitorColor.text : MonitorColor.secondary)

                    Spacer(minLength: 4)

                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            count > 0 ? badgeTint.opacity(0.16) : SettingsPalette.subtleFill,
                            in: Capsule()
                        )

                    if count > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                            .rotationEffect(.degrees(showItems ? 90 : 0))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    count > 0 ? badgeTint.opacity(0.10) : SettingsPalette.subtleFill,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8, minHeight: 28))
            .help(count == 0 ? "暂无待处理审批" : "展开或折叠 \(count) 项待审批操作")
            .accessibilityValue(count == 0 ? "无待处理" : "\(count) 项待审批\(hasTierC ? "，含高危 Tier C" : "")")

            if showItems {
                ForEach(pendingApprovals) { item in
                    let itemTint = item.riskTier == .tierC ? MonitorColor.coral : MonitorColor.copper
                    Button {
                        onSelectApproval(item)
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(itemTint)
                                .frame(width: 6, height: 6)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(item.agentKind.shortName) · \(item.toolName)")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(MonitorColor.text)
                                    .lineLimit(1)
                                Text(item.commandPreview)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(MonitorColor.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Text(item.riskTier.rawValue)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(itemTint)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .modifier(WorkbenchSolidCard(cornerRadius: 7))
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 7, minHeight: 28))
                }
                .transition(WorkbenchMotion.slideTransition(edge: .top, reduceMotion: reduceMotion))
            }
        }
    }
}
