import SSHMonCore
import SwiftUI

/// Owner collaborative share policy toggle sheet (`readonly_spectate` vs `collab_approve`).
/// Enforces invariant N8 visually and logically: Tier C is permanently locked disabled (`不可开放 · N8`),
/// and raw PTY input is never delegated to shared sessions.
struct MobileShareCollabSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(MobileEcosystemStore.self) private var ecosystemStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    let target: ShareCollabSheetTarget

    @State private var selectedMode: ShareCollabMode = .readonlySpectate
    @State private var allowTierA = false
    @State private var allowTierB = false
    @State private var modeHaptic = 0
    @State private var saveSuccessHaptic = 0
    @State private var saveErrorHaptic = 0

    private var isRevoked: Bool { ecosystemStore.revokedShareIDs.contains(target.shareId) }
    private var canEdit: Bool { target.isOwner && !isRevoked && !ecosystemStore.isUpdatingShareCollab }

    private var currentPolicy: ShareCollabPolicy {
        ecosystemStore.sharePoliciesByID[target.shareId]
            ?? ShareCollabPolicy(shareId: target.shareId, mode: .readonlySpectate)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    summaryHeaderCard
                    if isRevoked {
                        MobileEcosystemNoticeBanner(
                            icon: "xmark.shield.fill", tint: MobilePalette.coral,
                            title: "共享已撤销或过期（HTTP 410）",
                            detail: String(localized: "已按默认关闭策略锁定终端输入与所有审批操作，无法继续修改。")
                        )
                    }
                    if !ecosystemStore.lastError.isEmpty {
                        MobileEcosystemNoticeBanner(
                            icon: "exclamationmark.circle.fill", tint: MobilePalette.coral,
                            title: "操作失败", detail: ecosystemStore.lastError
                        )
                    }
                    modeSelectionSection
                    tierPermissionsSection
                    securityInvariantCard
                }
                .padding(.horizontal, MobileMetrics.horizontalPadding)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if target.isOwner {
                    saveActionBar
                        .padding(.horizontal, MobileMetrics.horizontalPadding)
                        .padding(.vertical, 8)
                }
            }
            .navigationTitle("共享协作策略")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭", role: .cancel) { dismiss() } }
            }
            .sensoryFeedback(.selection, trigger: modeHaptic)
            .sensoryFeedback(.success, trigger: saveSuccessHaptic)
            .sensoryFeedback(.error, trigger: saveErrorHaptic)
            .onAppear { syncDraftFromStore() }
            .task(id: target.shareId) {
                ecosystemStore.lastError = ""
                syncDraftFromStore()
                let refreshed = await ecosystemStore.refreshShareCollab(
                    shareId: target.shareId, authBundle: authStore.authBundle, apiClient: model.apiClient
                )
                model.syncSharePolicyToTerminalSessions(shareId: target.shareId)
                if refreshed { syncDraftFromStore() }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var summaryHeaderCard: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: target.title).font(MobileType.subheadlineStrong).foregroundStyle(MobilePalette.text).lineLimit(1)
                Text(verbatim: target.shareId).font(MobileType.monoMicro).foregroundStyle(MobilePalette.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            MobileShareCollabPill(mode: selectedMode, isRevoked: isRevoked)
        }
        .padding(14)
        .serverCard(cornerRadius: 18)
    }

    private var modeSelectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("访问模式").font(MobileType.captionStrong).foregroundStyle(MobilePalette.secondary).padding(.leading, 4)
            VStack(spacing: 0) {
                modeRow(
                    mode: .readonlySpectate, icon: "eye.fill", title: "只读围观",
                    code: "readonly_spectate", subtitle: "仅可观看终端输出与只读记录；禁止终端输入与所有审批。"
                )
                Divider().overlay(MobilePalette.line).padding(.leading, 46)
                modeRow(
                    mode: .collabApprove, icon: "checkmark.shield.fill", title: "协作审批",
                    code: "collab_approve", subtitle: "允许协作者按需代批 Tier A / B；禁止原始终端输入与 Tier C。"
                )
            }
            .serverCard(cornerRadius: 16)
        }
    }

    private func modeRow(
        mode: ShareCollabMode, icon: String, title: LocalizedStringKey, code: String, subtitle: LocalizedStringKey
    ) -> some View {
        let isSelected = selectedMode == mode
        return Button {
            guard canEdit, selectedMode != mode else { return }
            MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                selectedMode = mode
                if mode == .readonlySpectate { allowTierA = false; allowTierB = false }
            }
            modeHaptic += 1
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(isSelected ? MobilePalette.accentText : MobilePalette.secondary)
                    .frame(width: 24, height: 24).padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title).font(MobileType.subheadlineStrong).foregroundStyle(MobilePalette.text)
                        Text(verbatim: code).font(MobileType.monoMicro).foregroundStyle(MobilePalette.muted)
                    }
                    Text(subtitle).font(MobileType.caption).foregroundStyle(MobilePalette.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(MobileType.headline)
                    .foregroundStyle(isSelected ? MobilePalette.accentText : MobilePalette.muted)
                    .padding(.top, 2)
            }
            .padding(14).frame(minHeight: MobileMetrics.minTapSize).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canEdit)
        .opacity(canEdit || isSelected ? 1.0 : 0.55)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var tierPermissionsSection: some View {
        let enabled = canEdit && selectedMode == .collabApprove
        return VStack(alignment: .leading, spacing: 8) {
            Text("审批分级委托").font(MobileType.captionStrong).foregroundStyle(MobilePalette.secondary).padding(.leading, 4)
            VStack(spacing: 0) {
                tierToggle(
                    isOn: $allowTierA, title: "Tier A · 常规安全操作",
                    subtitle: "只读查询、格式化与单测类确认", tint: MobilePalette.accent, enabled: enabled
                )
                Divider().overlay(MobilePalette.line).padding(.leading, 14)
                tierToggle(
                    isOn: $allowTierB, title: "Tier B · 中风险变更确认",
                    subtitle: "依赖变更、配置调整与常规服务重载", tint: MobilePalette.amber, enabled: enabled
                )
                Divider().overlay(MobilePalette.line).padding(.leading, 14)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield.fill").font(MobileType.captionStrong).foregroundStyle(MobilePalette.coral)
                            Text("Tier C · 高危操作").font(MobileType.subheadlineStrong).foregroundStyle(MobilePalette.text)
                            Text("不可开放 · N8")
                                .font(MobileType.monoMicro).foregroundStyle(MobilePalette.coral)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(MobilePalette.coral.opacity(0.12), in: Capsule())
                        }
                        Text("高危操作始终仅限所有者使用本机 Ed25519 密钥审批。")
                            .font(MobileType.caption).foregroundStyle(MobilePalette.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle(isOn: .constant(false)) { EmptyView() }
                        .labelsHidden().disabled(true)
                        .accessibilityLabel("Tier C 高危审批")
                        .accessibilityValue("永久关闭，不可开放")
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(minHeight: MobileMetrics.minTapSize).opacity(0.78)
            }
            .serverCard(cornerRadius: 16)
        }
    }

    private func tierToggle(
        isOn: Binding<Bool>, title: LocalizedStringKey, subtitle: LocalizedStringKey, tint: Color, enabled: Bool
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(MobileType.subheadlineStrong).foregroundStyle(MobilePalette.text)
                Text(subtitle).font(MobileType.caption).foregroundStyle(MobilePalette.secondary)
            }
        }
        .tint(tint).disabled(!enabled)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(minHeight: MobileMetrics.minTapSize)
    }

    private var securityInvariantCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "keyboard.badge.eye").font(MobileType.footnoteStrong).foregroundStyle(MobilePalette.secondary).padding(.top, 1)
            Text(
                target.isOwner
                    ? "共享会话始终禁止远端原始终端输入（PTY 写入硬锁）；策略变更会记入团队 SHA-256 审计链。"
                    : "仅共享所有者可修改协作策略；当前会话已启用客户端与服务端双重默认关闭锁定。"
            )
            .font(MobileType.caption).foregroundStyle(MobilePalette.secondary)
        }
        .padding(12)
        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var saveActionBar: some View {
        Button {
            Task {
                let ok = await ecosystemStore.updateShareCollabPolicy(
                    shareId: target.shareId, mode: selectedMode,
                    allowTierA: allowTierA, allowTierB: allowTierB, allowTierC: false,
                    authBundle: authStore.authBundle, apiClient: model.apiClient
                )
                model.syncSharePolicyToTerminalSessions(shareId: target.shareId)
                if ok {
                    saveSuccessHaptic += 1
                    dismiss()
                } else {
                    saveErrorHaptic += 1
                }
            }
        } label: {
            HStack(spacing: 8) {
                if ecosystemStore.isUpdatingShareCollab { ProgressView().tint(MobilePalette.ctaForeground) }
                Text("保存协作策略").font(MobileType.subheadlineStrong)
            }
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
            .background(MobilePalette.ctaFill, in: Capsule())
            .foregroundStyle(MobilePalette.ctaForeground)
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!canEdit).opacity(canEdit ? 1.0 : 0.45)
        .padding(6)
        .liquidGlassChrome(in: Capsule(), interactive: false)
    }

    private func syncDraftFromStore() {
        let policy = currentPolicy
        selectedMode = policy.mode
        allowTierA = policy.effectiveAllowsTierA
        allowTierB = policy.effectiveAllowsTierB
    }
}
