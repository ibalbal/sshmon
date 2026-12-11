import SSHMonCore
import SwiftUI

struct TrustedHostKeysSubpage: View {
    private enum ResetSelection {
        case server(ServerDefinition)
        case jump(SSHJumpChannel)

        var name: String {
            switch self {
            case .server(let server): server.displayName
            case .jump(let jump): jump.displayName
            }
        }
    }

    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @State private var pendingReset: ResetSelection?
    @State private var resetStatus: String?
    @State private var resetError: String?
    @State private var isResetting = false

    private var sshServers: [ServerDefinition] { fleetStore.localServers.filter { !$0.isPeerSelfHost } }

    var body: some View {
        List {
            Section {
                if let error = authStore.trustedHostKeysError {
                    Label(error, systemImage: "exclamationmark.triangle")
                }
                if authStore.trustedHostKeys.isEmpty && authStore.trustedHostKeysError == nil {
                    ContentUnavailableView("暂无受信任主机指纹", systemImage: "key.viewfinder")
                }
                ForEach(Array(authStore.trustedHostKeys.enumerated()), id: \.offset) { _, entry in
                    trustRow(entry)
                }
            } header: {
                Text("已保存的指纹")
            }

            if !sshServers.isEmpty || !fleetStore.jumpChannels.isEmpty {
                Section {
                    Menu("选择主机或跳板") {
                        ForEach(sshServers) { server in
                            Button(server.displayName) { pendingReset = .server(server) }
                        }
                        if !sshServers.isEmpty && !fleetStore.jumpChannels.isEmpty { Divider() }
                        ForEach(fleetStore.jumpChannels) { jump in
                            Button(jump.displayName) { pendingReset = .jump(jump) }
                        }
                    }
                    .disabled(isResetting)

                    if isResetting {
                        ProgressView("正在重置指纹…")
                    } else if let resetStatus {
                        Label(resetStatus, systemImage: "checkmark.circle")
                    }
                    if let resetError {
                        Label(resetError, systemImage: "exclamationmark.triangle")
                    }
                } header: {
                    Text("重置主机指纹")
                } footer: {
                    Text("通过保存的主机或跳板配置重置对应的指纹。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("受信任主机指纹")
        .navigationBarTitleDisplayMode(.inline)
        .task { await authStore.refreshTrustedHostKeys() }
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
                get: { pendingReset != nil },
                set: { if !$0 { pendingReset = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingReset
        ) { selection in
            Button("清除「\(selection.name)」历史指纹", role: .destructive) {
                pendingReset = nil
                reset(selection)
            }
            Button("取消", role: .cancel) { pendingReset = nil }
        }
    }

    private func trustRow(_ entry: AirTTYTrustEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(entry.host) · \(entry.port) · \(entry.algorithm)")
                .font(MobileType.subheadlineStrong)
            if let scope = entry.scope, !scope.isEmpty {
                Text(scope)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(entry.fingerprintSHA256)
                .font(MobileType.monoCaption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
    }

    private func reset(_ selection: ResetSelection) {
        isResetting = true
        resetStatus = nil
        resetError = nil
        Task {
            defer { isResetting = false }
            do {
                let target: AirTTYTarget
                switch selection {
                case .server(let server):
                    target = try fleetStore.connectionTarget(
                        for: server, credentials: AirTTYConnectionCredentials(), includeJumpCredentials: false
                    )
                case .jump(let jump):
                    target = try fleetStore.connectionTarget(
                        for: jump, credentials: AirTTYConnectionCredentials(), includeJumpCredentials: false
                    )
                }
                try await authStore.resetHostTrust(target: target)
                resetStatus = String(localized: "已重置「\(selection.name)」的主机指纹。")
            } catch {
                resetError = error.localizedDescription
            }
        }
    }
}
