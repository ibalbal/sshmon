import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

struct SSHIdentitiesView: View {
    enum IdentityFilter: String, CaseIterable {
        case all, privateKey, password, agent

        @MainActor var title: String {
            let lang = AppLanguageStore.shared
            switch self {
            case .all: return lang.tr("全部")
            case .privateKey: return lang.tr("密钥")
            case .password: return lang.tr("密码")
            case .agent: return lang.tr("代理")
            }
        }
    }

    var model: AppModel
    @State private var filter: IdentityFilter = .all
    @State private var searchQuery = ""
    @State private var selectedIdentityID: UUID?
    @State private var showingDetail = false
    @State private var editingIdentity = SSHIdentityProfile()
    @State private var editorPresented = false
    @State private var deletingIdentity: SSHIdentityProfile?
    @State private var clearingSecretsIdentity: SSHIdentityProfile?
    @State private var copiedUsernameID: UUID?
    @State private var copiedPublicKeyID: UUID?
    @State private var copiedFingerprintID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) { self.model = model }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown }
    private var extractableCandidates: [ExtractableIdentityCandidate] { model.extractableIdentityCandidates() }

    private var filteredIdentities: [SSHIdentityProfile] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return model.identities.filter { item in
            let matches = filter == .all
                || (filter == .privateKey && item.authentication == .privateKey)
                || (filter == .password && item.authentication == .password)
                || (filter == .agent && item.authentication == .agent)
            guard matches else { return false }
            guard !q.isEmpty else { return true }
            return item.name.lowercased().contains(q)
                || item.username.lowercased().contains(q)
                || (item.fingerprint?.lowercased().contains(q) ?? false)
        }
    }

    private var selectedIdentity: SSHIdentityProfile? {
        guard let id = selectedIdentityID else { return filteredIdentities.first }
        return filteredIdentities.first { $0.id == id } ?? filteredIdentities.first
    }

    var body: some View {
        ZStack {
            Group {
                if model.identities.isEmpty {
                    SSHIdentitiesEmptyView(
                        bannerMessage: model.identityBannerMessage,
                        extractableCount: extractableCandidates.count,
                        busy: busy,
                        onCreate: openCreateSheet,
                        onImport: importLocalKeyDirectly,
                        onExtract: extractFromExistingHosts,
                        onDismissBanner: { model.identityBannerMessage = "" }
                    )
                } else {
                    masterDetailCanvas
                }
            }
            .disabled(editorPresented)
            .accessibilityHidden(editorPresented)

            if editorPresented {
                SSHIdentityEditorSheet(
                    model: model,
                    initialIdentity: editingIdentity,
                    onClose: { editorPresented = false },
                    onSaved: { saved in
                        if !filteredIdentities.contains(where: { $0.id == saved.id }) { resetFilter() }
                        selectedIdentityID = saved.id
                        showingDetail = true
                        editorPresented = false
                    },
                    onRequestDelete: { deletingIdentity = $0 },
                    onRequestClearSecrets: { clearingSecretsIdentity = $0 }
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
        .onAppear { syncSelection() }
        .onChange(of: model.settingsResourceTarget, initial: true) { _, target in
            guard case .identity(let id) = target else { return }
            model.settingsResourceTarget = nil
            guard model.identities.contains(where: { $0.id == id }) else { return }
            if !filteredIdentities.contains(where: { $0.id == id }) { resetFilter() }
            selectedIdentityID = id
            showingDetail = true
        }
        .onChange(of: filteredIdentities.map(\.id)) { _, _ in syncSelection() }
        .alert(
            "删除身份凭证「\(cleanLabel(deletingIdentity?.displayName ?? ""))」？",
            isPresented: Binding(get: { deletingIdentity != nil }, set: { if !$0 { deletingIdentity = nil } })
        ) {
            Button("取消", role: .cancel) { deletingIdentity = nil }
            Button("删除", role: .destructive) {
                if let target = deletingIdentity {
                    model.deleteIdentity(target)
                    editorPresented = false
                    syncSelection()
                }
                deletingIdentity = nil
            }
        } message: {
            let counts = deletingIdentity.map { model.identityUsageCounts($0.id) } ?? (servers: 0, jumpChannels: 0)
            Text(
                counts.servers + counts.jumpChannels > 0
                    ? "将永久删除该凭证及钥匙串秘密；已关联的 \(counts.servers) 台服务器与 \(counts.jumpChannels) 条跳板通道将自动切换回独立认证配置。"
                    : "将永久删除该身份凭证及其保存在钥匙串中的密码、口令或托管私钥。"
            )
        }
        .alert(
            "清除「\(cleanLabel(clearingSecretsIdentity?.displayName ?? ""))」保存的秘密？",
            isPresented: Binding(get: { clearingSecretsIdentity != nil }, set: { if !$0 { clearingSecretsIdentity = nil } })
        ) {
            Button("取消", role: .cancel) { clearingSecretsIdentity = nil }
            Button("清除", role: .destructive) {
                if let target = clearingSecretsIdentity { model.clearIdentitySavedSecrets(target) }
                clearingSecretsIdentity = nil
            }
        } message: {
            Text("将移除钥匙串中为该凭证保存的登录密码或私钥口令，凭证模板与关联关系保留。")
        }
    }

    private var masterDetailCanvas: some View {
        VStack(spacing: 0) {
            SettingsResourceHeader(title: "身份凭证", count: model.identities.count) {
                Button("导入本地密钥…", action: importLocalKeyDirectly)
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .fixedSize()
                    .disabled(busy)
                SettingsResourceAddButton(title: "新建身份凭证", busy: busy, action: openCreateSheet)
            }
            Divider()
            SettingsResourceBrowser(showingDetail: $showingDetail, hasSelection: selectedIdentity != nil) {
                SSHIdentitiesIndexRail(
                    identities: filteredIdentities, selectedID: selectedIdentityID, filter: $filter, searchQuery: $searchQuery,
                    extractableCount: extractableCandidates.count, busy: busy,
                    usageCount: { id in
                        let counts = model.identityUsageCounts(id)
                        return counts.servers + counts.jumpChannels
                    },
                    onExtract: extractFromExistingHosts, onResetFilter: resetFilter,
                    onSelect: { selectedIdentityID = $0; showingDetail = true },
                    onEdit: openEditSheet, onCopyPublicKey: copyPublicKey,
                    onRequestClearSecrets: { clearingSecretsIdentity = $0 }, onRequestDelete: { deletingIdentity = $0 }
                )
            } detail: {
                detailPane
            }
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if let item = selectedIdentity {
            SSHIdentityDetailStage(
                item: item,
                boundServers: model.boundServers(forIdentity: item.id),
                boundJumps: model.boundJumpChannels(forIdentity: item.id),
                bannerMessage: model.identityBannerMessage,
                busy: busy,
                isUsernameCopied: copiedUsernameID == item.id,
                isPublicKeyCopied: copiedPublicKeyID == item.id,
                isFingerprintCopied: copiedFingerprintID == item.id,
                isServerMonitoring: { model.states[$0]?.isMonitoring == true },
                onDismissBanner: { model.identityBannerMessage = "" },
                onEdit: { openEditSheet(item) },
                onCopyUsername: { copyUsername($0, for: item.id) },
                onCopyPublicKey: { copyPublicKey($0, for: item.id) },
                onExportPublicKey: { exportPublicKey($0, for: item) },
                onCopyFingerprint: { copyFingerprint($0, for: item.id) },
                onRequestClearSecrets: { clearingSecretsIdentity = item },
                onRequestDelete: { deletingIdentity = item },
                onSelectServer: { model.showSettingsResource(.server($0)) },
                onSelectJumpChannel: { model.showSettingsResource(.channel($0)) }
            )
            .id(item.id)
        } else {
            VStack(spacing: 10) {
                Text("没有匹配当前筛选条件的身份凭证")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Button("重置筛选", action: resetFilter)
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SettingsPalette.canvas)
        }
    }

    private func syncSelection() {
        let ids = filteredIdentities.map(\.id)
        if let current = selectedIdentityID, ids.contains(current) { return }
        selectedIdentityID = ids.first
    }

    private func resetFilter() {
        filter = .all
        searchQuery = ""
    }

    private func openCreateSheet() {
        editingIdentity = SSHIdentityProfile()
        model.identityBannerMessage = ""
        editorPresented = true
    }

    private func openEditSheet(_ item: SSHIdentityProfile) {
        selectedIdentityID = item.id
        editingIdentity = item
        model.identityBannerMessage = ""
        editorPresented = true
    }

    private func extractFromExistingHosts() {
        let extracted = model.extractIdentitiesFromExistingHosts()
        if extracted > 0 { syncSelection() }
    }

    private func copyUsername(_ value: String, for id: UUID) {
        copyToPasteboard(value)
        copiedUsernameID = id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedUsernameID == id { copiedUsernameID = nil }
        }
    }

    private func copyPublicKey(_ value: String, for id: UUID) {
        copyToPasteboard(value)
        copiedPublicKeyID = id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedPublicKeyID == id { copiedPublicKeyID = nil }
        }
    }

    private func copyFingerprint(_ value: String, for id: UUID) {
        copyToPasteboard(value)
        copiedFingerprintID = id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedFingerprintID == id { copiedFingerprintID = nil }
        }
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func exportPublicKey(_ publicKey: String, for item: SSHIdentityProfile) {
        let shortID = String(item.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        model.exportSSHKeyToDisk(content: publicKey, suggestedFilename: "sshmon_identity_\(shortID).pub") { result in
            switch result {
            case .success(let url):
                model.identityBannerMessage = AppLanguageStore.shared.trFormat("已导出公钥至：%@", cleanLabel(url.lastPathComponent))
            case .failure(let error):
                model.identityBannerMessage = AppLanguageStore.shared.trFormat("导出失败：%@", SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }
    }

    private func importLocalKeyDirectly() {
        let picker = NSOpenPanel()
        picker.title = AppLanguageStore.shared.tr("导入本地 SSH 私钥")
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
            var fresh = SSHIdentityProfile(name: url.lastPathComponent, authentication: .privateKey)
            if let imported = try? model.importLocalKeyFileForIdentity(url: url, copyIntoKeychain: true, identityID: fresh.id) {
                fresh.privateKeyPath = imported.privateKeyPath
                fresh.privateKeyBookmarkBase64 = imported.bookmarkBase64
                fresh.publicKey = imported.publicKey
            } else {
                fresh.privateKeyPath = url.path
                fresh.privateKeyBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: url)
            }
            editingIdentity = fresh
            editorPresented = true
        }
    }
}
