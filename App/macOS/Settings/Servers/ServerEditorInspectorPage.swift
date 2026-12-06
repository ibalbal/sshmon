import SwiftUI
import SSHMonCore

struct ServerEditorInspectorPage<Connection: View>: View {
    let model: AppModel
    @Binding var tab: InspectorTab
    let draft: ServerDefinition
    let busy: Bool
    let hasTypedPassword: Bool
    let onRequestResetTrust: (ServerDefinition) -> Void
    let onRequestForgetCredentials: (ServerDefinition) -> Void
    let onRequestDeleteServer: (ServerDefinition) -> Void
    @ViewBuilder var connection: Connection

    var body: some View {
        SettingsSegmentedBar(
            options: [
                (label: "连接与认证", value: InspectorTab.connection),
                (label: "单机面板", value: InspectorTab.panel),
                (label: "安全与诊断", value: InspectorTab.security)
            ],
            selection: $tab
        )

        switch tab {
        case .connection:
            connection
        case .panel:
            ServerInspectorPanelSection(model: model)
        case .security:
            VStack(alignment: .leading, spacing: 12) {
                if model.hostKeyChanged && !draft.isPeerSelfHost {
                    ServerHostKeyChangedBannerCard(draft: draft, busy: busy, onRequestResetTrust: onRequestResetTrust)
                }
                ServerInspectorSecuritySection(
                    model: model, draft: draft, editingExisting: true, busy: busy, hasTypedPassword: hasTypedPassword,
                    onRequestResetTrust: onRequestResetTrust, onRequestForgetCredentials: onRequestForgetCredentials,
                    onRequestDeleteServer: onRequestDeleteServer
                )
            }
        }
    }
}

struct ServerCreationDiagnostics: View {
    let model: AppModel
    let draft: ServerDefinition
    let password: String
    let passphrase: String
    let onEditMiddleHop: (() -> Void)?

    var body: some View {
        DisclosureGroup("测试与诊断") {
            ServerLinkTopologySection(model: model, draft: draft, password: password, passphrase: passphrase, onEditMiddleHop: onEditMiddleHop)
                .padding(.top, 10)
        }
        .font(.body)
    }
}
