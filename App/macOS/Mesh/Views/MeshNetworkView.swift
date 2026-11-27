import AppKit
import SwiftUI
import SSHMonCore

struct MeshNetworkView: View {
    enum MeshTab: Hashable {
        case devices
        case policy
        case shares
    }

    var model: AppModel
    @Bindable var mesh: MeshDaemonController

    init(model: AppModel, mesh: MeshDaemonController) {
        self.model = model
        self.mesh = mesh
    }

    @State var tab: MeshTab = .devices
    @State var shareCreatorPresented = false
    @State var hoveredPeerID: String?

    // Auth form state
    @State var isRegisterMode = false
    @State var authUsername = ""
    @State var authPassword = ""
    @State var authDeviceName = MeshDaemonController.defaultDeviceName()

    // Self subnet custom rules draft
    @State var selfCustomRulesText = ""

    // Share creation form state
    @State var shareNote = ""
    @State var shareAllowMetrics = true
    @State var shareAllowPTY = false
    @State var shareSubnetMode: MeshSubnetMode = .none
    @State var shareSubnetRulesText = ""
    @State var shareMaxUses: Int = 1
    @State var shareExpiresInSeconds: Int64 = 86_400

    // Clipboard feedback & focus tracking
    @State var copiedToken: String?
    @FocusState var inlineRedeemFocused: Bool
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var activeShares: [MeshShareCodeInfo] {
        mesh.status.myShares.filter { $0.revokedAt == nil }
    }

    var activeGrants: [MeshShareGrantInfo] {
        mesh.status.receivedGrants.filter { $0.revokedAt == nil }
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "组网与协作") {
                    HStack(spacing: 6) {
                        if mesh.status.loggedIn {
                            Text(mesh.status.signalConnected ? "\(mesh.onlinePeerCount) 台节点在线" : "重连服务器中…")
                                .foregroundStyle(mesh.status.signalConnected ? MonitorColor.secondary : MonitorColor.copper)
                            Text("·")
                                .foregroundStyle(SettingsPalette.tertiaryText)
                            Text(mesh.status.selfNatType.displayTitle)
                                .foregroundStyle(SettingsPalette.tertiaryText)
                        } else {
                            Text("端到端加密直连  ·  无需公网 IP 或配置 SSH 服务（SSHD）")
                                .foregroundStyle(MonitorColor.secondary)
                        }
                    }
                    .font(.system(size: 12.5))
                } actions: {
                    HStack(spacing: 10) {
                        if mesh.isBusy {
                            ProgressView().controlSize(.small)
                        }
                        if mesh.status.loggedIn {
                            Button {
                                Task { await mesh.refreshPeers() }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11))
                                    Text("同步")
                                }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle())
                            .disabled(mesh.isBusy || model.isShuttingDown)

                            Button {
                                shareCreatorPresented = true
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("生成共享码")
                                }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle())
                            .disabled(mesh.isBusy)
                        }
                    }
                }

                // Quiet underline tabs
                HStack(spacing: 18) {
                    SettingsUnderlineTab(title: "设备节点 \(mesh.status.peers.count)", active: tab == .devices) {
                        tab = .devices
                    }
                    SettingsUnderlineTab(title: "本机授信策略", active: tab == .policy) {
                        tab = .policy
                    }
                    SettingsUnderlineTab(title: "共享与接入 \(activeShares.count + activeGrants.count)", active: tab == .shares) {
                        tab = .shares
                    }
                    Spacer()
                    if mesh.status.loggedIn {
                        Text("\(cleanLabel(mesh.status.user?.username ?? "已登录"))  ·  \(shortNodeID(mesh.status.selfNodeId))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                .padding(.bottom, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        bannerCalloutIfNeeded

                        switch tab {
                        case .devices:
                            devicesTabContent
                        case .policy:
                            policyTabContent
                        case .shares:
                            sharesTabContent
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }

            if shareCreatorPresented {
                shareCreatorSheet
                    .transition(.opacity)
            }

            if mesh.isTOTPModalPresented && mesh.totpChallengeOrigin != .sidebarAccountSheet {
                MeshTwoFactorModalSheet(
                    mesh: mesh,
                    username: mesh.pendingTOTPUsername.isEmpty ? authUsername : mesh.pendingTOTPUsername,
                    onSubmitCode: { code in
                        submitMeshTOTPCode(code)
                    },
                    onCancel: {
                        mesh.cancelTOTPChallenge()
                    }
                )
                .transition(.opacity)
            }
        }
        .background(SettingsPalette.canvas)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: shareCreatorPresented)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: mesh.isTOTPModalPresented)
        .onChange(of: mesh.status.loggedIn) { _, isLoggedIn in
            if isLoggedIn {
                authPassword = ""
            }
        }
        .onAppear {
            selfCustomRulesText = MeshSubnetPolicy.formatRules(mesh.status.selfPolicy.subnetPolicy.allowedRules)
            if !mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tab = .shares
            }
            mesh.setSettingsVisible(true)
        }
        .onDisappear {
            mesh.setSettingsVisible(false)
            authPassword = ""
        }
        .onChange(of: mesh.status.selfPolicy.subnetPolicy.allowedRules) { _, rules in
            selfCustomRulesText = MeshSubnetPolicy.formatRules(rules)
        }
        .onChange(of: mesh.redeemCodeInput) { _, nextValue in
            if !inlineRedeemFocused && !nextValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tab = .shares
            }
        }
        .task(id: copiedToken) {
            guard copiedToken != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedToken = nil
        }
    }

    @ViewBuilder
    var bannerCalloutIfNeeded: some View {
        if !mesh.bannerMessage.isEmpty {
            SettingsCallout(
                text: mesh.bannerMessage,
                icon: mesh.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle",
                tint: mesh.bannerIsError ? MonitorColor.copper : MonitorColor.secondary
            )
        }
    }

    func copyToClipboard(_ value: String, token: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) {
            copiedToken = token
        }
    }

    func shortNodeID(_ id: String) -> String {
        guard !id.isEmpty else { return "—" }
        return id.count > 16 ? String(id.prefix(14)) + "…" : id
    }

    func osLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "darwin", "macos": return "macOS"
        case "linux": return "Linux"
        case "windows": return "Windows"
        default: return raw.isEmpty ? "主机" : raw
        }
    }
}
