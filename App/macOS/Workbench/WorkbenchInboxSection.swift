import SwiftUI

/// Compact collapsible `Inbox` section at the top of `WorkbenchSidebarView`.
/// Automatically collapses to a single quiet row when `pendingApprovals` is empty.
struct WorkbenchInboxSection: View {
    let pendingApprovals: [WorkbenchPendingApproval]
    @Binding var inboxExpanded: Bool
    let onSelectApproval: (WorkbenchPendingApproval) -> Void

    var body: some View {
        let count = pendingApprovals.count
        let showItems = count > 0 && inboxExpanded

        VStack(alignment: .leading, spacing: 4) {
            Button {
                if count > 0 { inboxExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: count > 0 ? "tray.full.fill" : "tray")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(count > 0 ? MonitorColor.copper : MonitorColor.secondary)

                    Text("待处理 Inbox")
                        .font(.system(size: 11.5, weight: count > 0 ? .semibold : .medium))
                        .foregroundStyle(count > 0 ? MonitorColor.text : MonitorColor.secondary)

                    Spacer(minLength: 4)

                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(count > 0 ? MonitorColor.coral : SettingsPalette.tertiaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            count > 0 ? MonitorColor.coral.opacity(0.16) : SettingsPalette.subtleFill,
                            in: Capsule()
                        )

                    if count > 0 {
                        Image(systemName: showItems ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    count > 0 ? MonitorColor.copper.opacity(0.10) : SettingsPalette.subtleFill,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .help(count == 0 ? "暂无待处理审批" : "展开或折叠 \(count) 项待审批操作")

            if showItems {
                ForEach(pendingApprovals) { item in
                    Button {
                        onSelectApproval(item)
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(item.riskTier == .tierC ? MonitorColor.coral : MonitorColor.copper)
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
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(item.riskTier == .tierC ? MonitorColor.coral : MonitorColor.copper)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
