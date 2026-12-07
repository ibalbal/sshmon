import SwiftUI

/// Toolbar / settings control that triggers a non-blocking cross-device snippet sync for the signed-in account.
struct MobileSnippetSyncButton: View {
    @Environment(MobileAppModel.self) private var model: MobileAppModel?
    var service: MobileSnippetSyncService = .shared
    @State private var confirmsLocalImport = false

    private var isSignedIn: Bool { model?.authStore.authBundle != nil }

    var body: some View {
        Menu {
            Button {
                triggerSync()
            } label: {
                Label("立即同步指令片段", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!isSignedIn || service.isSyncing)
            Button("导入本机片段到当前账户") { confirmsLocalImport = true }
                .disabled(!isSignedIn || service.isSyncing)
            Section {
                Text(statusText)
            }
        } label: {
            if service.isSyncing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: service.lastErrorMessage == nil ? "arrow.triangle.2.circlepath.icloud" : "exclamationmark.icloud")
            }
        }
        .accessibilityLabel(Text("跨设备同步指令片段"))
        .confirmationDialog("导入本机片段到当前账户", isPresented: $confirmsLocalImport, titleVisibility: .visible) {
            Button("导入") { service.importLocalSnippets(authBundle: model?.authStore.authBundle) }
            Button("取消", role: .cancel) { }
        } message: {
            Text("这些片段会随同步上传到当前账户。请确认内容属于此账户。")
        }
    }

    private var statusText: String {
        MobileSnippetSyncButton.statusText(service: service, isSignedIn: isSignedIn)
    }

    static func statusText(service: MobileSnippetSyncService, isSignedIn: Bool) -> String {
        if !isSignedIn { return String(localized: "登录账号后可跨设备同步") }
        if let error = service.lastErrorMessage { return error }
        if let summary = service.lastSummary, let at = service.lastSyncedAt {
            let time = at.formatted(date: .omitted, time: .shortened)
            return String(localized: "已同步 \(summary.localCount) 条 · \(time)")
        }
        return String(localized: "尚未同步")
    }

    func triggerSync() {
        Self.triggerSync(service: service, model: model)
    }

    static func triggerSync(service: MobileSnippetSyncService, model: MobileAppModel?) {
        guard let model, let bundle = model.authStore.authBundle else { return }
        let apiClient = model.apiClient
        Task { await service.syncNow(authBundle: bundle, apiClient: apiClient) }
    }
}

/// Settings card mirroring the snippet sheet sync control (status line + `立即同步`).
struct MobileSettingsSnippetSyncCard: View {
    @Environment(MobileAppModel.self) private var model: MobileAppModel?
    var service: MobileSnippetSyncService = .shared

    private var isSignedIn: Bool { model?.authStore.authBundle != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("跨设备指令同步")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 6)
            HStack(spacing: 12) {
                MobileSettingsMonochromeWell(systemName: "arrow.triangle.2.circlepath.icloud")
                VStack(alignment: .leading, spacing: 2) {
                    Text("快捷指令与 Runbooks")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                    Text(verbatim: MobileSnippetSyncButton.statusText(service: service, isSignedIn: isSignedIn))
                        .font(MobileType.caption)
                        .foregroundStyle(service.lastErrorMessage == nil ? MobilePalette.secondary : MobilePalette.coral)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Button {
                    MobileSnippetSyncButton.triggerSync(service: service, model: model)
                } label: {
                    if service.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("立即同步")
                            .font(MobileType.footnoteStrong)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(!isSignedIn || service.isSyncing)
            }
            .padding(14)
            .serverCard()
        }
    }
}
