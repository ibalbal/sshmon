import SSHMonCore
import SwiftUI

/// Compact `26pt` strip rendered above a Bot-owned child CLI Metal PTY (both full-stage and split pane).
/// Provides instant return to main `对话`, one-click sanitized sync back to main `对话`, and promote/detach.
struct WorkbenchBotSubTerminalBar: View {
    let nodeName: String
    let isLocalNode: Bool
    let engineName: String?
    let workingDirectory: String
    let isSplitPane: Bool
    let onReturnToConversation: () -> Void
    let onSyncOutputToConversation: () async -> Bool
    let onPromoteToStandalone: () -> Void

    @State private var syncedRecently = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onReturnToConversation) {
                HStack(spacing: 3) {
                    Image(systemName: isSplitPane ? "xmark" : "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text(isSplitPane ? "关闭分屏" : "返回主对话")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(MonitorColor.mint)
                .padding(.horizontal, 6)
                .frame(height: 20)
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minHeight: 20))
            .help(isSplitPane ? "收起右侧子终端分屏" : "返回 Bot 统一主对话")

            AirTTYPalette.Border.divider.frame(width: 1, height: 12)

            HStack(spacing: 5) {
                Image(systemName: isLocalNode ? "laptopcomputer" : "server.rack")
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary)
                Text(verbatim: nodeName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                if let engineName, !engineName.isEmpty {
                    Text(verbatim: engineName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 5)
                        .frame(height: 17)
                        .background(AirTTYPalette.Surface.subtleFill, in: Capsule())
                }
                Text(verbatim: workingDirectory)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Task { @MainActor in
                    if await onSyncOutputToConversation() {
                        syncedRecently = true
                        do {
                            try await Task.sleep(for: .seconds(1.6))
                        } catch {
                            return
                        }
                        syncedRecently = false
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: syncedRecently ? "checkmark" : "arrow.up.doc")
                        .font(.system(size: 10, weight: .semibold))
                    Text(syncedRecently ? "已同步到对话" : "同步输出到主对话")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(syncedRecently ? MonitorColor.mint : MonitorColor.text)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(
                    (syncedRecently ? MonitorColor.mint.opacity(0.14) : AirTTYPalette.Surface.subtleFill),
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(
                            syncedRecently ? MonitorColor.mint.opacity(0.45) : AirTTYPalette.Border.card,
                            lineWidth: 0.6
                        )
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("抓取最近脱敏输出并作为子任务卡片同步到主对话")

            Button(action: onPromoteToStandalone) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10, weight: .medium))
                    Text("转独立终端")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 6)
                .frame(height: 20)
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minHeight: 20))
            .fixedSize()
            .help("将此终端拆出到侧栏「终端」区独立管理")
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(AirTTYPalette.Surface.headerBar)
        .overlay(alignment: .bottom) {
            AirTTYPalette.Border.divider.frame(height: 0.75)
        }
    }
}
