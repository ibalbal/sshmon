import SwiftUI

struct ServerEditorFooterBar: View {
    var model: AppModel
    let editingExisting: Bool
    let isSelectedServerOnline: Bool
    let isDraftDirty: Bool
    let busy: Bool
    let validation: String?
    let saveFeedback: ConnectionSaveFeedback
    let creationStep: SettingsCreationStep
    let canContinue: Bool
    let onCancel: () -> Void
    let onStepChange: (SettingsCreationStep) -> Void
    let onSaveOnly: () -> Void
    let onSaveAndConnect: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var primarySaveCTATitle: LocalizedStringKey {
        if isSelectedServerOnline { return "保存并重连" }
        return editingExisting ? "保存并监控" : "添加并监控"
    }

    var body: some View {
        if editingExisting {
            inspectorFooter
        } else {
            SettingsCreationActions(
                step: creationStep, canContinue: canContinue, busy: busy, validation: validation,
                onCancel: onCancel, onBack: { onStepChange(.setup) }, onContinue: { onStepChange(.finish) }
            ) {
                Button("仅保存", action: onSaveOnly)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(busy)
                Button("添加并监控", action: onSaveAndConnect)
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }
    }

    private var inspectorFooter: some View {
        VStack(spacing: 0) {
            if let validation {
                SettingsFormValidation(message: validation)
            }

            SettingsFooterBar {
                statusIndicator
                    .frame(maxWidth: .infinity, alignment: .leading)

                if model.connecting || model.isMonitoring {
                    Button(model.isMonitoring ? "断开" : "取消") {
                        model.disconnect()
                    }
                    .controlSize(.regular)
                    .fixedSize()
                }

                Button("保存", action: onSaveOnly)
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .keyboardShortcut("s", modifiers: .command)
                    .fixedSize()
                    .disabled(busy)

                Button(primarySaveCTATitle, action: onSaveAndConnect)
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                    .disabled(busy)
            }
        }
    }

    private var statusIndicator: some View {
        HStack(spacing: 6) {
            if editingExisting && isDraftDirty {
                Circle()
                    .fill(MonitorColor.copper)
                    .frame(width: 6, height: 6)
                Text("未保存更改")
                    .foregroundStyle(MonitorColor.copper)
            } else if model.connecting {
                ProgressView().controlSize(.small)
                Text("正在建立会话…")
                    .foregroundStyle(MonitorColor.secondary)
            } else if case .saving = saveFeedback {
                ProgressView().controlSize(.small)
                Text("正在保存…")
                    .foregroundStyle(MonitorColor.secondary)
            } else if case .saved = saveFeedback {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(MonitorColor.mint)
                Text("配置已保存")
                    .foregroundStyle(MonitorColor.mint)
            } else if editingExisting {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(MonitorColor.mint)
                Text("钥匙串已保护")
                    .foregroundStyle(MonitorColor.secondary)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .lineLimit(1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: saveFeedback)
    }
}
