import SwiftUI

struct HostKeyVerificationModal: View {
    let prompt: MobilePromptEvent
    let onDecision: (Bool) -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: prompt.check.changed ? MobilePalette.coral : MobilePalette.amber)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 12) {
                            Image(systemName: prompt.check.changed ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                                .font(MobileType.tileMetric)
                                .foregroundStyle(prompt.check.changed ? MobilePalette.coral : MobilePalette.amber)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(prompt.check.changed ? "主机密钥已变更" : "确认首次主机密钥指纹")
                                    .font(MobileType.headline)
                                    .foregroundStyle(MobilePalette.text)
                                Text(prompt.check.isJumpHost ? "跳板机 · \(prompt.check.target)" : "目标主机 · \(prompt.check.target)")
                                    .font(MobileType.monoCaption)
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        }

                        if prompt.check.changed {
                            Text("远端返回的公钥指纹与历史信任记录不一致。若服务器未重装或更换密钥，可能存在中间人拦截风险。")
                                .font(MobileType.footnoteMedium)
                                .foregroundStyle(MobilePalette.coral)
                                .padding(12)
                                .background(MobilePalette.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        MobileGlassCard(cornerRadius: 14, padding: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("公钥算法 · \(prompt.check.keyType)")
                                    .font(MobileType.captionStrong)
                                    .foregroundStyle(MobilePalette.secondary)
                                Text(prompt.check.fingerprint)
                                    .font(MobileType.monoFootnoteStrong)
                                    .foregroundStyle(MobilePalette.pulse)
                                    .textSelection(.enabled)

                                if let prev = prompt.check.previousFingerprint, !prev.isEmpty {
                                    Divider().overlay(MobilePalette.line).padding(.vertical, 4)
                                    Text("历史记录指纹")
                                        .font(MobileType.captionStrong)
                                        .foregroundStyle(MobilePalette.secondary)
                                    Text(prev)
                                        .font(MobileType.monoCaption)
                                        .foregroundStyle(MobilePalette.amber)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        HStack(spacing: 12) {
                            Button(role: .cancel) {
                                onDecision(false)
                            } label: {
                                Text("拒绝断开")
                                    .font(MobileType.subheadlineStrong)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .padding(.vertical, 6)
                                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(.plain)

                            Button {
                                onDecision(true)
                            } label: {
                                Text(prompt.check.changed ? "更新信任并继续" : "信任并连接")
                                    .font(MobileType.subheadlineStrong)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .padding(.vertical, 6)
                                    .background(
                                        prompt.check.changed ? MobilePalette.coral : MobilePalette.ctaFill,
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .foregroundStyle(prompt.check.changed ? SwiftUI.Color.white : MobilePalette.ctaForeground)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle("SSH 身份核验")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
        }
        .presentationDetents([.medium, .large])
    }
}
