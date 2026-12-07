import SwiftUI

/// Progressive inline approval strip rendered ONLY inside a terminal pane when
/// `pendingApproval != nil`. Automatically disappears once resolved or back at shell prompt.
/// Safety invariants:
/// - Tier C high-risk actions NEVER display `[本工作区放行]` (N8).
/// - Tier C NEVER uses primary-accent emphasis or `⌘↩` shortcut to prevent accidental Enter hits.
struct WorkbenchInlineApprovalBar: View {
    let approval: WorkbenchPendingApproval
    let onDecision: (WorkbenchApprovalDecision) -> Void

    private var isTierC: Bool { approval.riskTier == .tierC }

    private var accentColor: Color {
        switch approval.riskTier {
        case .tierA: return MonitorColor.mint
        case .tierB: return MonitorColor.copper
        case .tierC: return MonitorColor.coral
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let expired = approval.remainingSeconds(at: context.date) == 0
            HStack(spacing: 0) {
                Rectangle()
                    .fill(accentColor)
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: isTierC ? "exclamationmark.shield.fill" : "hand.raised.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(accentColor)

                        Text(approval.agentKind.displayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.text)

                        Text(approval.toolName)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 4))

                        riskBadge

                        Spacer(minLength: 8)

                        HStack(spacing: 3) {
                            Image(systemName: "clock")
                                .font(.system(size: 10))
                            Text(expired ? "已超时（默认拒绝）" : approval.formattedCountdown(at: context.date))
                                .monospacedDigit()
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(expired || isTierC ? MonitorColor.coral : MonitorColor.secondary)
                    }

                    HStack(spacing: 6) {
                        Text("$ \(approval.commandPreview)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(accentColor.opacity(0.28), lineWidth: 0.75)
                    }

                    if let targetPath = approval.targetPath, !targetPath.isEmpty {
                        Text(targetPath)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    actionRow(expired: expired)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            }
            .background(accentColor.opacity(0.08))
            .overlay(alignment: .bottom) {
                accentColor.opacity(0.32).frame(height: 1)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(approval.agentKind.displayName) 等待审批")
    }

    @ViewBuilder
    private func actionRow(expired: Bool) -> some View {
        HStack(spacing: 8) {
            if isTierC {
                // Non-primary explicit confirmation role for high-risk Tier C (HIG buttons.md › Role).
                Button {
                    onDecision(.allowOnce)
                } label: {
                    Label("确认允许本次", systemImage: "exclamationmark.shield")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.coral)
                }
                .buttonStyle(.bordered)
                .tint(MonitorColor.coral)
                .controlSize(.small)
                .disabled(expired)
            } else {
                Button {
                    onDecision(.allowOnce)
                } label: {
                    Text("允许本次 ⌘↩")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .keyboardShortcut(.return, modifiers: .command)
                .controlSize(.small)
                .disabled(expired)
            }

            if approval.allowsWorkspaceGrant {
                Button {
                    onDecision(.allowWorkspace)
                } label: {
                    Text("本工作区放行")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(expired)
            }

            Button(role: .destructive) {
                onDecision(.deny)
            } label: {
                Text("拒绝")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            Text(isTierC ? "高危操作仅支持手动单次确认" : "⌘↩ 快速允许本次")
                .font(.system(size: 10))
                .foregroundStyle(isTierC ? MonitorColor.coral : SettingsPalette.tertiaryText)
        }
    }

    private var riskBadge: some View {
        Text(approval.riskTier.badgeTitle)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(accentColor.opacity(0.16), in: Capsule())
    }
}
