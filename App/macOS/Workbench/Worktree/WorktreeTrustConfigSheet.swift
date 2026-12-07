import SwiftUI

/// First-open or modified `airtty.yaml` SHA-256 trust confirmation sheet.
/// Displays verbatim `hooks.setup` / `hooks.archive` commands, `autoApproval.allow` rules,
/// explicit red-highlighted warnings for risky wildcards, and rejects `preset: yolo`.
struct WorktreeTrustConfigSheet: View {
    let draft: AirttyConfigTrustDraft
    let onTrustAndSave: (AirttyConfigTrustDraft) -> Void
    let onOpenReadOnly: (AirttyConfigTrustDraft) -> Void

    private var hasCriticalFindings: Bool {
        draft.riskyFindings.contains { $0.severity == .critical }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            SettingsPalette.divider.frame(height: 0.75)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if draft.isPresetYolo {
                        yoloBlockedBanner
                    }
                    fingerprintCard
                    if !draft.riskyFindings.isEmpty {
                        riskyFindingsSection
                    }
                    hooksSection
                    autoApprovalSection
                }
                .padding(16)
            }
            SettingsPalette.divider.frame(height: 0.75)
            footer
        }
        .frame(minWidth: 540, idealWidth: 600, minHeight: 440, idealHeight: 500)
        .background(SettingsPalette.canvas)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: hasCriticalFindings ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(hasCriticalFindings ? MonitorColor.coral : MonitorColor.copper)
                .frame(width: 30, height: 30)
                .background(
                    (hasCriticalFindings ? MonitorColor.coral : MonitorColor.copper).opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(draft.hasConfigChanged ? "airtty.yaml 已变更，需重新信任" : "首次信任仓库配置 airtty.yaml")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(draft.repoPath)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(SettingsPalette.headerBar)
    }

    private var yoloBlockedBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MonitorColor.coral)
            VStack(alignment: .leading, spacing: 2) {
                Text("已拦截：不允许 preset: yolo")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.coral)
                Text("AirTTY 强制启用分级自动审批与 Tier C 高危红线。请将 autoApproval.preset 改为 strict 或 balanced，或以只读模式打开（禁用全部钩子）。")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.text)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MonitorColor.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(MonitorColor.coral.opacity(0.55), lineWidth: 1)
        }
    }

    private var fingerprintCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("SHA-256 配置指纹")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                if draft.hasConfigChanged {
                    badge("指纹已变化", tint: MonitorColor.copper)
                } else {
                    badge("首次校验", tint: MonitorColor.blue)
                }
            }
            Text(draft.configSHA256)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(MonitorColor.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            if let previous = draft.previousTrustedSHA256, draft.hasConfigChanged {
                Text("上次已信任：\(previous)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(11)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
    }

    private var riskyFindingsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.coral)
                Text("高风险配置警告（\(draft.riskyFindings.count)）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.coral)
            }
            ForEach(draft.riskyFindings) { finding in
                HStack(alignment: .top, spacing: 8) {
                    badge(finding.severity.badgeLabel, tint: MonitorColor.coral)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(finding.rule)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MonitorColor.coral)
                        Text(finding.reason)
                            .font(.system(size: 10.5))
                            .foregroundStyle(MonitorColor.text)
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(MonitorColor.coral.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(MonitorColor.coral.opacity(0.35), lineWidth: 0.75)
                }
            }
        }
    }

    private var hooksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("生命周期钩子原文")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                badge(
                    draft.gateRemovalOnArchiveHook ? "archive 失败阻断删除" : "archive 不阻断删除",
                    tint: draft.gateRemovalOnArchiveHook ? MonitorColor.mint : MonitorColor.secondary
                )
            }
            commandBlock(label: "hooks.setup", command: draft.setupCommand)
            commandBlock(label: "hooks.archive", command: draft.archiveCommand)
        }
        .padding(11)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
    }

    private func commandBlock(label: String, command: String?) -> some View {
        let trimmed = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
            Text(trimmed.isEmpty ? "（未配置）" : trimmed)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(trimmed.isEmpty ? SettingsPalette.tertiaryText : MonitorColor.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private var autoApprovalSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("autoApproval.allow 放行规则")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                badge(
                    "preset: \(draft.autoApprovalPreset)",
                    tint: draft.isPresetYolo ? MonitorColor.coral : MonitorColor.mint
                )
            }
            if draft.allowRules.isEmpty {
                Text("（未追加自定义放行规则，沿用内置安全默认策略）")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(draft.allowRules.enumerated()), id: \.offset) { _, rule in
                        let risky = draft.isRiskyRule(rule)
                        HStack(spacing: 6) {
                            Image(systemName: risky ? "exclamationmark.triangle.fill" : "checkmark.circle")
                                .font(.system(size: 10))
                                .foregroundStyle(risky ? MonitorColor.coral : MonitorColor.mint)
                            Text(rule)
                                .font(.system(size: 11, weight: risky ? .semibold : .regular, design: .monospaced))
                                .foregroundStyle(risky ? MonitorColor.coral : MonitorColor.text)
                                .textSelection(.enabled)
                            Spacer()
                            if risky {
                                badge("高危通配符", tint: MonitorColor.coral)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            risky ? MonitorColor.coral.opacity(0.11) : SettingsPalette.field,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                    }
                }
            }
        }
        .padding(11)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("内置 Tier C 红线不可被仓库配置降级。")
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.secondary)
            Spacer()
            Button("仅只读打开（禁用钩子）") {
                onOpenReadOnly(draft)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .keyboardShortcut(.cancelAction)

            if hasCriticalFindings {
                Button {
                    onTrustAndSave(draft)
                } label: {
                    Text("确认风险并信任")
                        .fontWeight(.semibold)
                        .foregroundStyle(MonitorColor.coral)
                }
                .buttonStyle(.bordered)
                .tint(MonitorColor.coral)
                .controlSize(.regular)
                .disabled(!draft.canTrustAndSave)
            } else {
                Button {
                    onTrustAndSave(draft)
                } label: {
                    Text("信任并保存")
                        .fontWeight(.semibold)
                        .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.regular)
                .disabled(!draft.canTrustAndSave)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(SettingsPalette.headerBar)
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.15), in: Capsule())
    }
}
