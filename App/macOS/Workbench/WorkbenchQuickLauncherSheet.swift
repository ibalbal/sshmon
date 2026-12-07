import SwiftUI

/// Unified `⌥⌘T` launcher sheet: choose execution node (defaults to `This Mac`, supports any
/// remote SSH / LAN / Direct host), working directory, and command preset in one surface.
/// Zero AI-vs-Terminal mode split.
struct WorkbenchQuickLauncherSheet: View {
    let nodes: [WorkbenchNodeItem]
    let initialNodeID: UUID
    let onCancel: () -> Void
    let onLaunch: (WorkbenchLaunchRequest) -> Void

    @State private var selectedNodeID: UUID
    @State private var directory = "~"
    @State private var preset: WorkbenchCommandPreset = .loginShell
    @State private var customCommand = ""

    init(
        nodes: [WorkbenchNodeItem],
        initialNodeID: UUID = WorkbenchNodeItem.localMacNodeID,
        onCancel: @escaping () -> Void,
        onLaunch: @escaping (WorkbenchLaunchRequest) -> Void
    ) {
        self.nodes = nodes
        self.initialNodeID = initialNodeID
        self.onCancel = onCancel
        self.onLaunch = onLaunch
        let resolvedInitial = nodes.contains(where: { $0.id == initialNodeID })
            ? initialNodeID
            : (nodes.first?.id ?? WorkbenchNodeItem.localMacNodeID)
        self._selectedNodeID = State(initialValue: resolvedInitial)
    }

    private var selectedNode: WorkbenchNodeItem? {
        nodes.first { $0.id == selectedNodeID } ?? nodes.first
    }

    private var canLaunch: Bool {
        guard selectedNode != nil else { return false }
        if preset == .custom {
            return !customCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            nodePickerSection
            directorySection
            presetSection
            if preset == .custom {
                customCommandSection
            }
            footer
        }
        .padding(20)
        .frame(width: 520)
        .background(SettingsPalette.canvas)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
                .frame(width: 30, height: 30)
                .background(MonitorColor.mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("新建终端会话")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text("所有预设均在同一个原生终端中运行；Agent 控件仅在运行时就地浮现。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            Text("⌥⌘T")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private var nodePickerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("执行节点")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(nodes) { node in
                        let active = node.id == selectedNodeID
                        Button {
                            selectedNodeID = node.id
                        } label: {
                            HStack(spacing: 6) {
                                PixelSpriteView(
                                    rawSpriteID: node.spriteID,
                                    pose: node.aggregatedSpritePose,
                                    size: 20,
                                    isLocal: node.isLocal,
                                    isPeerDirect: node.isPeerDirect,
                                    isJump: node.isJump,
                                    nameHint: node.nameHint,
                                    isDecorative: true
                                )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: node.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(MonitorColor.text)
                                    Text(node.tier.badgeLabel)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(active ? MonitorColor.mint : MonitorColor.secondary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                active ? MonitorColor.mint.opacity(0.14) : SettingsPalette.card,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(active ? MonitorColor.mint.opacity(0.6) : SettingsPalette.cardBorder, lineWidth: 1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var directorySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("工作目录")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            TextField("~ 或 /path/to/workspace", text: $directory)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
        }
    }

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("启动命令预设")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(WorkbenchCommandPreset.allCases) { candidate in
                    let active = candidate == preset
                    Button {
                        preset = candidate
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: candidate.symbolName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(active ? MonitorColor.mint : MonitorColor.secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(candidate.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(MonitorColor.text)
                                    .lineLimit(1)
                                Text(candidate.subtitle)
                                    .font(.system(size: 10, design: candidate.defaultCommand == nil ? .default : .monospaced))
                                    .foregroundStyle(MonitorColor.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            active ? MonitorColor.mint.opacity(0.14) : SettingsPalette.card,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(active ? MonitorColor.mint.opacity(0.6) : SettingsPalette.cardBorder, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var customCommandSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("自定义命令")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            TextField("例如 docker logs -f api 或 git status", text: $customCommand)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
        }
    }

    private var footer: some View {
        HStack {
            if let selectedNode {
                Text(selectedNode.tier.detailLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            Button("取消", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button("启动终端") {
                onLaunch(WorkbenchLaunchRequest(
                    nodeID: selectedNodeID,
                    directory: directory,
                    preset: preset,
                    customCommand: customCommand
                ))
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .keyboardShortcut(.defaultAction)
            .disabled(!canLaunch)
        }
        .padding(.top, 4)
    }
}
