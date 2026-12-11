import AppKit
import SSHMonCore
import SSHMonShared
import SwiftUI

struct SettingsView: View {
    private enum ActiveSheet: String, Identifiable {
        case account, serverEditor, sshConfigImport
        var id: String { rawValue }
    }

    private enum PendingConfirmation {
        case delete(ServerDefinition), forgetCredentials(ServerDefinition), resetHostTrust(ServerDefinition)

        var title: String {
            switch self {
            case .delete(let s): "删除服务器「\(cleanLabel(s.displayName))」？"
            case .forgetCredentials: "清除此连接保存的凭据？"
            case .resetHostTrust: "清除旧主机指纹并重新核对？"
            }
        }

        var actionTitle: LocalizedStringKey {
            switch self {
            case .delete: "删除"
            case .forgetCredentials: "清除"
            case .resetHostTrust: "清除旧指纹"
            }
        }

        var message: LocalizedStringKey {
            switch self {
            case .delete: "将断开当前会话，并永久移除该服务器配置、钥匙串凭据与本地脱敏监控快照。"
            case .forgetCredentials: "将断开此连接并删除 App 为它保存的钥匙串凭据。下次连接需要重新认证。"
            case .resetHostTrust: "仅在你确认服务器已重装系统或正常更换了 SSH 主机密钥时执行。清除后下次连接会弹出新 SHA256 指纹供你核对确认。"
            }
        }
    }

    @Bindable var model: AppModel
    var onWindowTitleChange: (String) -> Void = { _ in }

    @State private var pendingConfirmation: PendingConfirmation?
    @State private var activeSheet: ActiveSheet?
    @State private var lastPresentedSheet: ActiveSheet?
    @State private var didDismissAfterSave = false
    @State private var creationPresented = false
    @State private var connectionSubTab: ConnectionSubTab = .auth

    init(model: AppModel, onWindowTitleChange: @escaping (String) -> Void = { _ in }) {
        self.model = model
        self.onWindowTitleChange = onWindowTitleChange
        let initial: ActiveSheet? = model.meshController.isAccountSheetPresented
            ? .account
            : (Self.shouldOpenServerEditor(for: model) ? .serverEditor : nil)
        _activeSheet = State(initialValue: initial)
        _lastPresentedSheet = State(initialValue: initial)
    }

    /// Evaluates explicit intent to present `ServerEditorSheet` without `!servers.isEmpty` heuristics.
    static func shouldOpenServerEditor(for model: AppModel) -> Bool {
        if model.settingsRoute == .hostPanel { return true }
        guard model.settingsRoute == .connection,
              !model.settingsPresentation.suppressAutoEditorAfterDelete else { return false }
        return model.settingsPresentation.presentAddServer || model.pendingPeerNodeIDForNewServer != nil
    }

    /// Dynamic macOS Settings window title matching the currently active pane (`settings.md › Desktop`).
    static func windowTitle(for route: SettingsRoute, globalPage: GlobalSettingsPage) -> String {
        let lang = AppLanguageStore.shared
        let pane: String
        switch route {
        case .connection, .hostPanel: pane = lang.tr("服务器")
        case .identities: pane = lang.tr("身份凭证")
        case .channels: pane = lang.tr("跳板通道")
        case .mesh: pane = lang.tr("组网与协作")
        case .global:
            switch globalPage {
            case .panels, .strip: pane = lang.tr("工作区与外观")
            case .autonomy: pane = lang.tr("AI 与续跑")
            case .monitoring: pane = lang.tr("告警与历史")
            case .system: pane = lang.tr("通用与跨端")
            }
        }
        return "\(pane) — \(BrandConstants.displayName)"
    }

    private var onlineCount: Int { ServerFleetStatus.onlineCount(in: model) }
    private var attentionCount: Int { ServerFleetStatus.attentionCount(in: model) }
    private var currentWindowTitle: String { Self.windowTitle(for: model.settingsRoute, globalPage: model.globalSettingsPage) }
    private var accountSheetWidth: CGFloat {
        (!model.meshController.status.loggedIn && model.meshController.isTOTPModalPresented) ? 436 : 460
    }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebarView(
                model: model,
                onlineCount: onlineCount,
                attentionCount: attentionCount,
                onSelectFleet: {
                    connectionSubTab = .auth
                    dismissForNavigation()
                    if let targetID = model.selectedID ?? model.servers.first?.id { model.selectServer(targetID) }
                    else { model.settingsRoute = .connection }
                    model.persistLastSettingsPane()
                },
                onSelectRoute: { route in dismissForNavigation(); model.settingsRoute = route; model.persistLastSettingsPane() },
                onSelectGlobalPage: { page in dismissForNavigation(); model.showGlobalSettings(page: page); model.persistLastSettingsPane() },
                onOpenAccount: { model.meshController.presentAccountSheet(); activeSheet = .account }
            )
            .disabled(creationPresented)
            .accessibilityHidden(creationPresented)

            Rectangle().fill(AirTTYPalette.Border.divider).frame(width: 1)

            detailStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AirTTYPalette.Surface.canvas)
        }
        .onPreferenceChange(SettingsCreationPresentedKey.self) { creationPresented = $0 }
        .frame(minWidth: 780, minHeight: 560)
        .foregroundStyle(AirTTYPalette.Ink.primary)
        .tint(AirTTYPalette.Signal.mint)
        .preferredColorScheme(model.appAppearance.colorScheme)
        .navigationTitle(currentWindowTitle)
        .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
            sheetContent(for: sheet)
                .foregroundStyle(AirTTYPalette.Ink.primary)
                .tint(AirTTYPalette.Signal.mint)
                .preferredColorScheme(model.appAppearance.colorScheme)
                .airttyConnectionPrompts()
                .withAppLanguageEnvironment()
        }
        .airttyConnectionPrompts()
        .onAppear {
            if model.meshController.isAccountSheetPresented {
                activeSheet = .account
            } else if Self.shouldOpenServerEditor(for: model) {
                activeSheet = .serverEditor
            }
        }
        .onChange(of: activeSheet) { _, next in if let next { lastPresentedSheet = next } }
        .onChange(of: currentWindowTitle, initial: true) { _, title in onWindowTitleChange(title) }
        .onChange(of: model.meshController.isAccountSheetPresented, initial: true) { _, presented in
            if presented { activeSheet = .account }
            else if activeSheet == .account { activeSheet = nil }
        }
        .onChange(of: model.settingsPresentation.addServerRequestRevision) { _, _ in
            guard model.settingsPresentation.presentAddServer else { return }
            connectionSubTab = .auth
            activeSheet = .serverEditor
        }
        .onChange(of: model.selectedID) { oldID, newID in
            guard newID == nil else { return }
            if model.settingsPresentation.suppressAutoEditorAfterDelete {
                // Deleting the last server lands calmly on the empty fleet state.
                model.settingsPresentation.suppressAutoEditorAfterDelete = false
                model.settingsPresentation.presentAddServer = false
                if activeSheet == .serverEditor { activeSheet = nil }
                return
            }
            if oldID != nil || model.settingsPresentation.presentAddServer || model.pendingPeerNodeIDForNewServer != nil {
                connectionSubTab = .auth
                model.settingsPresentation.presentAddServer = true
                model.settingsPresentation.addServerRequestRevision &+= 1
                activeSheet = .serverEditor
            }
        }
        .onChange(of: model.settingsResourceTarget, initial: true) { _, target in
            guard case .server(let id) = target else { return }
            model.settingsResourceTarget = nil
            guard model.servers.contains(where: { $0.id == id }) else { return }
            connectionSubTab = .auth
            openServerEditor(id)
        }
        .onChange(of: model.pendingPeerNodeIDForNewServer) { _, peerID in
            guard peerID != nil else { return }
            connectionSubTab = .auth
            model.settingsPresentation.suppressAutoEditorAfterDelete = false
            model.settingsPresentation.presentAddServer = true
            model.settingsPresentation.addServerRequestRevision &+= 1
            activeSheet = .serverEditor
        }
        .onChange(of: model.settingsRoute) { _, newRoute in
            model.persistLastSettingsPane()
            if newRoute == .hostPanel {
                activeSheet = .serverEditor
            } else if newRoute != .connection, activeSheet != .account {
                model.settingsPresentation.presentAddServer = false
                activeSheet = nil
            }
        }
        .onChange(of: model.globalSettingsPage) { _, _ in
            if model.settingsRoute == .global { model.persistLastSettingsPane() }
        }
        .alert(
            pendingConfirmation?.title ?? "",
            isPresented: confirmationBinding(enabled: activeSheet != .serverEditor),
            presenting: pendingConfirmation
        ) { confirmationActions(for: $0) } message: { Text($0.message) }
    }

    @ViewBuilder
    private var detailStage: some View {
        switch model.settingsRoute {
        case .identities: SSHIdentitiesView(model: model)
        case .mesh: MeshNetworkView(model: model, mesh: model.meshController)
        case .channels: SSHJumpChannelsView(model: model)
        case .global: GlobalSettingsView(model: model)
        case .connection, .hostPanel:
            ServerFleetWorkspaceView(
                model: model, onAddServer: addServer,
                onImportSSHConfig: { activeSheet = .sshConfigImport },
                onEditServer: openServerEditor,
                onReviewHostKey: { id in connectionSubTab = .auth; openServerEditor(id) },
                onRequestResetTrust: { s in model.selectServer(s.id); pendingConfirmation = .resetHostTrust(s) },
                onRequestForgetCredentials: { s in model.selectServer(s.id); pendingConfirmation = .forgetCredentials(s) },
                onRequestDeleteServer: { pendingConfirmation = .delete($0) }
            )
        }
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .account:
            SidebarAccountModalSheet(
                model: model,
                mesh: model.meshController,
                onClose: { model.meshController.dismissAccountSheet(); activeSheet = nil }
            )
            .frame(width: accountSheetWidth)
            .fixedSize(horizontal: true, vertical: true)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .presentationBackground(.clear)

        case .serverEditor:
            ServerEditorSheet(
                model: model,
                connectionSubTab: $connectionSubTab,
                addServerResetRevision: model.settingsPresentation.addServerRequestRevision,
                embeddedInSystemSheet: true,
                onClose: closeServerEditor,
                onSaved: {
                    didDismissAfterSave = true
                    model.settingsPresentation.presentAddServer = false
                    activeSheet = nil
                },
                onRequestResetTrust: { pendingConfirmation = .resetHostTrust($0) },
                onRequestForgetCredentials: { pendingConfirmation = .forgetCredentials($0) },
                onRequestDeleteServer: { pendingConfirmation = .delete($0) }
            )
            .presentationBackground(.clear)
            .alert(
                pendingConfirmation?.title ?? "",
                isPresented: confirmationBinding(enabled: true),
                presenting: pendingConfirmation
            ) { confirmationActions(for: $0) } message: { Text($0.message) }

        case .sshConfigImport:
            SSHConfigImportSheet(model: model, onClose: { activeSheet = nil })
                .frame(width: 560)
                .fixedSize(horizontal: true, vertical: true)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .presentationBackground(.clear)
        }
    }

    private func confirmationBinding(enabled: Bool) -> Binding<Bool> {
        Binding(
            get: { enabled && pendingConfirmation != nil },
            set: { if !$0 { pendingConfirmation = nil } }
        )
    }

    @ViewBuilder
    private func confirmationActions(for item: PendingConfirmation) -> some View {
        Button("取消", role: .cancel) { pendingConfirmation = nil }
        Button(item.actionTitle, role: .destructive) {
            pendingConfirmation = nil
            switch item {
            case .delete(let target):
                model.settingsPresentation.presentAddServer = false
                if model.servers.count <= 1 { model.settingsPresentation.suppressAutoEditorAfterDelete = true }
                activeSheet = nil
                model.delete(server: target)
            case .forgetCredentials(let target):
                model.forgetCredentials?(target)
            case .resetHostTrust(let target):
                model.resetHostTrust(for: target)
            }
        }
    }

    private func handleSheetDismiss() {
        let dismissed = lastPresentedSheet
        lastPresentedSheet = nil
        if dismissed == .account, model.meshController.isAccountSheetPresented {
            model.meshController.dismissAccountSheet()
        } else if dismissed == .serverEditor {
            let saved = didDismissAfterSave
            didDismissAfterSave = false
            model.settingsPresentation.presentAddServer = false
            if !saved, !model.isUpdatingServers, model.selectedID == nil, let first = model.servers.first?.id {
                model.selectServer(first)
            }
        }
    }

    private func dismissForNavigation() {
        model.settingsPresentation.presentAddServer = false
        activeSheet = nil
    }

    private func openServerEditor(_ id: UUID) {
        model.settingsPresentation.presentAddServer = false
        model.settingsPresentation.suppressAutoEditorAfterDelete = false
        model.selectServer(id)
        activeSheet = .serverEditor
    }

    private func closeServerEditor() {
        didDismissAfterSave = false
        model.settingsPresentation.presentAddServer = false
        activeSheet = nil
        if model.selectedID == nil, let first = model.servers.first?.id { model.selectServer(first) }
    }

    private func addServer() {
        connectionSubTab = .auth
        model.requestAddServerSheet()
        activeSheet = .serverEditor
    }
}
