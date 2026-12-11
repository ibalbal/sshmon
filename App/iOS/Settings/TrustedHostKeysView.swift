import SSHMonCore
import SwiftUI

struct TrustedHostKeysSubpage: View {
    @Environment(AuthStore.self) private var authStore
    @State private var selection: AirTTYTrustEntry?
    @State private var removalError: String?
    @State private var isRemoving = false

    var body: some View {
        List {
            if let error = removalError ?? authStore.trustedHostKeysError {
                Label(error, systemImage: "exclamationmark.triangle")
            }
            if authStore.trustedHostKeys.isEmpty && authStore.trustedHostKeysError == nil {
                ContentUnavailableView("暂无受信任主机指纹", systemImage: "key.viewfinder")
            }
            if isRemoving {
                ProgressView("正在删除指纹…")
            }
            ForEach(authStore.trustedHostKeys) { entry in
                trustRow(entry)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("受信任主机指纹")
        .navigationBarTitleDisplayMode(.inline)
        .task { await authStore.refreshTrustedHostKeys() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    removalError = nil
                    Task { await authStore.refreshTrustedHostKeys() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新指纹列表")
                .disabled(isRemoving)
            }
        }
        .confirmationDialog(
            "删除此指纹？",
            isPresented: Binding(
                get: { selection != nil },
                set: { if !$0 { selection = nil } }
            ),
            titleVisibility: .visible,
            presenting: selection
        ) { entry in
            Button("删除指纹", role: .destructive) { remove(entry.id) }
            Button("取消", role: .cancel) { selection = nil }
        } message: { _ in
            Text("此指纹将从 AirTTY 的信任列表移除。")
        }
    }

    private func trustRow(_ entry: AirTTYTrustEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if entry.hashed {
                Text("哈希主机名")
                    .font(MobileType.subheadlineStrong)
            } else {
                Text("\(entry.host) · \(entry.port)")
                    .font(MobileType.subheadlineStrong)
            }
            if let scope = entry.scope, !scope.isEmpty {
                Text(scope)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(entry.algorithm)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(entry.fingerprintSHA256)
                .font(MobileType.monoCaption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Button(role: .destructive) {
                selection = entry
            } label: {
                Text("删除指纹")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(entry.hashed || entry.source == .user || isRemoving)
            Group {
                if entry.hashed {
                    Text("哈希主机名条目为只读。")
                } else if entry.source == .user {
                    Text("此指纹来自 ~/.ssh/known_hosts，为只读。")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func remove(_ id: String) {
        selection = nil
        isRemoving = true
        removalError = nil
        Task {
            defer { isRemoving = false }
            do {
                try await authStore.removeTrustedHostKey(id: id)
            } catch {
                removalError = error.localizedDescription
            }
        }
    }
}
