import AppKit
import SwiftUI
import SSHMonCore

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var confirmForgetCredentials = false
    @State private var confirmResetHostTrust = false
    @State private var pendingForgetServer: ServerDefinition?
    @State private var pendingTrustResetServer: ServerDefinition?
    @State private var pendingDeleteServer: ServerDefinition?
    @State private var editorPresented: Bool
    @State private var sshConfigImportPresented = false
    @State private var accountSheetPresented = false
    @State private var creationPresented = false
    @State private var connectionSubTab: ConnectionSubTab = .auth
    @State private var addServerResetRevision = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
        let shouldOpenInitially = (
            model.settingsRoute == .connection
            && model.selectedServer == nil
            && (!model.servers.isEmpty || model.pendingPeerNodeIDForNewServer != nil)
        ) || model.settingsRoute == .hostPanel
        _editorPresented = State(initialValue: shouldOpenInitially)
    }

    private var onlineCount: Int { ServerFleetStatus.onlineCount(in: model) }
    private var attentionCount: Int { ServerFleetStatus.attentionCount(in: model) }
    private var isAccountModalVisible: Bool {
        accountSheetPresented || model.meshController.isAccountSheetPresented
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                SettingsSidebarView(
                    model: model,
                    onlineCount: onlineCount,
                    attentionCount: attentionCount,
                    onSelectFleet: {
                        connectionSubTab = .auth
                        editorPresented = false
                        if let targetID = model.selectedID ?? model.servers.first?.id {
                            model.selectServer(targetID)
                        } else {
                            model.settingsRoute = .connection
                        }
                    },
                    onSelectRoute: { route in
                        editorPresented = false
                        model.settingsRoute = route
                    },
                    onSelectGlobalPage: { page in
                        editorPresented = false
                        model.showGlobalSettings(page: page)
                    },
                    onOpenAccount: {
                        accountSheetPresented = true
                        model.meshController.presentAccountSheet()
                    }
                )
                .disabled(creationPresented)
                .accessibilityHidden(creationPresented)
                Rectangle().fill(SettingsPalette.divider).frame(width: 1)
                Group {
                    if model.settingsRoute == .identities {
                        SSHIdentitiesView(model: model)
                    } else if model.settingsRoute == .mesh {
                        MeshNetworkView(model: model, mesh: model.meshController)
                    } else if model.settingsRoute == .channels {
                        SSHJumpChannelsView(model: model)
                    } else if model.settingsRoute == .global {
                        GlobalSettingsView(model: model)
                    } else {
                        fleetWorkspaceStage
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SettingsPalette.canvas)
            }

            if isAccountModalVisible {
                SidebarAccountModalSheet(
                    model: model,
                    mesh: model.meshController,
                    onClose: {
                        accountSheetPresented = false
                        model.meshController.dismissAccountSheet()
                    }
                )
                .transition(.opacity)
            }
        }
        .onPreferenceChange(SettingsCreationPresentedKey.self) { creationPresented = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isAccountModalVisible)
        .frame(minWidth: 780, minHeight: 560)
        .foregroundStyle(MonitorColor.text)
        .tint(MonitorColor.mint)
        .preferredColorScheme(model.appAppearance.colorScheme)
        .onAppear {
            if model.pendingPeerNodeIDForNewServer != nil || model.settingsRoute == .hostPanel || (model.selectedID == nil && !model.servers.isEmpty) {
                editorPresented = true
            }
        }
        .onChange(of: model.selectedID) { _, newID in
            if newID == nil {
                // Only auto-open the Add Server sheet when triggered intentionally on a
                // non-empty fleet (e.g. StatusBar/Dock "Add Server") or via peer pairing —
                // never after deleting the last server when `model.servers` becomes empty.
                editorPresented = !model.servers.isEmpty || model.pendingPeerNodeIDForNewServer != nil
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
            if peerID != nil {
                connectionSubTab = .auth
                editorPresented = true
            }
        }
        .onChange(of: model.settingsRoute) { _, newRoute in
            if newRoute == .hostPanel {
                editorPresented = true
            } else if newRoute != .connection {
                editorPresented = false
            }
        }
        .alert("删除服务器「\(cleanLabel(pendingDeleteServer?.displayName ?? ""))」？", isPresented: Binding(
            get: { pendingDeleteServer != nil },
            set: { if !$0 { pendingDeleteServer = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDeleteServer = nil }
            Button("删除", role: .destructive) {
                guard let target = pendingDeleteServer else { return }
                pendingDeleteServer = nil
                editorPresented = false
                model.delete(server: target)
            }
        } message: {
            Text("将断开当前会话，并永久移除该服务器配置、钥匙串凭据与本地脱敏监控快照。")
        }
        .alert("清除此连接保存的凭据？", isPresented: $confirmForgetCredentials) {
            Button("取消", role: .cancel) { pendingForgetServer = nil }
            Button("清除", role: .destructive) {
                if let target = pendingForgetServer ?? model.selectedServer {
                    pendingForgetServer = nil
                    model.forgetCredentials?(target)
                }
            }
        } message: {
            Text("将断开此连接并删除 App 为它保存的钥匙串凭据。下次连接需要重新认证。")
        }
        .alert("清除旧主机指纹并重新核对？", isPresented: $confirmResetHostTrust) {
            Button("取消", role: .cancel) { pendingTrustResetServer = nil }
            Button("清除旧指纹", role: .destructive) {
                if let target = pendingTrustResetServer ?? model.selectedServer {
                    pendingTrustResetServer = nil
                    model.resetHostTrust(for: target)
                }
            }
        } message: {
            Text("仅在你确认服务器已重装系统或正常更换了 SSH 主机密钥时执行。清除后下次连接会弹出新 SHA256 指纹供你核对确认。")
        }
    }

    private var fleetWorkspaceStage: some View {
        ZStack {
            ServerFleetWorkspaceView(
                model: model,
                onAddServer: addServer,
                onImportSSHConfig: { sshConfigImportPresented = true },
                onEditServer: openServerEditor,
                onReviewHostKey: { id in
                    connectionSubTab = .auth
                    openServerEditor(id)
                },
                onRequestResetTrust: { server in
                    model.selectServer(server.id)
                    pendingTrustResetServer = server
                    confirmResetHostTrust = true
                },
                onRequestForgetCredentials: { server in
                    model.selectServer(server.id)
                    pendingForgetServer = server
                    confirmForgetCredentials = true
                },
                onRequestDeleteServer: { server in
                    pendingDeleteServer = server
                }
            )
            .disabled(editorPresented || sshConfigImportPresented)
            .accessibilityHidden(editorPresented || sshConfigImportPresented)

            if editorPresented {
                ServerEditorSheet(
                    model: model,
                    connectionSubTab: $connectionSubTab,
                    addServerResetRevision: addServerResetRevision,
                    onClose: closeServerEditor,
                    onSaved: { editorPresented = false },
                    onRequestResetTrust: { server in
                        pendingTrustResetServer = server
                        confirmResetHostTrust = true
                    },
                    onRequestForgetCredentials: { server in
                        pendingForgetServer = server
                        confirmForgetCredentials = true
                    },
                    onRequestDeleteServer: { server in
                        pendingDeleteServer = server
                    }
                )
                .transition(.opacity)
            }

            if sshConfigImportPresented {
                SSHConfigImportSheet(
                    model: model,
                    onClose: { sshConfigImportPresented = false }
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: sshConfigImportPresented)
    }

    private func openServerEditor(_ id: UUID) {
        model.selectServer(id)
        editorPresented = true
    }

    private func closeServerEditor() {
        editorPresented = false
        if model.selectedID == nil, let first = model.servers.first?.id {
            model.selectServer(first)
            editorPresented = false
        }
    }

    private func addServer() {
        connectionSubTab = .auth
        model.selectServer(nil)
        addServerResetRevision &+= 1
        editorPresented = true
    }
}
