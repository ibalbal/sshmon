import SwiftUI
import SSHMonCore

struct SSHConfigImportSheet: View {
    var model: AppModel
    let onClose: () -> Void

    @State private var entries: [ImportedSSHHostEntry] = []
    @State private var selectedIDs: Set<String> = []
    @State private var authorizedDirectoryPath: String?
    @State private var bookmarkAuthorized = false
    @State private var statusMessage: String?
    @State private var importSummary: (ok: Bool, text: String)?

    private var importableEntries: [ImportedSSHHostEntry] {
        entries.filter { !isAlreadyConfigured($0) }
    }

    private var allSelectableSelected: Bool {
        let candidates = Set(importableEntries.map(\.id))
        return !candidates.isEmpty && candidates.isSubset(of: selectedIDs)
    }

    var body: some View {
        SettingsModalSheet(
            title: "导入 ~/.ssh/config",
            width: 560,
            onClose: onClose
        ) {
            if bookmarkAuthorized {
                SettingsTagPill(text: "已授权 .ssh", tint: MonitorColor.mint)
            }
        } content: {
            if !bookmarkAuthorized && entries.isEmpty {
                authorizationCard
            } else {
                discoveredHostsContent
            }

            if let importSummary {
                SettingsCallout(
                    text: importSummary.text,
                    icon: importSummary.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: importSummary.ok ? MonitorColor.mint : MonitorColor.copper
                )
            }
        } footer: {
            footerBar
        }
        .onAppear {
            loadFromSavedBookmark()
        }
    }

    private var authorizationCard: some View {
        SettingsInspectorGroup("单次授权访问 ~/.ssh 目录", badge: "按需授权") {
            VStack(alignment: .leading, spacing: 10) {
                Text("SSH Mon 遵循 macOS App Sandbox 隐私规范，绝不在启动时静默扫描 ~/.ssh 目录。仅需点击下方按钮选择一次 .ssh 文件夹，即可解析 Host 配置并将关联私钥安全导入钥匙串。")
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let statusMessage, !statusMessage.isEmpty {
                    SettingsCallout(text: statusMessage, icon: "info.circle.fill", tint: MonitorColor.copper)
                }

                HStack(spacing: 8) {
                    Button {
                        authorizeAndParse()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "folder.badge.gearshape")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("关联 ~/.ssh 目录（仅需授权一次）")
                        }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .fixedSize()

                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 2)
        }
    }

    private var discoveredHostsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsInspectorGroup("已发现的 SSH 主机", badge: "\(entries.count) 台") {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.mint)
                    Text(cleanLabel(authorizedDirectoryPath ?? "~/.ssh"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button("重新选择…") { authorizeAndParse() }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .fixedSize()
                }

                if let statusMessage, !statusMessage.isEmpty {
                    SettingsCallout(text: statusMessage, icon: "info.circle.fill", tint: MonitorColor.secondary)
                }

                if !entries.isEmpty {
                    SettingsCardDivider()

                    HStack(spacing: 8) {
                        Text("勾选需要导入的服务器（自动以原生引擎导入）")
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.secondary)
                        Spacer(minLength: 4)
                        Button(allSelectableSelected ? "取消全选" : "全选可导入") {
                            if allSelectableSelected {
                                selectedIDs.removeAll()
                            } else {
                                selectedIDs = Set(importableEntries.map(\.id))
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MonitorColor.blue)
                        .disabled(importableEntries.isEmpty)
                    }

                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            hostRow(entry)
                            if index < entries.count - 1 {
                                SettingsCardDivider()
                            }
                        }
                    }
                }
            }
        }
    }

    private func hostRow(_ entry: ImportedSSHHostEntry) -> some View {
        let alreadyExists = isAlreadyConfigured(entry)
        let isSelected = selectedIDs.contains(entry.id)
        let endpoint = "\(entry.username.isEmpty ? "" : "\(entry.username)@")\(entry.hostName):\(entry.port)"
        return HStack(spacing: 10) {
            Button {
                guard !alreadyExists else { return }
                if isSelected {
                    selectedIDs.remove(entry.id)
                } else {
                    selectedIDs.insert(entry.id)
                }
            } label: {
                Image(systemName: alreadyExists ? "checkmark.circle.fill" : (isSelected ? "checkmark.square.fill" : "square"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(alreadyExists ? SettingsPalette.tertiaryText : (isSelected ? MonitorColor.mint : MonitorColor.secondary))
            }
            .buttonStyle(.plain)
            .disabled(alreadyExists)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(cleanLabel(entry.alias))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(alreadyExists ? MonitorColor.secondary : MonitorColor.text)
                        .lineLimit(1)
                    if alreadyExists {
                        SettingsTagPill(text: "已存在", tint: MonitorColor.secondary)
                    }
                    if entry.identityFile != nil {
                        SettingsTagPill(text: entry.identityFiles.count > 1 ? "\(entry.identityFiles.count) 个私钥" : "含私钥", tint: MonitorColor.mint)
                    }
                    if entry.certificateFile != nil {
                        SettingsTagPill(text: "含证书", tint: MonitorColor.blue)
                    }
                    if !entry.portForwards.isEmpty {
                        SettingsTagPill(text: "\(entry.portForwards.count) 条转发", tint: MonitorColor.blue)
                    }
                    if let jump = entry.proxyJump, !jump.isEmpty {
                        SettingsTagPill(text: "跳板: \(cleanLabel(jump))", tint: MonitorColor.copper)
                    }
                }
                Text(cleanLabel(endpoint))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !alreadyExists else { return }
            if isSelected { selectedIDs.remove(entry.id) } else { selectedIDs.insert(entry.id) }
        }
    }

    private var footerBar: some View {
        SettingsFooterBar {
            if !selectedIDs.isEmpty {
                Text("已选择 \(selectedIDs.count) 台主机")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            Button("取消", action: onClose)
                .controlSize(.regular)
            Button("导入已选（\(selectedIDs.count)）") {
                performImport()
            }
            .buttonStyle(SettingsPrimaryButtonStyle())
            .disabled(selectedIDs.isEmpty || model.isUpdatingServers || model.isShuttingDown)
        }
    }

    private func isAlreadyConfigured(_ entry: ImportedSSHHostEntry) -> Bool {
        let host = entry.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHost = host.isEmpty ? entry.alias : host
        let user = entry.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasJump = !(entry.proxyJump?.isEmpty ?? true)
        return model.servers.contains {
            !$0.isPeerSelfHost
                && (($0.jumpChannelID != nil) == hasJump)
                && $0.peerNodeID == nil
                && $0.host.caseInsensitiveCompare(targetHost) == .orderedSame
                && $0.port == entry.port
                && ($0.username == user || (hasJump && user.isEmpty && $0.username == NSUserName()))
        }
    }

    private func loadFromSavedBookmark() {
        let result = model.loadDiscoveredSSHConfigHostsFromSavedBookmark()
        applyDiscoveryResult(result)
    }

    private func authorizeAndParse() {
        importSummary = nil
        model.authorizeSSHDirectoryAndParseConfig { result in
            applyDiscoveryResult(result)
        }
    }

    private func applyDiscoveryResult(_ result: AppModel.SSHConfigDiscoveryResult) {
        entries = result.entries
        authorizedDirectoryPath = result.authorizedDirectoryPath
        bookmarkAuthorized = result.bookmarkAuthorized
        statusMessage = result.message
        selectedIDs = Set(result.entries.filter { !isAlreadyConfigured($0) }.map(\.id))
    }

    private func performImport() {
        let lang = AppLanguageStore.shared
        let outcome = model.importSSHConfigHosts(entries, selectedIDs: selectedIDs)
        if outcome.added > 0 {
            let keyNote = outcome.keysImportedToKeychain > 0
                ? lang.trFormat("（其中 %lld 个私钥已安全导入钥匙串）", outcome.keysImportedToKeychain)
                : ""
            importSummary = (true, lang.trFormat("已成功导入 %lld 台服务器%@。", outcome.added, keyNote))
            selectedIDs.removeAll()
            if outcome.skipped == 0 {
                onClose()
            }
        } else {
            importSummary = (false, lang.tr("所选主机均已存在，未新增重复配置。"))
        }
    }
}
