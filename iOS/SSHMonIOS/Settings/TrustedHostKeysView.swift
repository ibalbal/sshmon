import SwiftUI

struct TrustedHostKeysSubpage: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var pendingResetItem: MobileTrustedHostKey?

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    if model.trustedHostKeys.isEmpty {
                        MobileGlassCard(cornerRadius: 20, padding: 24) {
                            VStack(spacing: 10) {
                                Image(systemName: "key.viewfinder")
                                    .font(MobileType.tileMetric)
                                    .foregroundStyle(MobilePalette.secondary)
                                Text("暂无已信任主机指纹")
                                    .font(MobileType.headline)
                                    .foregroundStyle(MobilePalette.text)
                                Text("首次建立 SSH 连接并确认指纹后将记录在此；重装远端系统后可在此重置。")
                                    .font(MobileType.footnote)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        ForEach(model.trustedHostKeys) { item in
                            MobileGlassCard(cornerRadius: 17, padding: 13) {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(item.target) · \(item.keyType)")
                                            .font(MobileType.subheadlineStrong)
                                            .foregroundStyle(MobilePalette.text)
                                        Text(item.fingerprint)
                                            .font(MobileType.monoCaption)
                                            .foregroundStyle(MobilePalette.pulse)
                                            .lineLimit(1)
                                            .textSelection(.enabled)
                                    }
                                    Spacer()
                                    Button("重置", role: .destructive) {
                                        pendingResetItem = item
                                    }
                                    .font(MobileType.captionStrong)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 40)
                                    .background(MobilePalette.coral.opacity(0.14), in: Capsule())
                                    .foregroundStyle(MobilePalette.coral)
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("已信任主机指纹")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.refreshTrustedHostKeys() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .confirmationDialog(
            "确认重置此主机指纹？",
            isPresented: Binding(
                get: { pendingResetItem != nil },
                set: { if !$0 { pendingResetItem = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingResetItem
        ) { item in
            Button("清除「\(item.target)」历史指纹", role: .destructive) {
                Task { await model.resetTrustedHostKey(item.scopeKey) }
                pendingResetItem = nil
            }
            Button("取消", role: .cancel) { pendingResetItem = nil }
        }
    }
}
