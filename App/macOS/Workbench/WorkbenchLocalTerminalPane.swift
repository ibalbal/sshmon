import SwiftUI

/// Native local `This Mac` terminal pane hosting the shared 120Hz Metal `SSHShellView`.
struct WorkbenchLocalTerminalPane: View {
    let activeSession: LocalPTYSession
    let allSessions: [WorkbenchSessionItem]
    let onSelectSession: (UUID) -> Void
    let onCloseSession: (UUID) -> Void
    let onNewSession: () -> Void
    let onRestartSession: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            SettingsPalette.divider.frame(height: 0.75)
            TerminalEmulator(view: activeSession.terminal)
                .id(activeSession.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(allSessions) { item in
                        tabChip(for: item)
                    }
                }
            }

            Button(action: onNewSession) {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 22, height: 22)
                    .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help("在 This Mac 新建会话 (⌘T)")

            Spacer(minLength: 6)

            Text(activeSession.directory)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 200, alignment: .trailing)

            Text("\(activeSession.columns)×\(activeSession.rows)")
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(SettingsPalette.tertiaryText)

            if !activeSession.isRunning && !activeSession.isScaffoldOnly {
                Button("重启", action: onRestartSession)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }

            Button {
                activeSession.clearScreen()
            } label: {
                Image(systemName: "eraser")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("清屏 (⌘K)")
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(SettingsPalette.toolbar)
    }

    private func tabChip(for item: WorkbenchSessionItem) -> some View {
        let selected = item.id == activeSession.id
        return HStack(spacing: 5) {
            Circle()
                .fill(item.isConnected ? MonitorColor.mint : SettingsPalette.tertiaryText)
                .frame(width: 6, height: 6)
            Text(item.title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(selected ? MonitorColor.text : MonitorColor.secondary)
                .lineLimit(1)
            if let agent = item.agentKind {
                Text(agent.shortName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 0.5)
                    .background(MonitorColor.mint.opacity(0.14), in: Capsule())
            }
            Button {
                onCloseSession(item.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minWidth: 20, minHeight: 20))
            .help("关闭会话")
            .accessibilityLabel("关闭会话 \(item.title)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            selected ? SettingsPalette.card : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onSelectSession(item.id) }
    }
}
