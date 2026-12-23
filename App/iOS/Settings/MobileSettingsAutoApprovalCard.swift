import SwiftUI

/// Displays and configures the tiered auto-approval preset (`strict | balanced`, never `yolo`)
/// plus the device's Ed25519 approval signing identity fingerprint (Master Plan N8).
struct MobileSettingsAutoApprovalCard: View {
    @Environment(AuthStore.self) private var authStore: AuthStore?
    @Environment(CockpitInboxStore.self) private var cockpitStore

    private var signingFingerprint: String {
        let isLoggedIn = authStore?.authBundle != nil
        return ApprovalDecisionSigner.currentDeviceKeyFingerprint(allowDemoFallback: !isLoggedIn, stateDirectory: cockpitStore.dataRoot.mobileMeshDirectory)
            ?? (isLoggedIn ? "未检测到节点身份（请唤醒组网）" : "未生成（首次演示审批自动创建）")
    }

    var body: some View {
        @Bindable var bindableCockpit = cockpitStore

        VStack(alignment: .leading, spacing: 7) {
            Text("分级自动审批策略")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 6)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    MobileSettingsMonochromeWell(systemName: "checkmark.shield")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动审批预设")
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.text)
                        Text("禁止默认 yolo · Tier C 高危强制解锁签名")
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(cockpitStore.autoApprovalPreset.rawValue)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.accentText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(MobilePalette.accentSoft, in: Capsule())
                }

                Picker("自动审批预设", selection: $bindableCockpit.autoApprovalPreset) {
                    ForEach(CockpitAutoApprovalPreset.allCases) { preset in
                        Text(preset.displayTitle).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                Text(cockpitStore.autoApprovalPreset.summaryText)
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)

                Divider().overlay(MobilePalette.line)

                HStack(spacing: 8) {
                    Text("Ed25519 审批密钥")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer(minLength: 6)
                    Text(signingFingerprint)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(14)
            .serverCard()
        }
    }
}
