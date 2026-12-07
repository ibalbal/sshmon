import SwiftUI

struct ServerEditorFooterBar: View {
    var model: AppModel
    let editingExisting: Bool
    let isDraftDirty: Bool
    let busy: Bool
    let validation: String?
    let saveFeedback: ConnectionSaveFeedback
    let creationStep: SettingsCreationStep
    let canContinue: Bool
    let onCancel: () -> Void
    let onStepChange: (SettingsCreationStep) -> Void
    let onSaveOnly: () -> Void
    let onSaveAndOpenTerminal: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func primarySaveCTATitle(editingExisting: Bool) -> String {
        editingExisting ? "保存并打开终端" : "添加并打开终端"
    }

    private var primaryCTATitle: LocalizedStringKey {
        LocalizedStringKey(Self.primarySaveCTATitle(editingExisting: editingExisting))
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
                    .fixedSize()
                    .disabled(busy)
                primaryOpenTerminalButton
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
                    Button(model.isMonitoring ? "断开" : "取消连接") {
                        model.disconnect()
                    }
                    .controlSize(.regular)
                    .fixedSize()
                }

                Button("取消", action: onCancel)
                    .controlSize(.regular)
                    .fixedSize()
                    .disabled(busy)

                Button("仅保存", action: onSaveOnly)
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .keyboardShortcut("s", modifiers: .command)
                    .fixedSize()
                    .disabled(busy)

                primaryOpenTerminalButton
            }
        }
    }

    private var primaryOpenTerminalButton: some View {
        Button(action: onSaveAndOpenTerminal) {
            Text(primaryCTATitle)
                .fontWeight(.semibold)
                .foregroundStyle(AirTTYPalette.Ink.onAccent)
        }
        .buttonStyle(.borderedProminent)
        .tint(AirTTYPalette.Signal.mint)
        .controlSize(.regular)
        .keyboardShortcut(.defaultAction)
        .fixedSize()
        .disabled(busy)
    }

    private var statusIndicator: some View {
        HStack(spacing: 6) {
            if editingExisting && isDraftDirty {
                Circle()
                    .fill(AirTTYPalette.Signal.copper)
                    .frame(width: 6, height: 6)
                Text("未保存更改")
                    .foregroundStyle(AirTTYPalette.Signal.copper)
            } else if model.connecting {
                ProgressView().controlSize(.small)
                Text("正在建立会话…")
                    .foregroundStyle(AirTTYPalette.Ink.secondary)
            } else if case .saving = saveFeedback {
                ProgressView().controlSize(.small)
                Text("正在保存…")
                    .foregroundStyle(AirTTYPalette.Ink.secondary)
            } else if case .saved = saveFeedback {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(AirTTYPalette.Signal.mint)
                Text("配置已保存")
                    .foregroundStyle(AirTTYPalette.Signal.mint)
            } else if editingExisting {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(AirTTYPalette.Signal.mint)
                Text("钥匙串已保护")
                    .foregroundStyle(AirTTYPalette.Ink.secondary)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .lineLimit(1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: saveFeedback)
    }
}
