import SSHMonCore
import SwiftUI

/// Optional `36pt` inline bar in pure `终端` view (`hidden` by default; toggled via `⌘K` or pinned via `📌`).
/// Summons a new `Bot` scoped to the active terminal's node and working directory.
struct WorkbenchTerminalSummonBar: View {
    let nodeName: String
    let workingDirectory: String
    let isPinned: Bool
    let focusRevision: Int
    let onSummon: (String) -> Void
    let onTogglePin: () -> Void
    let onDismiss: () -> Void

    @State private var draft = ""
    @FocusState private var isFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private var canSubmit: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var contextLabel: String {
        let dir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.isEmpty ? nodeName : "\(nodeName) · \(dir)"
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
                .accessibilityHidden(true)

            TextField(
                "",
                text: $draft,
                prompt: Text("一句话召唤 Bot 接手当前目录… (⌘K)").foregroundStyle(AirTTYPalette.Ink.tertiary)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(MonitorColor.text)
            .focused($isFocused)
            .onSubmit(submit)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("召唤 Bot 接手当前目录")

            Text(verbatim: contextLabel)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 230, alignment: .trailing)

            Button(action: onTogglePin) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isPinned ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minWidth: 24, minHeight: 24))
            .help(isPinned ? "取消固定（恢复纯终端默认隐藏）" : "在纯终端底部常驻显示召唤栏")
            .accessibilityLabel(isPinned ? "取消固定召唤栏" : "固定召唤栏")

            Button(action: submit) {
                Text("召唤 ↩")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(canSubmit
                        ? (controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                        : AirTTYPalette.Ink.tertiary)
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(canSubmit ? MonitorColor.mint : AirTTYPalette.Surface.subtleFill)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .accessibilityLabel("召唤 Bot")

            if !isPinned {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minWidth: 22, minHeight: 22))
                .help("关闭召唤栏 (⌘K)")
                .accessibilityLabel("关闭召唤栏")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: WorkbenchLayoutMetrics.botInstructionBarHeight)
        .background(AirTTYPalette.Surface.headerBar)
        .overlay(alignment: .top) {
            AirTTYPalette.Border.divider.frame(height: 0.75)
        }
        .onAppear {
            if !isPinned { isFocused = true }
        }
        .onChange(of: focusRevision) { _, _ in
            isFocused = true
        }
    }

    private func submit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        draft = ""
        onSummon(trimmed)
    }
}
