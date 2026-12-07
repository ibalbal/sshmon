import SwiftUI

/// Compact row & hard-delete protection overlay components backing `WorktreeManagerSheet`.
struct WorktreeRowView: View {
    let entry: WorktreeEntry
    let sleeping: Bool
    let onSleep: () -> Void
    let onWake: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.state.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(
                    sleeping ? SettingsPalette.tertiaryText : (entry.hasUncommittedChanges ? MonitorColor.copper : MonitorColor.mint)
                )
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text(entry.branch)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(sleeping ? MonitorColor.secondary : MonitorColor.text)
                            .fixedSize()
                        pill(
                            entry.isThisMac ? "This Mac" : "\(entry.nodeLabel) · \(entry.nodeTier.badgeLabel)",
                            tint: WorkbenchTierPalette.tint(for: entry.nodeTier)
                        )
                        if let agent = entry.agentKind {
                            pill(agent.shortName, tint: MonitorColor.secondary)
                        }
                        if entry.hasUncommittedChanges { pill("未提交改动", tint: MonitorColor.copper) }
                        if entry.unpushedCount > 0 { pill("↑\(entry.unpushedCount) 未推送", tint: MonitorColor.coral) }
                        if entry.isBlockedByArchiveHook { pill("archive 门控失败", tint: MonitorColor.coral) }
                        if !entry.apfsClonedDirs.isEmpty { pill("APFS 零拷贝", tint: MonitorColor.mint) }
                    }
                }
                Text(entry.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let summary = entry.resumeSummary, !summary.isEmpty {
                    Text("休眠摘要：\(summary)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if sleeping {
                    Button(action: onWake) {
                        Text("唤醒").foregroundStyle(SettingsPalette.onBlue)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.blue)
                    .controlSize(.small)
                } else {
                    Button("休眠", action: onSleep)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(entry.state == .creating)
                }
                Button("关闭", role: .destructive, action: onClose)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(
            sleeping ? SettingsPalette.subtleFill : SettingsPalette.card,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
        .opacity(sleeping ? 0.74 : 1.0)
    }

    private func pill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
            .fixedSize()
    }
}

/// Hard-protection confirmation modal that blocks silent deletion of dirty, unpushed,
/// or archive-hook-failed worktrees until `forceConfirmed` is explicitly ticked.
struct WorktreeDeleteProtectionOverlay: View {
    let entry: WorktreeEntry
    @Binding var forceConfirmed: Bool
    let isBusy: Bool
    let onCancel: () -> Void
    let onForceDelete: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.42).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(MonitorColor.coral)
                    Text("脏目录硬保护：拒绝静默删除")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                }
                Text("分支 \(entry.branch)（\(entry.path)）触发以下删除保护条件：")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(entry.deleteProtectionReasons, id: \.self) { reason in
                        Label(reason, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.coral)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MonitorColor.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                Toggle("我已确认以上风险，强制删除此 Worktree（不可撤销）", isOn: $forceConfirmed)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)

                HStack {
                    Spacer()
                    Button("取消", action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    Button(role: .destructive, action: onForceDelete) {
                        Text("强制删除")
                            .fontWeight(.semibold)
                            .foregroundStyle(forceConfirmed ? SettingsPalette.onCoral : MonitorColor.coral)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.coral)
                    .controlSize(.small)
                    .disabled(!forceConfirmed || isBusy)
                }
            }
            .padding(18)
            .frame(width: 440)
            .modifier(WorkbenchGlassSurface(cornerRadius: 12, tint: MonitorColor.coral.opacity(0.14)))
        }
    }
}
