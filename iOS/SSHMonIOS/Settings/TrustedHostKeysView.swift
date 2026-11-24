import SwiftUI

struct TrustedHostKeysSubpage: View {
    @Environment(AuthStore.self) private var authStore
    @State private var pendingResetItem: MobileTrustedHostKey?

    var body: some View {
        Group {
            if authStore.trustedHostKeys.isEmpty {
                ContentUnavailableView {
                    Label("暂无受信任主机指纹", systemImage: "key.viewfinder")
                } description: {
                    Text("首次建立 SSH 连接并确认指纹后将记录在此；重装远端系统后可在此重置。")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            } else {
                List {
                    Section {
                        ForEach(authStore.trustedHostKeys) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(item.target) · \(item.keyType)")
                                    .font(MobileType.subheadlineStrong)
                                    .foregroundStyle(MobilePalette.text)
                                Text(item.fingerprint)
                                    .font(MobileType.monoCaption)
                                    .foregroundStyle(MobilePalette.pulse)
                                    .lineLimit(2)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 4)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("重置", role: .destructive) {
                                    pendingResetItem = item
                                }
                            }
                        }
                    } footer: {
                        Text("左滑可重置单台主机的历史指纹。")
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            }
        }
        .navigationTitle("受信任主机指纹")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await authStore.refreshTrustedHostKeys() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新指纹列表")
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
                Task { await authStore.resetTrustedHostKey(item.scopeKey) }
                pendingResetItem = nil
            }
            Button("取消", role: .cancel) { pendingResetItem = nil }
        }
    }
}
