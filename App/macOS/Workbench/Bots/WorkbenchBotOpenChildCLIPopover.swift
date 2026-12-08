import SSHMonCore
import SwiftUI

/// Popover launched from `[ + 开子 CLI ]` inside `WorkbenchBotHeaderBar`.
/// Lets the user pick target node (primary or any remote host), CLI mode (`claude`..`opencode` or pure Shell),
/// working directory, optional `--resume` of the Bot's primary session, and optional first subtask prompt.
struct WorkbenchBotOpenChildCLIPopover: View {
    let bot: WorkbenchBot
    let nodes: [WorkbenchNodeItem]
    let detectedCLIsForNode: (UUID) -> [DetectedAgentCLI]
    let onProbeNode: (UUID) -> Void
    let onCancel: () -> Void
    let onLaunch: (OpenChildCLITerminalDraft) -> Void

    @State private var selectedNodeID: UUID
    @State private var selectedMode: String // concrete engine or "shell"
    @State private var workingDirectory: String
    @State private var initialPrompt = ""
    @State private var resumePrimaryRef: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    init(
        bot: WorkbenchBot,
        nodes: [WorkbenchNodeItem],
        detectedCLIsForNode: @escaping (UUID) -> [DetectedAgentCLI],
        onProbeNode: @escaping (UUID) -> Void,
        onCancel: @escaping () -> Void,
        onLaunch: @escaping (OpenChildCLITerminalDraft) -> Void
    ) {
        self.bot = bot
        self.nodes = nodes
        self.detectedCLIsForNode = detectedCLIsForNode
        self.onProbeNode = onProbeNode
        self.onCancel = onCancel
        self.onLaunch = onLaunch
        let defaultNode = nodes.contains(where: { $0.id == bot.primaryNodeID })
            ? bot.primaryNodeID
            : (nodes.first?.id ?? WorkbenchNodeItem.localMacNodeID)
        let defaultEngine = bot.activeEngine == "auto" ? "claude" : bot.activeEngine
        self._selectedNodeID = State(initialValue: defaultNode)
        self._selectedMode = State(initialValue: defaultEngine)
        self._workingDirectory = State(initialValue: bot.workingDirectory)
        self._resumePrimaryRef = State(initialValue: bot.primaryCLISessionRef != nil)
    }

    private var detectedCLIs: [DetectedAgentCLI] { detectedCLIsForNode(selectedNodeID) }

    private var canResumePrimary: Bool {
        selectedMode != "shell"
            && selectedNodeID == bot.primaryNodeID
            && bot.primaryCLISessionRef != nil
    }

    private var modeOptions: [(id: String, title: String)] {
        [
            ("claude", "Claude"),
            ("codex", "Codex"),
            ("gemini", "Gemini"),
            ("agy", "Antigravity (agy)"),
            ("opencode", "OpenCode"),
            ("shell", "纯 Shell"),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("开启交互式子 CLI 终端")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.text)

            VStack(alignment: .leading, spacing: 4) {
                Text("目标节点")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Picker("目标节点", selection: $selectedNodeID) {
                    ForEach(nodes) { node in
                        Text(verbatim: node.id == bot.primaryNodeID ? "\(node.name)（主节点）" : node.name)
                            .tag(node.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("运行模式")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 5) {
                    ForEach(modeOptions, id: \.id) { opt in
                        let active = selectedMode == opt.id
                        let installed = detectedCLIs.first(where: { $0.engine == opt.id })?.isInstalled
                        Button { selectedMode = opt.id } label: {
                            HStack(spacing: 5) {
                                if opt.id == "shell" {
                                    Image(systemName: "terminal")
                                        .font(.system(size: 10))
                                        .foregroundStyle(active ? MonitorColor.mint : MonitorColor.secondary)
                                } else {
                                    Circle()
                                        .fill(installed == true ? MonitorColor.mint : AirTTYPalette.Ink.tertiary.opacity(0.45))
                                        .frame(width: 6, height: 6)
                                }
                                Text(verbatim: opt.title)
                                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                                    .foregroundStyle(MonitorColor.text)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(active ? MonitorColor.mint.opacity(0.14) : SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(active ? MonitorColor.mint.opacity(0.6) : SettingsPalette.cardBorder, lineWidth: 0.75)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("工作目录")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                TextField("~ 或 /srv/app", text: $workingDirectory)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            if selectedMode != "shell" {
                VStack(alignment: .leading, spacing: 4) {
                    Text("子任务首条指令（可选）")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                    TextField("留空直接进入交互式 CLI…", text: $initialPrompt)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                }
            }

            if canResumePrimary {
                Toggle("续接主对话上下文 (--resume)", isOn: $resumePrimaryRef)
                    .font(.system(size: 11))
                    .toggleStyle(.checkbox)
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel).controlSize(.small)
                Button(action: submit) {
                    Text("启动终端")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(13)
        .frame(width: 310)
        .onAppear { onProbeNode(selectedNodeID) }
        .onChange(of: selectedNodeID) { _, next in
            onProbeNode(next)
            workingDirectory = (next == bot.primaryNodeID) ? bot.workingDirectory : "~"
        }
    }

    private func submit() {
        let dir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        onLaunch(OpenChildCLITerminalDraft(
            nodeID: selectedNodeID,
            engine: selectedMode == "shell" ? nil : selectedMode,
            workingDirectory: dir.isEmpty ? "~" : dir,
            initialPrompt: (selectedMode == "shell" || prompt.isEmpty) ? nil : prompt,
            resumePrimaryRef: canResumePrimary && resumePrimaryRef
        ))
    }
}
