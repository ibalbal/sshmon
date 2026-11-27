import SwiftUI

struct ServerEditorFooterBar: View {
    var model: AppModel
    let editingExisting: Bool
    let isSelectedServerOnline: Bool
    let isDraftDirty: Bool
    let busy: Bool
    let validation: String?
    let saveFeedback: ConnectionSaveFeedback
    let onSaveOnly: () -> Void
    let onSaveAndConnect: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var primarySaveCTATitle: LocalizedStringKey {
        if isSelectedServerOnline { return "保存并重连" }
        return editingExisting ? "保存并监控" : "添加并监控"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let validation {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.copper)
                    Text(validation)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MonitorColor.copper)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(MonitorColor.copper.opacity(0.09))
                .overlay(alignment: .top) {
                    Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1)
                }
            }

            HStack(spacing: 6) {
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
                    .controlSize(.regular)
                    .keyboardShortcut("s", modifiers: .command)
                    .fixedSize()
                    .disabled(busy)

                Button(primarySaveCTATitle, action: onSaveAndConnect)
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                    .disabled(busy)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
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
            } else {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(MonitorColor.mint)
                Text(editingExisting ? "钥匙串已保护" : "只读免代理")
                    .foregroundStyle(MonitorColor.secondary)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .lineLimit(1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: saveFeedback)
    }
}
