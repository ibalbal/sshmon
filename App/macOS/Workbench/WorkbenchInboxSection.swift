import SwiftUI

/// Calm collapsible pending-approval Inbox shown at the top of `WorkbenchSidebarView`
/// **strictly** when `pendingApprovals` is non-empty (completely hidden at `0`).
struct WorkbenchInboxSection: View {
    let pendingApprovals: [WorkbenchPendingApproval]
    @Binding var inboxExpanded: Bool
    let onSelectApproval: (WorkbenchPendingApproval) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !pendingApprovals.isEmpty {
            let count = pendingApprovals.count
            let hasTierC = pendingApprovals.contains { $0.riskTier == .tierC }
            let badgeTint: Color = hasTierC ? MonitorColor.coral : MonitorColor.copper

            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        inboxExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: hasTierC ? "exclamationmark.shield.fill" : "hand.raised.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(badgeTint)

                        Text("待审批")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.text)

                        Spacer(minLength: 4)

                        Text("\(count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(badgeTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(badgeTint.opacity(0.16), in: Capsule())

                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                            .rotationEffect(.degrees(inboxExpanded ? 90 : 0))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        badgeTint.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 7, minHeight: 28))
                .help("展开或折叠 \(count) 项待审批操作")
                .accessibilityValue("\(count) 项待审批\(hasTierC ? "，含高危 Tier C" : "")")

                if inboxExpanded {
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
                                    Text(verbatim: "\(item.agentKind.shortName) · \(item.toolName)")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(MonitorColor.text)
                                        .lineLimit(1)
                                    Text(verbatim: item.commandPreview)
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
                }
            }
        }
    }
}
