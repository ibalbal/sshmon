import AppKit
import SSHMonCore
import SwiftUI

/// Calm prompt shown inside a `Bot` stage before its first terminal session is spawned.
struct WorkbenchBotEmptyCanvasView: View {
    let bot: WorkbenchBot
    let targetNodeNames: [String]
    let onFocusComposer: () -> Void
    let onOpenFirstTerminal: () -> Void

    private var targetsLine: String {
        if targetNodeNames.isEmpty { return "目标节点：This Mac" }
        return "目标节点：" + targetNodeNames.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 14) {
            PixelSpriteView(
                spriteID: bot.spriteID,
                pose: bot.spritePose,
                size: 36,
                isDecorative: false
            )

            VStack(spacing: 4) {
                Text(verbatim: bot.name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: bot.goal.isEmpty ? "在下方输入一句话指令，Bot 会自动在目标机器启动终端并执行。" : bot.goal)
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Text(verbatim: targetsLine)
                    .font(.system(size: 11))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .padding(.top, 2)
            }

            HStack(spacing: 8) {
                Button("输入指令 (⌘K)", action: onFocusComposer)
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.mint)
                    .controlSize(.small)

                Button("立即打开终端", action: onOpenFirstTerminal)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AirTTYPalette.Surface.canvas)
    }
}

/// Slim 1-line inline reconnect banner for disconnected or failed terminal sessions
/// (replaces the retired multi-AI landing wall).
struct WorkbenchTerminalInlineReconnectBanner: View {
    let message: String
    let isError: Bool
    let command: MacSessionCommand

    private var tint: Color { isError ? MonitorColor.coral : MonitorColor.copper }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "bolt.slash")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
            Text(verbatim: message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button(command.title, action: command.perform)
                .font(.system(size: 11, weight: .semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(tint.opacity(0.09))
        .overlay(alignment: .bottom) {
            tint.opacity(0.28).frame(height: 0.75)
        }
    }
}

/// Ultra-calm minimal empty terminal stage when 0 sessions are open on the selected node
/// (e.g., right after closing the last tab with `⌘W`). Zero pixel sprites, zero multi-AI preset wall!
struct WorkbenchPureTerminalEmptyView: View {
    let node: WorkbenchNodeItem
    let onOpenTerminal: () -> Void

    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: node.nodeSymbolName)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                .accessibilityHidden(true)

            Text(verbatim: node.name)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MonitorColor.text)

            Text(verbatim: node.landingSubtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.secondary)

            Button(action: onOpenTerminal) {
                Text(node.isLocal ? "新建本地终端  ⌘T" : "连接终端  ⌘T")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                    .padding(.horizontal, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .controlSize(.regular)
            .padding(.top, 2)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AirTTYPalette.Surface.canvas)
    }
}

/// Compact native macOS sheet for renaming an existing `WorkbenchBot`.
struct WorkbenchBotRenameSheet: View {
    let initialName: String
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var name: String

    init(initialName: String, onCancel: @escaping () -> Void, onSave: @escaping (String) -> Void) {
        self.initialName = initialName
        self.onCancel = onCancel
        self.onSave = onSave
        self._name = State(initialValue: initialName)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名 Bot")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MonitorColor.text)

            TextField("输入简洁的任务或 Bot 名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if !trimmed.isEmpty { onSave(trimmed) }
                }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    if !trimmed.isEmpty { onSave(trimmed) }
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 320)
    }
}

/// Compact native popover showing the Bot's completion acceptance receipt.
struct WorkbenchBotAcceptancePopover: View {
    let bot: WorkbenchBot
    let summary: TaskCompletionSummary
    let onOpenDiff: () -> Void
    let onArchive: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: summary.testsPassed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(summary.testsPassed ? MonitorColor.mint : MonitorColor.copper)
                Text(verbatim: bot.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Spacer()
                Text(summary.testsPassed ? "测试通过" : "待人工复核")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(summary.testsPassed ? MonitorColor.mint : MonitorColor.copper)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (summary.testsPassed ? MonitorColor.mint : MonitorColor.copper).opacity(0.14),
                        in: Capsule()
                    )
            }

            Text(verbatim: summary.summary)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let files = summary.changedFiles, !files.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("变更文件 (\(files.count))")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    ForEach(files.prefix(6), id: \.self) { file in
                        Text(verbatim: file)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if files.count > 6 {
                        Text("以及另外 \(files.count - 6) 个文件…")
                            .font(.system(size: 10))
                            .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            HStack(spacing: 8) {
                Spacer()
                Button("看 Diff", action: onOpenDiff)
                    .controlSize(.small)
                Button("归档", action: onArchive)
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.mint)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 320)
    }
}

/// Compact native macOS sheet for updating a `WorkbenchBot`'s primary node working directory.
struct WorkbenchBotDirectorySheet: View {
    let nodeName: String
    let isLocalNode: Bool
    let initialDirectory: String
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var directory: String

    init(
        nodeName: String,
        isLocalNode: Bool,
        initialDirectory: String,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self.nodeName = nodeName
        self.isLocalNode = isLocalNode
        self.initialDirectory = initialDirectory
        self.onCancel = onCancel
        self.onSave = onSave
        self._directory = State(initialValue: initialDirectory)
    }

    private var trimmed: String { directory.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("切换主节点工作目录")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: "主节点：\(nodeName)")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
            }

            HStack(spacing: 8) {
                TextField("~ 或 /path/to/workspace", text: $directory)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit { onSave(trimmed.isEmpty ? "~" : trimmed) }
                if isLocalNode {
                    Button("选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            let home = FileManager.default.homeDirectoryForCurrentUser.path
                            directory = url.path.hasPrefix(home + "/")
                                ? "~/" + url.path.dropFirst(home.count + 1)
                                : (url.path == home ? "~" : url.path)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel).keyboardShortcut(.cancelAction)
                Button("保存") { onSave(trimmed.isEmpty ? "~" : trimmed) }
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.mint)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}
