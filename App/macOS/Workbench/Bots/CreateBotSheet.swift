import AppKit
import SSHMonCore
import SwiftUI

/// Validated submission payload produced by `CreateBotSheet`.
struct CreateBotDraft: Equatable, Sendable {
    var primaryNodeID: UUID
    var engine: String
    var workingDirectory: String
    var name: String
    var spriteID: PixelSpriteID
    var initialPrompt: String
    var approvalMode: ApprovalMode?
    var quotaStrategy: QuotaExhaustedStrategy?
}

/// Native macOS `.sheet` (~520pt wide) for creating a first-class hybrid `WorkbenchBot`
/// with an explicit `primaryNodeID`, 5-engine CLI discovery badges, working directory, sprite picker,
/// optional initial conversation prompt, and collapsible autonomy/quota policy overrides.
struct CreateBotSheet: View {
    let nodes: [WorkbenchNodeItem]
    let initialNodeID: UUID
    let initialDirectory: String
    let globalDefaults: GlobalAutonomyDefaults
    let usedSprites: [PixelSpriteID]
    let detectedCLIsForNode: (UUID) -> [DetectedAgentCLI]
    let isProbingNode: (UUID) -> Bool
    let onProbeNode: (UUID) -> Void
    let onCancel: () -> Void
    let onCreate: (CreateBotDraft) -> Void

    @State private var primaryNodeID: UUID
    @State private var selectedEngine = "auto"
    @State private var workingDirectory: String
    @State private var name = ""
    @State private var spriteID: PixelSpriteID
    @State private var initialPrompt = ""
    @State private var policyExpanded = false
    @State private var approvalOverride: ApprovalMode?
    @State private var quotaOverride: QuotaExhaustedStrategy?
    @Environment(\.controlActiveState) private var controlActiveState

    init(
        nodes: [WorkbenchNodeItem],
        initialNodeID: UUID = WorkbenchNodeItem.localMacNodeID,
        initialDirectory: String = "~",
        globalDefaults: GlobalAutonomyDefaults = .lockedDefault,
        usedSprites: [PixelSpriteID] = [],
        detectedCLIsForNode: @escaping (UUID) -> [DetectedAgentCLI],
        isProbingNode: @escaping (UUID) -> Bool,
        onProbeNode: @escaping (UUID) -> Void,
        onCancel: @escaping () -> Void,
        onCreate: @escaping (CreateBotDraft) -> Void
    ) {
        self.nodes = nodes
        self.initialNodeID = initialNodeID
        self.initialDirectory = initialDirectory
        self.globalDefaults = globalDefaults
        self.usedSprites = usedSprites
        self.detectedCLIsForNode = detectedCLIsForNode
        self.isProbingNode = isProbingNode
        self.onProbeNode = onProbeNode
        self.onCancel = onCancel
        self.onCreate = onCreate
        let resolvedNode = nodes.contains(where: { $0.id == initialNodeID })
            ? initialNodeID
            : (nodes.first?.id ?? WorkbenchNodeItem.localMacNodeID)
        let trimmedDir = initialDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        self._primaryNodeID = State(initialValue: resolvedNode)
        self._workingDirectory = State(initialValue: trimmedDir.isEmpty ? "~" : trimmedDir)
        self._spriteID = State(initialValue: PixelSpriteRegistry.nextSessionSpriteID(avoiding: usedSprites).canonicalBuiltInID())
    }

    private var isLocalPrimary: Bool { primaryNodeID == WorkbenchNodeItem.localMacNodeID }
    private var primaryCLIs: [DetectedAgentCLI] { detectedCLIsForNode(primaryNodeID) }
    private var hasPrompt: Bool { !initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var autoResolvedEngineName: String {
        let installed = Set(primaryCLIs.filter(\.isInstalled).map(\.engine))
        if let first = globalDefaults.fallbackOrder.first(where: { installed.contains($0) }) {
            return WorkbenchBot.engineDisplayName(first)
        }
        return WorkbenchBot.engineDisplayName(globalDefaults.defaultEngine == "auto" ? "claude" : globalDefaults.defaultEngine)
    }

    private var policySummaryText: String {
        let effApproval = approvalOverride ?? globalDefaults.approvalMode
        let effQuota = quotaOverride ?? globalDefaults.quotaStrategy
        let aLabel = switch effApproval {
        case .balanced: "需要审批"
        case .autonomous: "放手跑"
        case .strict: "严格"
        }
        let qLabel = switch effQuota {
        case .sameEngineResume: "同引擎自动续跑"
        case .failoverChain: "自动切备用引擎"
        case .manual: "暂不续跑"
        }
        let suffix = (approvalOverride == nil && quotaOverride == nil) ? "（继承全局）" : "（已覆盖）"
        return "\(aLabel) · \(qLabel)\(suffix)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            primaryNodeSection
            engineSection
            directorySection
            identitySection
            promptSection
            policySection
            footer
        }
        .padding(20)
        .frame(width: 520)
        .background(SettingsPalette.canvas)
        .onAppear {
            onProbeNode(WorkbenchNodeItem.localMacNodeID)
            if primaryNodeID != WorkbenchNodeItem.localMacNodeID {
                onProbeNode(primaryNodeID)
            }
        }
        .onChange(of: primaryNodeID) { _, next in
            onProbeNode(next)
            if next != WorkbenchNodeItem.localMacNodeID && workingDirectory.hasPrefix("/Users/") {
                workingDirectory = "~"
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            PixelSpriteView(spriteID: spriteID, pose: .idle, size: 28, isDecorative: true)
                .frame(width: 34, height: 34)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text("新建 Bot")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text("选择主节点与 AI 引擎；主窗口为统一对话，子任务 CLI 终端随时可查看接管。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            Text(verbatim: "⇧⌘B")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private var primaryNodeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text("主节点")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Text("必选")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
                Spacer()
                if isProbingNode(primaryNodeID) {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("正在探测已安装 CLI…")
                            .font(.system(size: 10))
                            .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(nodes) { node in
                        CreateBotNodeCard(
                            node: node,
                            isSelected: node.id == primaryNodeID,
                            detectedCLIs: detectedCLIsForNode(node.id),
                            isProbing: isProbingNode(node.id),
                            onSelect: { primaryNodeID = node.id }
                        )
                    }
                }
            }
        }
    }

    private var engineSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AI 引擎")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(WorkbenchBot.supportedEngines, id: \.self) { engine in
                    CreateBotEngineChip(
                        engine: engine,
                        isSelected: selectedEngine == engine,
                        info: primaryCLIs.first(where: { $0.engine == engine }),
                        hasProbed: !primaryCLIs.isEmpty,
                        isProbing: isProbingNode(primaryNodeID),
                        autoResolvedName: autoResolvedEngineName,
                        onSelect: { selectedEngine = engine }
                    )
                }
            }
        }
    }

    private var directorySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("工作目录")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            HStack(spacing: 8) {
                TextField("~ 或 /path/to/workspace", text: $workingDirectory)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                if isLocalPrimary {
                    Button("选择…", action: pickLocalDirectory)
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 28)
                }
            }
        }
    }

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("名称与像素小人（可选）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            HStack(spacing: 10) {
                TextField("留空将按首句任务自动命名", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                HStack(spacing: 3) {
                    ForEach(PixelSpriteRegistry.shared.allSprites) { sprite in
                        let selected = spriteID.canonicalBuiltInID() == sprite.id
                        Button { spriteID = sprite.id } label: {
                            PixelSpriteView(spriteID: sprite.id, pose: .idle, size: 22, isDecorative: true)
                                .frame(width: 28, height: 28)
                                .background(
                                    selected ? MonitorColor.mint.opacity(0.18) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(selected ? MonitorColor.mint : Color.clear, lineWidth: 1.2)
                                }
                        }
                        .buttonStyle(.plain)
                        .help(sprite.displayName.localized())
                        .accessibilityLabel("选择像素小人 \(sprite.displayName.localized())")
                    }
                }
            }
        }
    }

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("首条对话 / 任务目标（可选）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $initialPrompt)
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.text)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 66)
                if initialPrompt.isEmpty {
                    Text("例如：检查当前仓库未提交改动并跑通单元测试…")
                        .font(.system(size: 12))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
            }
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
            }
        }
    }

    private var policySection: some View {
        DisclosureGroup(isExpanded: $policyExpanded) {
            HStack(spacing: 12) {
                Picker("审批模式", selection: $approvalOverride) {
                    Text("跟随全局").tag(ApprovalMode?.none)
                    Text("需要审批").tag(ApprovalMode?.some(.balanced))
                    Text("放手跑").tag(ApprovalMode?.some(.autonomous))
                    Text("严格模式").tag(ApprovalMode?.some(.strict))
                }
                .font(.system(size: 11.5))
                Picker("额度策略", selection: $quotaOverride) {
                    Text("跟随全局").tag(QuotaExhaustedStrategy?.none)
                    Text("同引擎续跑").tag(QuotaExhaustedStrategy?.some(.sameEngineResume))
                    Text("切备用引擎").tag(QuotaExhaustedStrategy?.some(.failoverChain))
                    Text("暂不续跑").tag(QuotaExhaustedStrategy?.some(.manual))
                }
                .font(.system(size: 11.5))
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 6) {
                Text("审批与续跑策略")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: policySummaryText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
            .frame(minHeight: 24)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("取消", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .frame(minHeight: 28)
            Button(action: submit) {
                Text(hasPrompt ? "创建并开始" : "创建 Bot")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .keyboardShortcut(.defaultAction)
            .frame(minHeight: 28)
        }
        .padding(.top, 2)
    }

    private func pickLocalDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择目录"
        let expanded = (workingDirectory as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expanded) {
            panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        }
        if panel.runModal() == .OK, let url = panel.url {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            workingDirectory = url.path.hasPrefix(home + "/")
                ? "~/" + url.path.dropFirst(home.count + 1)
                : (url.path == home ? "~" : url.path)
        }
    }

    private func submit() {
        let dir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        onCreate(CreateBotDraft(
            primaryNodeID: primaryNodeID,
            engine: selectedEngine,
            workingDirectory: dir.isEmpty ? "~" : dir,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            spriteID: spriteID,
            initialPrompt: initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            approvalMode: approvalOverride,
            quotaStrategy: quotaOverride
        ))
    }
}
