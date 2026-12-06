import SwiftUI
import SSHMonCore

struct SSHJumpChannelsView: View {
    enum ChannelFilter: String, CaseIterable {
        case all, reachable, failed, untested

        @MainActor var title: String {
            let lang = AppLanguageStore.shared
            switch self {
            case .all: return lang.tr("全部")
            case .reachable: return lang.tr("可达")
            case .failed: return lang.tr("异常")
            case .untested: return lang.tr("未测")
            }
        }
    }

    var model: AppModel
    @State private var filter: ChannelFilter = .all
    @State private var searchQuery = ""
    @State private var selectedChannelID: UUID?
    @State private var showingDetail = false
    @State private var editingChannel = SSHJumpChannel()
    @State private var editorPresented = false
    @State private var deleting: SSHJumpChannel?
    @State private var forgettingCredentials: SSHJumpChannel?
    @State private var resettingHostTrust: SSHJumpChannel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
        _selectedChannelID = State(initialValue: model.jumpChannels.first?.id)
    }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown }
    private var anyProbing: Bool { model.jumpChannels.contains { model.probeState(forJumpChannel: $0.id).isProbing } }

    private var filteredChannels: [SSHJumpChannel] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.jumpChannels.filter { channel in
            guard matchesFilter(channel) else { return false }
            guard !query.isEmpty else { return true }
            return matchesQuery(channel, query: query)
        }
    }

    private var filteredChannelIDs: [UUID] {
        filteredChannels.map(\.id)
    }

    private var selectedChannel: SSHJumpChannel? {
        if let id = selectedChannelID, let match = model.jumpChannels.first(where: { $0.id == id }) {
            return match
        }
        return filteredChannels.first
    }

    var body: some View {
        ZStack {
            Group {
                if model.jumpChannels.isEmpty {
                    SSHJumpChannelsEmptyView(busy: busy, onCreateChannel: openCreateSheet)
                } else {
                    masterDetailCanvas
                }
            }
            .disabled(editorPresented)
            .accessibilityHidden(editorPresented)

            if editorPresented {
                SSHJumpChannelEditorSheet(
                    model: model,
                    initialChannel: editingChannel,
                    onClose: { editorPresented = false },
                    onSaved: { editorPresented = false },
                    onSavedChannel: { saved in
                        if !filteredChannelIDs.contains(saved.id) { resetFilters() }
                        selectedChannelID = saved.id
                        showingDetail = true
                    },
                    onRequestDelete: { deleting = $0 },
                    onRequestForgetCredentials: { forgettingCredentials = $0 },
                    onRequestResetTrust: { resettingHostTrust = $0 }
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
        .onAppear(perform: syncSelection)
        .onChange(of: model.settingsResourceTarget, initial: true) { _, target in
            guard case .channel(let id) = target else { return }
            model.settingsResourceTarget = nil
            guard model.jumpChannels.contains(where: { $0.id == id }) else { return }
            if !filteredChannelIDs.contains(id) { resetFilters() }
            selectedChannelID = id
            showingDetail = true
        }
        .onChange(of: searchQuery) { _, _ in syncSelection() }
        .onChange(of: filter) { _, _ in syncSelection() }
        .onChange(of: filteredChannelIDs) { _, _ in
            if selectedChannelID == nil || !model.jumpChannels.contains(where: { $0.id == selectedChannelID }) {
                syncSelection()
            }
        }
        .alert("删除此跳板通道？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                if let value = deleting {
                    model.deleteJumpChannel(value)
                    editorPresented = false
                }
                deleting = nil
            }
        } message: {
            Text("将永久移除该通道配置，并清理为此跳板单独保存的钥匙串凭据（共享身份凭证不受影响）。")
        }
        .alert("清除此通道保存的凭据？", isPresented: Binding(get: { forgettingCredentials != nil }, set: { if !$0 { forgettingCredentials = nil } })) {
            Button("取消", role: .cancel) { forgettingCredentials = nil }
            Button("清除", role: .destructive) {
                if let value = forgettingCredentials { model.forgetJumpChannelCredentials(value) }
                forgettingCredentials = nil
            }
        } message: {
            Text("将断开关联会话并删除钥匙串中此跳板的独立密码或口令，通道配置与服务器绑定关系保留。")
        }
        .alert("重置此跳板的主机指纹？", isPresented: Binding(get: { resettingHostTrust != nil }, set: { if !$0 { resettingHostTrust = nil } })) {
            Button("取消", role: .cancel) { resettingHostTrust = nil }
            Button("清除旧指纹", role: .destructive) {
                if let value = resettingHostTrust { model.resetJumpChannelHostTrust(value) }
                resettingHostTrust = nil
            }
        } message: {
            Text("仅在跳板机重装或正常更换 SSH 主机密钥后使用。下次连接将重新提示核对 SHA256 指纹。")
        }
    }

    private var masterDetailCanvas: some View {
        VStack(spacing: 0) {
            SettingsResourceHeader(title: "跳板通道", count: model.jumpChannels.count) {
                Button { model.probeAllJumpChannels() } label: {
                    if anyProbing { ProgressView().controlSize(.small) }
                    else { Label("全部探测", systemImage: "bolt.horizontal") }
                }
                .buttonStyle(SettingsNeutralButtonStyle())
                .disabled(busy || anyProbing)
                .fixedSize()
                SettingsResourceAddButton(title: "新建跳板通道", busy: busy, action: openCreateSheet)
            }
            Divider()
            SettingsResourceBrowser(showingDetail: $showingDetail, hasSelection: selectedChannel != nil) {
                SSHJumpChannelIndexRail(
                    channels: filteredChannels, selectedChannelID: selectedChannelID, searchQuery: $searchQuery, filter: $filter,
                    busy: busy, isDemo: model.isDemo, probeState: { model.probeState(forJumpChannel: $0) },
                    boundCount: { model.channelUseCount($0) }, onSelect: { selectedChannelID = $0; showingDetail = true },
                    onEdit: openEditSheet, onProbe: { model.triggerBackgroundJumpProbe($0) },
                    onResetHostTrust: { resettingHostTrust = $0 }, onForgetCredentials: { forgettingCredentials = $0 },
                    onDelete: { deleting = $0 }, onResetFilter: resetFilters
                )
            } detail: {
                rightDetailStage
            }
        }
    }

    private var rightDetailStage: some View {
        VStack(spacing: 0) {
            if !model.channelMessage.isEmpty {
                SettingsResourceNoticeBar(message: model.channelMessage) { model.channelMessage = "" }
            }

            if let channel = selectedChannel {
                SSHJumpChannelDetailStage(
                    channel: channel,
                    linkedIdentity: model.identity(for: channel.identityID),
                    probeState: model.probeState(forJumpChannel: channel.id),
                    downstreamHosts: downstreamHosts(for: channel),
                    bypassTUNEnabled: model.services.options.sshBypassTUNEnabled,
                    isDemo: model.isDemo,
                    busy: busy,
                    onProbe: { model.triggerBackgroundJumpProbe(channel) },
                    onEdit: { openEditSheet(for: channel) },
                    onResetHostTrust: { resettingHostTrust = channel },
                    onForgetCredentials: { forgettingCredentials = channel },
                    onDelete: { deleting = channel },
                    onOpenIdentities: {
                        if let id = channel.identityID { model.showSettingsResource(.identity(id)) }
                    },
                    onSelectServer: { model.showSettingsResource(.server($0.id)) },
                    onOpenTerminal: { server in
                        model.openTerminal(for: server.id)
                    },
                    onOpenSFTP: { server in
                        model.openSFTP(for: server.id)
                    }
                )
                .id(channel.id)
            } else {
                emptyFilterStage
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.canvas)
    }

    private var emptyFilterStage: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(SettingsPalette.tertiaryText)
            Text("没有匹配的跳板通道")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
            Button("重置筛选", action: resetFilters)
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func syncSelection() {
        guard !filteredChannels.isEmpty else {
            selectedChannelID = nil
            return
        }
        if let current = selectedChannelID, filteredChannels.contains(where: { $0.id == current }) {
            return
        }
        selectedChannelID = filteredChannels.first?.id
    }

    private func resetFilters() {
        filter = .all
        searchQuery = ""
    }

    private func openCreateSheet() {
        editingChannel = SSHJumpChannel()
        model.channelMessage = ""
        editorPresented = true
    }

    private func openEditSheet(for channel: SSHJumpChannel) {
        editingChannel = channel
        model.channelMessage = ""
        editorPresented = true
    }

    private func matchesFilter(_ channel: SSHJumpChannel) -> Bool {
        switch filter {
        case .all: return true
        case .reachable:
            if case .reachable = model.probeState(forJumpChannel: channel.id) { return true }
            return false
        case .failed:
            if case .failed = model.probeState(forJumpChannel: channel.id) { return true }
            return false
        case .untested:
            switch model.probeState(forJumpChannel: channel.id) {
            case .untested, .probing: return true
            case .reachable, .failed: return false
            }
        }
    }

    private func downstreamHosts(for channel: SSHJumpChannel) -> [SSHJumpDownstreamHostInfo] {
        let cpuThreshold = model.services.options.cpuThreshold
        let memThreshold = model.services.options.memoryThreshold
        return model.boundServers(forJumpChannel: channel.id).map { server in
            let state = model.states[server.id]
            let linkedIdentity = model.identity(for: server.identityID)
            let demoProfile: DemoServerProfile? = (
                model.isDemo
                    && state?.snapshot == nil
                    && state?.connecting != true
                    && state?.hostKeyChanged != true
            ) ? DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum) : nil

            let ownUser = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let identityUser = linkedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolvedUser = ownUser.isEmpty ? identityUser : ownUser

            let isOnline = (state?.isMonitoring == true) || (demoProfile?.online == true)
            let cpuPercent = state?.snapshot?.cpu?.overallPercent ?? demoProfile?.cpu
            let memPercent = state?.snapshot?.memory?.usedPercent ?? demoProfile?.memory
            let alert = state?.alertMessage ?? ""
            let cpuWarn = (cpuPercent ?? 0) >= cpuThreshold || alert.contains("CPU")
            let memWarn = (memPercent ?? 0) >= memThreshold || alert.contains("内存")
            let rawOS = state?.snapshot?.host?.operatingSystem.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let osSummary = rawOS.isEmpty ? demoProfile?.osSummary : rawOS

            return SSHJumpDownstreamHostInfo(
                server: server,
                resolvedUsername: resolvedUser,
                linkedIdentityName: linkedIdentity.map { cleanLabel($0.displayName) },
                osSummary: osSummary,
                isOnline: isOnline,
                isConnecting: state?.connecting == true,
                hostKeyChanged: state?.hostKeyChanged == true,
                alertMessage: alert,
                cpuPercent: cpuPercent,
                memPercent: memPercent,
                cpuWarn: cpuWarn,
                memWarn: memWarn
            )
        }
    }

    private func matchesQuery(_ channel: SSHJumpChannel, query: String) -> Bool {
        if channel.displayName.localizedCaseInsensitiveContains(query)
            || channel.host.localizedCaseInsensitiveContains(query)
            || channel.username.localizedCaseInsensitiveContains(query) {
            return true
        }
        if let linked = model.identity(for: channel.identityID),
           linked.displayName.localizedCaseInsensitiveContains(query)
            || linked.username.localizedCaseInsensitiveContains(query) {
            return true
        }
        return model.boundServers(forJumpChannel: channel.id).contains { server in
            server.displayName.localizedCaseInsensitiveContains(query)
                || server.host.localizedCaseInsensitiveContains(query)
        }
    }
}
