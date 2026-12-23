import SwiftUI
import SSHMonCore

/// Collaborative session share policy card enforcing N8:
/// - `readonly_spectate` disables raw PTY input and ALL approval tiers (A/B/C).
/// - `collab_approve` may opt-in to Tier A / Tier B only; raw PTY input stays disabled, and
///   Tier C (`allowApprovalTierC`) is visibly locked disabled (`不可开放 · N8`).
struct ShareCollabPolicyCardView: View {
    @Bindable var store: EcosystemPanelState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trimmedShareId: String {
        store.selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activePolicy: ShareCollabPolicy {
        store.activeCollabPolicyForSelectedShare
            ?? ShareCollabPolicy(shareId: trimmedShareId, mode: .readonlySpectate)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                shareSelectorCard
                modeSelectorCard
                tierPermissionsCard
            }
            .padding(16)
        }
    }

    private var shareSelectorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "目标共享会话 (Share ID)")
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)

            HStack(spacing: 8) {
                TextField("输入或选择共享 ID（如 share-demo-staging）", text: $store.selectedShareId)
                    .textFieldStyle(.plain).font(.system(size: 11.5, design: .monospaced))
                    .disabled(store.isSavingCollab)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75) }

                Button("读取策略") {
                    Task { @MainActor in await store.loadShareCollab(shareId: store.selectedShareId) }
                }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(store.isSavingCollab || trimmedShareId.isEmpty)
            }

            if !store.availableShareIds.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.availableShareIds, id: \.self) { sid in
                            let selected = store.selectedShareId == sid
                            Button {
                                Task { @MainActor in await store.loadShareCollab(shareId: sid) }
                            } label: {
                                Text(verbatim: sid)
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .medium, design: .monospaced))
                                    .foregroundStyle(selected ? MonitorColor.mint : MonitorColor.secondary)
                                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                                    .background(selected ? MonitorColor.mint.opacity(0.14) : SettingsPalette.subtleFill, in: Capsule())
                            }
                            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 24))
                            .disabled(store.isSavingCollab)
                        }
                    }
                }
            }
        }
        .padding(12)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }

    private var modeSelectorCard: some View {
        let mode = activePolicy.mode
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: "协作访问模式")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
                Spacer()
                EcosystemTagPill(text: "PTY 原始键盘输入：始终禁止", symbol: "keyboard.badge.ellipsis", tint: MonitorColor.secondary)
            }

            HStack(spacing: 10) {
                modeOptionCard(
                    title: "只读围观",
                    rawCode: "readonly_spectate",
                    symbol: "eye.fill",
                    tint: MonitorColor.blue,
                    description: "协作者仅可观看脱敏输出与时间线，禁止任何终端输入与审批放行。",
                    selected: mode == .readonlySpectate
                ) {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.setCollabMode(.readonlySpectate)
                    }
                }

                modeOptionCard(
                    title: "协作审批",
                    rawCode: "collab_approve",
                    symbol: "hand.raised.fill",
                    tint: MonitorColor.copper,
                    description: "允许协作者按需代审 Tier A / Tier B 请求；禁止 PTY 输入，Tier C 永久锁定。",
                    selected: mode == .collabApprove
                ) {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.setCollabMode(.collabApprove)
                    }
                }
            }
        }
        .padding(12)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }

    private func modeOptionCard(
        title: String,
        rawCode: String,
        symbol: String,
        tint: Color,
        description: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(selected ? tint : MonitorColor.secondary)
                    Text(verbatim: title).font(.system(size: 12, weight: .semibold)).foregroundStyle(MonitorColor.text)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12)).foregroundStyle(selected ? tint : SettingsPalette.tertiaryText)
                }
                Text(verbatim: rawCode).font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                Text(verbatim: description).font(.system(size: 10.5)).foregroundStyle(MonitorColor.secondary)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .padding(10).frame(maxWidth: .infinity, minHeight: 82, alignment: .topLeading)
            .background(selected ? tint.opacity(0.08) : SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? tint.opacity(0.55) : SettingsPalette.cardBorder, lineWidth: selected ? 1.1 : 0.7)
            }
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 10))
        .disabled(store.isSavingCollab || trimmedShareId.isEmpty)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var tierPermissionsCard: some View {
        let policy = activePolicy
        let isCollab = policy.mode == .collabApprove
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "审批分层授权（N8 硬护栏）")
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)

            tierToggleRow(
                title: "Tier A · 低危只读操作",
                subtitle: "如只读文件检查、状态查询与测试执行",
                tint: MonitorColor.mint,
                badge: isCollab ? "可选开放" : "只读模式已禁用",
                isOn: Binding(get: { policy.effectiveAllowsTierA }, set: { store.setCollabTierA($0) }),
                disabled: !isCollab || store.isSavingCollab
            )
            SettingsPalette.divider.frame(height: 0.5)

            tierToggleRow(
                title: "Tier B · 工作区变更操作",
                subtitle: "如源码编辑、依赖安装与本地 Git 变更",
                tint: MonitorColor.copper,
                badge: isCollab ? "可选开放" : "只读模式已禁用",
                isOn: Binding(get: { policy.effectiveAllowsTierB }, set: { store.setCollabTierB($0) }),
                disabled: !isCollab || store.isSavingCollab
            )
            SettingsPalette.divider.frame(height: 0.5)

            tierToggleRow(
                title: "Tier C · 高危 / 不可逆操作",
                subtitle: "如 git push、sudo、生产发布、密钥访问 — 必须由拥有者本机 Ed25519 设备审批",
                tint: MonitorColor.coral,
                badge: "不可开放 · N8",
                isOn: .constant(false),
                disabled: true,
                lockedIcon: "lock.fill"
            )

            HStack {
                if policy.updatedAtUnixMs > 0 {
                    Text(verbatim: "上次更新：\(EcosystemPalette.relativeTime(fromUnixMs: policy.updatedAtUnixMs, nowMs: store.data.nowMs()))")
                        .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(SettingsPalette.tertiaryText)
                }
                Spacer()
                Button {
                    Task { @MainActor in _ = await store.saveCollabPolicy() }
                } label: {
                    HStack(spacing: 5) {
                        if store.isSavingCollab { ProgressView().controlSize(.mini) }
                        Text(verbatim: "保存协作策略").font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent).tint(MonitorColor.mint).controlSize(.regular)
                .disabled(store.isSavingCollab || store.selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(12)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }

    private func tierToggleRow(
        title: String,
        subtitle: String,
        tint: Color,
        badge: String,
        isOn: Binding<Bool>,
        disabled: Bool,
        lockedIcon: String? = nil
    ) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: isOn)
                .labelsHidden().toggleStyle(.checkbox).disabled(disabled)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: title).font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(disabled ? MonitorColor.secondary : MonitorColor.text)
                    EcosystemTagPill(text: badge, symbol: lockedIcon, tint: disabled && lockedIcon == nil ? SettingsPalette.tertiaryText : tint)
                }
                Text(verbatim: subtitle).font(.system(size: 10.5)).foregroundStyle(SettingsPalette.tertiaryText)
            }
            Spacer()
        }
        .opacity(disabled && lockedIcon == nil ? 0.72 : 1.0)
    }
}
