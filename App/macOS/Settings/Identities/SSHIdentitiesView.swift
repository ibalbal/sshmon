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
            case .privateKey: return lang.tr("SSH 密钥")
            case .password: return lang.tr("账号密码")
            case .agent: return lang.tr("SSH 代理")
            }
        }
    }

    var model: AppModel
    @State private var filter: IdentityFilter = .all
    @State private var searchQuery = ""
    @State private var editingIdentity = SSHIdentityProfile()
    @State private var editorPresented = false
    @State private var deletingIdentity: SSHIdentityProfile?
    @State private var clearingSecretsIdentity: SSHIdentityProfile?
    @State private var hoveredID: UUID?
    @State private var copiedID: UUID?
    @State private var popoverUsageID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) { self.model = model }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown }
    private var totalBoundServers: Int { model.servers.filter { $0.identityID != nil }.count }
    private var totalBoundJumps: Int { model.jumpChannels.filter { $0.identityID != nil }.count }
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

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "身份凭证") {
                    Text(
                        model.identities.isEmpty
                            ? "集中管理可复用的登录账号、钥匙串密码与 Ed25519 私钥，供多台服务器与跳板通道一键选用"
                            : "\(model.identities.count) 项身份凭证  ·  关联 \(totalBoundServers) 台服务器、\(totalBoundJumps) 条跳板通道"
                    )
                    .font(.system(size: 12.5)).foregroundStyle(MonitorColor.secondary)
                } actions: {
                    if !model.identities.isEmpty {
                        HStack(spacing: 8) {
                            SettingsSearchInput(text: $searchQuery, placeholder: "搜索凭证名称或账号").frame(width: 184)
                            Button(action: importLocalKeyDirectly) {
                                HStack(spacing: 5) { Image(systemName: "square.and.arrow.down").font(.system(size: 11, weight: .medium)); Text("导入本地密钥…") }
                            }.buttonStyle(SettingsNeutralButtonStyle()).fixedSize().disabled(busy)

                            Button(action: openCreateSheet) {
                                HStack(spacing: 5) { Image(systemName: "plus").font(.system(size: 11, weight: .semibold)); Text("新建身份凭证") }
                            }.buttonStyle(SettingsPrimaryButtonStyle()).fixedSize().disabled(busy)
                        }
                    }
                }

                if !model.identities.isEmpty { filterTabsBar }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !model.identityBannerMessage.isEmpty {
                            SettingsCallout(text: model.identityBannerMessage, icon: "checkmark.shield", tint: MonitorColor.mint)
                        }
                        if !extractableCandidates.isEmpty { extractionBannerCard }
                        if model.identities.isEmpty {
                            emptyIdentitiesCard
                        } else if filteredIdentities.isEmpty {
                            noFilterMatchCard
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(filteredIdentities.enumerated()), id: \.element.id) { index, item in
                                    identityRow(item)
                                    if index < filteredIdentities.count - 1 {
                                        Rectangle().fill(SettingsPalette.divider).frame(height: 1).padding(.leading, 48)
                                    }
                                }
                            }
                            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                            .overlay { RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.top, model.identities.isEmpty ? 4 : 14).padding(.bottom, 24)
                }
            }

            if editorPresented {
                SSHIdentityEditorSheet(
                    model: model, initialIdentity: editingIdentity,
                    onClose: { editorPresented = false }, onSaved: { _ in editorPresented = false },
                    onRequestDelete: { deletingIdentity = $0 }, onRequestClearSecrets: { clearingSecretsIdentity = $0 }
                ).transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
        .alert("删除身份凭证「\(cleanLabel(deletingIdentity?.displayName ?? ""))」？", isPresented: Binding(get: { deletingIdentity != nil }, set: { if !$0 { deletingIdentity = nil } })) {
            Button("取消", role: .cancel) { deletingIdentity = nil }
            Button("删除", role: .destructive) {
                if let target = deletingIdentity { model.deleteIdentity(target); editorPresented = false }
                deletingIdentity = nil
            }
        } message: {
            let counts = deletingIdentity.map { model.identityUsageCounts($0.id) } ?? (servers: 0, jumpChannels: 0)
            Text(counts.servers + counts.jumpChannels > 0
                 ? "将永久删除该凭证及钥匙串秘密；已关联的 \(counts.servers) 台服务器与 \(counts.jumpChannels) 条跳板通道将自动切换回独立认证配置。"
                 : "将永久删除该身份凭证及其保存在钥匙串中的密码、口令或托管私钥。")
        }
        .alert("清除「\(cleanLabel(clearingSecretsIdentity?.displayName ?? ""))」保存的秘密？", isPresented: Binding(get: { clearingSecretsIdentity != nil }, set: { if !$0 { clearingSecretsIdentity = nil } })) {
            Button("取消", role: .cancel) { clearingSecretsIdentity = nil }
            Button("清除", role: .destructive) {
                if let target = clearingSecretsIdentity { model.clearIdentitySavedSecrets(target) }
                clearingSecretsIdentity = nil
            }
        } message: {
            Text("将移除钥匙串中为该凭证保存的登录密码或私钥口令，凭证模板与关联关系保留。")
        }
    }

    private var filterTabsBar: some View {
        HStack(spacing: 20) {
            ForEach(IdentityFilter.allCases, id: \.self) { tab in
                SettingsUnderlineTab(title: "\(tab.title) \(countForFilter(tab))", active: filter == tab) { filter = tab }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
        .overlay(alignment: .bottom) { Rectangle().fill(SettingsPalette.divider).frame(height: 1) }
    }

    private var extractionBannerCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack").font(.system(size: 16, weight: .semibold)).foregroundStyle(MonitorColor.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("发现 \(extractableCandidates.count) 组现有连接的独立密钥或账号可归档复用").font(.system(size: 12.5, weight: .semibold))
                Text("可一键将现有服务器与跳板通道中的重复登录配置提取为具名身份凭证。").font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button("一键提取归档") { _ = model.extractIdentitiesFromExistingHosts() }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true)).fixedSize().disabled(busy)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous).strokeBorder(MonitorColor.blue.opacity(0.28), lineWidth: 1) }
    }

    private var emptyIdentitiesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "person.badge.key.fill").font(.system(size: 16, weight: .semibold)).foregroundStyle(MonitorColor.mint)
                Text("尚未创建身份凭证").font(.system(size: 14.5, weight: .semibold))
            }
            Text("将常用的运维账号密码、Ed25519 钥匙串密钥或 SSH 代理保存为具名身份凭证。添加服务器或配置跳板通道时可直接下拉复用，秘密仅安全托管于本机 macOS 钥匙串。")
                .font(.system(size: 12)).foregroundStyle(MonitorColor.secondary).lineSpacing(1.5)
            HStack(spacing: 10) {
                Button(action: openCreateSheet) { Label("新建身份凭证", systemImage: "plus") }.buttonStyle(SettingsPrimaryButtonStyle()).fixedSize()
                Button(action: importLocalKeyDirectly) { Label("导入本地密钥…", systemImage: "square.and.arrow.down") }.buttonStyle(SettingsNeutralButtonStyle()).fixedSize()
            }.padding(.top, 2)
        }
        .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
    }

    private var noFilterMatchCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(MonitorColor.secondary)
            Text("没有匹配当前筛选条件的身份凭证。").font(.system(size: 12.5)).foregroundStyle(MonitorColor.secondary)
            Spacer()
            Button("重置筛选") { filter = .all; searchQuery = "" }.buttonStyle(.link).font(.system(size: 12))
        }
        .padding(18).background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
    }

    private func identityRow(_ item: SSHIdentityProfile) -> some View {
        let isHovered = hoveredID == item.id
        let counts = model.identityUsageCounts(item.id)
        let totalRefs = counts.servers + counts.jumpChannels
        let tint = item.authentication == .privateKey ? MonitorColor.mint : (item.authentication == .password ? MonitorColor.blue : MonitorColor.secondary)
        let icon = item.authentication == .privateKey ? "key.fill" : (item.authentication == .password ? "person.badge.key.fill" : "terminal")

        return HStack(spacing: 12) {
            Button { editingIdentity = item; model.identityBannerMessage = ""; editorPresented = true } label: {
                HStack(spacing: 13) {
                    Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)
                        .frame(width: 28, height: 28).background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Text(cleanLabel(item.displayName)).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                            SettingsTagPill(text: item.authentication.title, tint: tint)
                            if item.authentication == .privateKey {
                                SettingsTagPill(text: item.usesKeychainPrivateKey ? "钥匙串托管" : "本地私钥", tint: item.usesKeychainPrivateKey ? MonitorColor.mint : MonitorColor.secondary)
                            } else if item.authentication == .password && item.hasSavedPassword {
                                SettingsTagPill(text: "已存钥匙串", tint: MonitorColor.mint)
                            }
                        }
                        Text(secondaryLine(for: item)).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText).lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)

            Button { popoverUsageID = popoverUsageID == item.id ? nil : item.id } label: {
                Text(usageSummaryText(counts)).font(.system(size: 11.5))
                    .foregroundStyle(totalRefs > 0 ? MonitorColor.secondary : SettingsPalette.tertiaryText)
                    .padding(.horizontal, 8).padding(.vertical, 4).background(totalRefs > 0 ? SettingsPalette.subtleFill : .clear, in: Capsule())
            }
            .buttonStyle(.plain).disabled(totalRefs == 0)
            .popover(isPresented: Binding(get: { popoverUsageID == item.id }, set: { if !$0 && popoverUsageID == item.id { popoverUsageID = nil } }), arrowEdge: .bottom) {
                boundTargetsPopover(for: item)
            }

            if let pub = item.publicKey, !pub.isEmpty {
                SettingsInlineIconButton(symbol: copiedID == item.id ? "checkmark" : "doc.on.doc", tint: copiedID == item.id ? MonitorColor.mint : MonitorColor.blue, active: copiedID == item.id, help: "复制公钥 (.pub)") {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(pub, forType: .string); copiedID = item.id
                    Task { try? await Task.sleep(for: .seconds(1.5)); if copiedID == item.id { copiedID = nil } }
                }
            }
        }
        .padding(.horizontal, 16).frame(height: 62).background(isHovered ? SettingsPalette.hover : .clear)
        .onHover { hoveredID = $0 ? item.id : (hoveredID == item.id ? nil : hoveredID) }
        .contextMenu {
            Button("编辑身份凭证…") { editingIdentity = item; model.identityBannerMessage = ""; editorPresented = true }
            if let pub = item.publicKey, !pub.isEmpty {
                Button("复制公钥 (.pub)") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(pub, forType: .string) }
            }
            if item.hasSavedPassword || item.hasSavedPassphrase {
                Divider(); Button("清除已存密码/口令…", role: .destructive) { clearingSecretsIdentity = item }.disabled(busy)
            }
            Divider(); Button("删除此身份凭证…", role: .destructive) { deletingIdentity = item }.disabled(busy)
        }
    }

    private func boundTargetsPopover(for item: SSHIdentityProfile) -> some View {
        let boundServers = model.boundServers(forIdentity: item.id)
        let boundJumps = model.boundJumpChannels(forIdentity: item.id)
        return VStack(alignment: .leading, spacing: 7) {
            Text("「\(cleanLabel(item.displayName))」关联清单").font(.system(size: 12.5, weight: .semibold))
            ForEach(boundServers) { server in
                HStack(spacing: 6) {
                    Image(systemName: "server.rack").font(.system(size: 10.5)).foregroundStyle(MonitorColor.mint)
                    Text(cleanLabel(server.displayName)).font(.system(size: 11.5, weight: .medium))
                    Spacer(minLength: 6)
                    Text("\(server.host):\(server.port)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
            ForEach(boundJumps) { jump in
                HStack(spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 10.5)).foregroundStyle(MonitorColor.blue)
                    Text(cleanLabel(jump.displayName)).font(.system(size: 11.5, weight: .medium))
                    Spacer(minLength: 6)
                    Text("\(jump.host):\(jump.port)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
        }.padding(14).frame(width: 300).background(SettingsPalette.card)
    }

    private func openCreateSheet() { editingIdentity = SSHIdentityProfile(); model.identityBannerMessage = ""; editorPresented = true }

    private func importLocalKeyDirectly() {
        let picker = NSOpenPanel()
        picker.title = "导入本地 SSH 私钥"; picker.canChooseDirectories = false; picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true; picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
            var fresh = SSHIdentityProfile(name: url.lastPathComponent, authentication: .privateKey)
            if let imported = try? model.importLocalKeyFileForIdentity(url: url, copyIntoKeychain: true, identityID: fresh.id) {
                fresh.privateKeyPath = imported.privateKeyPath; fresh.privateKeyBookmarkBase64 = imported.bookmarkBase64; fresh.publicKey = imported.publicKey
            } else {
                fresh.privateKeyPath = url.path; fresh.privateKeyBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: url)
            }
            editingIdentity = fresh; editorPresented = true
        }
    }

    private func countForFilter(_ tab: IdentityFilter) -> Int {
        switch tab {
        case .all: return model.identities.count
        case .privateKey: return model.identities.filter { $0.authentication == .privateKey }.count
        case .password: return model.identities.filter { $0.authentication == .password }.count
        case .agent: return model.identities.filter { $0.authentication == .agent }.count
        }
    }

    private func secondaryLine(for item: SSHIdentityProfile) -> String {
        let lang = AppLanguageStore.shared
        let userPart = item.username.isEmpty ? lang.tr("未预设默认账号") : lang.trFormat("账号: %@", item.username)
        if item.authentication == .privateKey {
            if let fp = item.fingerprint, !fp.isEmpty { return "\(userPart)  ·  \(fp)" }
            if !item.usesKeychainPrivateKey, !item.privateKeyPath.isEmpty { return "\(userPart)  ·  \(item.privateKeyPath)" }
        }
        return userPart
    }

    private func usageSummaryText(_ counts: (servers: Int, jumpChannels: Int)) -> String {
        let lang = AppLanguageStore.shared
        if counts.servers > 0 && counts.jumpChannels > 0 { return lang.trFormat("关联 %lld 台服务器 · %lld 条跳板", counts.servers, counts.jumpChannels) }
        if counts.servers > 0 { return lang.trFormat("关联 %lld 台服务器", counts.servers) }
        return counts.jumpChannels > 0 ? lang.trFormat("关联 %lld 条跳板", counts.jumpChannels) : lang.tr("未关联")
    }
}
