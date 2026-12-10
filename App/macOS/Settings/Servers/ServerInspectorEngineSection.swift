import SwiftUI
import SSHMonCore
import SSHMonShared

enum AirTTYEngineInspection: Equatable {
    case needsTarget
    case checking
    case evaluated(AirTTYEngineOptions)
    case failed(String)

    var options: AirTTYEngineOptions? {
        guard case let .evaluated(options) = self else { return nil }
        return options
    }

    var disabledChoices: Set<AirTTYEnginePreference> {
        guard let options else { return Set(AirTTYEnginePreference.allCases) }
        var disabled: Set<AirTTYEnginePreference> = []
        if !options.sshcore.available { disabled.insert(.sshcore) }
        if !options.openssh.available { disabled.insert(.openssh) }
        if let engine = options.auto.engine {
            switch engine {
            case .sshcore where !options.sshcore.available, .openssh where !options.openssh.available:
                disabled.insert(.auto)
            default:
                break
            }
        } else {
            disabled.insert(.auto)
        }
        return disabled
    }

    var keyDeploymentUnavailableReason: AirTTYEngineReason? {
        options?.auto.reasons.first { $0 == .meshPeer }
    }
}

extension AirTTYEngineReason {
    func settingsDescription(languageCode: String? = nil) -> String {
        let key = switch self {
        case .proxyJump: "SSH 配置使用未托管的 ProxyJump"
        case .fido2: "FIDO2 密钥"
        case .gssapi: "GSSAPI 认证"
        case .pkcs11: "PKCS#11 安全设备"
        case .proxyCommand: "当前平台无法执行 ProxyCommand"
        case .platformUnsupported: "当前平台不支持系统 OpenSSH"
        case .meshPeer: "Mesh 设备直连使用原生组网引擎"
        }
        return L10n.tr(key, languageCode: languageCode)
    }

    var keyDeploymentFootnote: LocalizedStringKey? {
        switch self {
        case .meshPeer: "组网本机直连模式无需部署 SSH 公钥。"
        default: nil
        }
    }
}

struct ServerInspectorEngineSection: View {
    @Binding var draft: ServerDefinition
    let inspection: AirTTYEngineInspection

    var body: some View {
        SettingsInspectorGroup("SSH 连接引擎") {
            SettingsSegmentedBar(
                options: [
                    (label: "自动（推荐）", value: AirTTYEnginePreference.auto),
                    (label: "内置", value: AirTTYEnginePreference.sshcore),
                    (label: "系统 OpenSSH", value: AirTTYEnginePreference.openssh)
                ],
                selection: $draft.enginePreference,
                disabledOptions: inspection.disabledChoices
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("SSH 连接引擎"))

            feedback
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if draft.enginePreference == .openssh {
                Text("使用系统 OpenSSH 时，自动重连、Mesh 路由和延迟显示不可用。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if draft.jumpChannelID == nil && draft.peerNodeID == nil {
                SettingsCardDivider()

                SettingsInspectorRow("复用 ~/.ssh/config", subtitle: "按主机别名读取连接与认证配置") {
                    Toggle("复用 ~/.ssh/config", isOn: $draft.usesSSHConfig)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private var feedback: some View {
        switch inspection {
        case .needsTarget:
            Text("填写主机地址后可检查连接引擎。")
        case .checking:
            Text("正在检查连接引擎…")
        case .failed(let message):
            Text(verbatim: message)
        case .evaluated(let options):
            Text(verbatim: automaticSummary(options.auto))
            if !options.sshcore.available {
                Text(verbatim: unavailableSummary("内置", options.sshcore.reasons))
            }
            if !options.openssh.available {
                Text(verbatim: unavailableSummary("系统 OpenSSH", options.openssh.reasons))
            }
        }
    }

    private func automaticSummary(_ automatic: AirTTYEngineOptions.Automatic) -> String {
        let reasons = automatic.reasons.map { $0.settingsDescription() }.joined(separator: L10n.tr("、"))
        guard let engine = automatic.engine, !inspection.disabledChoices.contains(.auto) else {
            return reasons.isEmpty ? L10n.tr("自动选择不可用。") : L10n.format("自动选择不可用（%@）", reasons)
        }
        let name = engine.displayName(languageCode: L10n.resolvedLanguageCode)
        return reasons.isEmpty ? L10n.format("自动选择：%@", name) : L10n.format("自动选择：%@（原因：%@）", name, reasons)
    }

    private func unavailableSummary(_ engineKey: String, _ reasons: [AirTTYEngineReason]) -> String {
        let name = L10n.tr(engineKey)
        let details = reasons.map { $0.settingsDescription() }.joined(separator: L10n.tr("、"))
        return details.isEmpty ? L10n.format("%@不可用。", name) : L10n.format("%@不可用（%@）", name, details)
    }
}
