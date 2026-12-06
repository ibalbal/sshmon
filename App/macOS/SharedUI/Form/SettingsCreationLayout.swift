import SwiftUI

enum SettingsCreationLayout: Equatable {
    case inspector
    case form

    var isForm: Bool { self == .form }
}

extension EnvironmentValues {
    @Entry var settingsCreationLayout: SettingsCreationLayout = .inspector
}

struct SettingsCreationPresentedKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

enum SettingsCreationStep: Hashable {
    case setup
    case finish
}

struct SettingsCreationProgress: View {
    let first: LocalizedStringKey
    let second: LocalizedStringKey
    let step: SettingsCreationStep

    var body: some View {
        HStack(spacing: 12) {
            item(first, number: "1", active: step == .setup, complete: step == .finish)
            Rectangle().fill(SettingsPalette.divider).frame(width: 20, height: 1)
                .accessibilityHidden(true)
            item(second, number: "2", active: step == .finish, complete: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func item(_ title: LocalizedStringKey, number: String, active: Bool, complete: Bool) -> some View {
        HStack(spacing: 7) {
            Group {
                if complete {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                } else {
                    Text(number).font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
            .frame(width: 22, height: 22)
            .foregroundStyle(active ? SettingsPalette.onAccent : Color.primary)
            .background(active ? MonitorColor.mint : SettingsPalette.subtleFill, in: Circle())
            .accessibilityHidden(true)

            Text(title)
                .font(.subheadline.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? Color.primary : Color.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct SettingsCreationActions<Actions: View>: View {
    let step: SettingsCreationStep
    let canContinue: Bool
    let busy: Bool
    let validation: String?
    let onCancel: () -> Void
    let onBack: () -> Void
    let onContinue: () -> Void
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            if let validation { SettingsFormValidation(message: validation) }
            SettingsFooterBar {
                Button("取消", action: onCancel)
                    .disabled(busy)
                Spacer(minLength: 8)
                if step == .finish {
                    Button("上一步", action: onBack)
                        .disabled(busy)
                    actions
                } else {
                    Button("继续", action: onContinue)
                        .buttonStyle(SettingsPrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || !canContinue)
                }
            }
            .controlSize(.regular)
        }
    }
}

struct SettingsConnectionReceipt: View {
    let host: String
    let port: Int
    var hop: String?
    let symbol: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 34, height: 34)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(endpoint)
                    .font(.system(.body, design: .monospaced, weight: .semibold))
                    .lineLimit(2)
                    .textSelection(.enabled)
                if let hop {
                    Label(hop, systemImage: "arrow.turn.down.right")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(SettingsPalette.cardBorder) }
    }

    private var endpoint: String {
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(address):\(port)"
    }
}

enum SettingsConnectionEndpointIssue: Equatable {
    case host
    case port

    init?(host: String, port: Int, requiresHost: Bool = true) {
        if requiresHost && (host.isEmpty || host.hasPrefix("-") || host.contains(where: { $0.isWhitespace || $0 == "\0" })) {
            self = .host
        } else if !(1...65535).contains(port) {
            self = .port
        } else {
            return nil
        }
    }

    var message: String {
        switch self {
        case .host: return "请输入有效的主机地址。"
        case .port: return "端口应为 1–65535。"
        }
    }
}

struct SettingsFormValidation: View {
    let message: String

    var body: some View {
        Label {
            Text(LocalizedStringKey(message))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
                .accessibilityHidden(true)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(MonitorColor.copper)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(MonitorColor.copper.opacity(0.08))
    }
}
