import SSHMonCore
import SwiftUI

struct AirTTYTrustedHostKeysView: View {
    let resolveService: @MainActor () throws -> any TrustService

    @State private var entries: [AirTTYTrustEntry] = []
    @State private var selection: AirTTYTrustEntry?
    @State private var failure: String?
    @State private var isUpdating = true

    var body: some View {
        Form {
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
            }
            if isUpdating {
                ProgressView()
                    .accessibilityLabel("正在更新指纹列表")
            } else if entries.isEmpty && failure == nil {
                ContentUnavailableView("暂无受信任主机指纹", systemImage: "key.viewfinder")
            }
            ForEach(entries) { entry in
                Section { trustRow(entry) }
            }
            Button("刷新指纹列表") {
                isUpdating = true
                Task { await load() }
            }
            .disabled(isUpdating)
        }
        .formStyle(.grouped)
        .navigationTitle("受信任主机指纹")
        .task { await load() }
        .alert(
            "删除此指纹？",
            isPresented: Binding(
                get: { selection != nil },
                set: { if !$0 { selection = nil } }
            ),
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
                Text("哈希主机名").font(.headline)
            } else {
                Text("\(entry.host) · \(entry.port)").font(.headline)
            }
            if let scope = entry.scope, !scope.isEmpty {
                Text(scope).foregroundStyle(.secondary)
            }
            Text(entry.algorithm).foregroundStyle(.secondary)
            Text(entry.fingerprintSHA256)
                .font(.body.monospaced())
                .textSelection(.enabled)
            Button("删除指纹", role: .destructive) { selection = entry }
                .disabled(entry.hashed || entry.source == .user || isUpdating)
            Group {
                if entry.hashed {
                    Text("哈希主机名条目为只读。")
                } else if entry.source == .user {
                    Text("此指纹来自 ~/.ssh/known_hosts，为只读。")
                }
            }
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() async {
        defer { isUpdating = false }
        do {
            entries = try await resolveService().list()
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }

    private func remove(_ id: String) {
        selection = nil
        isUpdating = true
        failure = nil
        Task {
            do {
                try await resolveService().remove(id: id)
                entries.removeAll { $0.id == id }
                await load()
            } catch {
                failure = error.localizedDescription
                isUpdating = false
            }
        }
    }
}
