import SwiftUI
import SSHMonCore

/// Ranked `NodeDispatchScore` selector (`--gpu` weight toggle, weighted bar breakdown,
/// hard-gate rejection badges) and safe allowlisted Hot Handoff bundler (`envHintKeys` only).
struct HandoffSheetView: View {
    @Bindable var store: OrchestrationWorkbenchStore
    var defaultRepoRoot: String
    var defaultBranch: String? = nil
    var embeddedInWorkspace = false
    var onClose: (() -> Void)? = nil

    @State private var selectedTargetNodeID = ""
    @State private var summaryDraft = ""

    private var sortedAllowlistedKeys: [String] {
        HandoffEnvHintAllowlist.allowedKeys.sorted()
    }

    private var eligibleNodes: [NodeScoreResult] {
        store.rankedScores.filter(\.eligible)
    }

    private var activeTargetNode: NodeScoreResult? {
        eligibleNodes.first { $0.nodeId == selectedTargetNodeID } ?? eligibleNodes.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if !embeddedInWorkspace {
                sheetHeader
                SettingsPalette.divider.frame(height: 0.75)
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    if store.isMASBuild {
                        noticeCard(
                            icon: "lock.shield",
                            tint: MonitorColor.copper,
                            text: "Mac App Store 沙盒版仅展示节点本地评分预览，热交接打包需使用 Direct 开发者签名版本。"
                        )
                    }

                    scoringControls
                    rankedNodesList

                    if !embeddedInWorkspace {
                        envHintsSection
                        summaryAndOptionsSection
                    }

                    if let pkg = store.lastHandoffPackage {
                        handoffReceiptCard(pkg)
                    }
                }
                .padding(16)
            }

            if !embeddedInWorkspace {
                SettingsPalette.divider.frame(height: 0.75)
                sheetFooter
            }
        }
        .background(SettingsPalette.canvas)
        .frame(
            minWidth: embeddedInWorkspace ? 0 : 600,
            idealWidth: embeddedInWorkspace ? nil : 680,
            minHeight: embeddedInWorkspace ? 0 : 460,
            idealHeight: embeddedInWorkspace ? nil : 560
        )
        .onAppear {
            if selectedTargetNodeID.isEmpty, let first = eligibleNodes.first {
                selectedTargetNodeID = first.nodeId
            }
        }
    }

    private var sheetHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
                .frame(width: 28, height: 28)
                .background(MonitorColor.mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "跨机热交接 (Hot Handoff)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: "按 CPU / 内存 / 磁盘 / GPU / RTT 动态加权评分，打包补丁与脱敏摘要")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            if let onClose {
                Button("关闭", action: onClose)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(SettingsPalette.headerBar)
    }

    private var scoringControls: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "候选节点综合调度评分")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: store.requireGpu
                     ? "权重（--gpu）：GPU 50 · CPU 17 · RAM 17 · Disk 11 · RTT 5"
                     : "权重（默认）：CPU 30 · RAM 30 · Disk 20 · GPU 10 · RTT 10")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            Toggle(
                isOn: Binding(
                    get: { store.requireGpu },
                    set: { next in Task { await store.setRequireGpu(next) } }
                )
            ) {
                Label("需要 GPU (--gpu)", systemImage: "cpu.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    private var rankedNodesList: some View {
        VStack(spacing: 8) {
            if store.rankedScores.isEmpty {
                Text(verbatim: "暂无在线候选节点 telemetry 快照。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .modifier(WorkbenchSolidCard(cornerRadius: 10))
            } else {
                ForEach(store.rankedScores) { result in
                    NodeDispatchScoreRowView(
                        result: result,
                        isSelected: result.eligible && activeTargetNode?.nodeId == result.nodeId
                    ) {
                        if result.eligible { selectedTargetNodeID = result.nodeId }
                    }
                }
            }
        }
    }

    private var envHintsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: "安全环境变量提示 (envHintKeys)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Spacer()
                Label("仅导出变量名 · 零密钥值", systemImage: "lock.shield.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MonitorColor.mint)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], spacing: 6) {
                ForEach(sortedAllowlistedKeys, id: \.self) { key in
                    let active = store.selectedEnvHintKeys.contains(key)
                    Button {
                        if active { store.selectedEnvHintKeys.remove(key) } else { store.selectedEnvHintKeys.insert(key) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: active ? "checkmark.square.fill" : "square")
                                .font(.system(size: 10.5))
                                .foregroundStyle(active ? MonitorColor.mint : SettingsPalette.tertiaryText)
                            Text(verbatim: key)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(active ? MonitorColor.mint.opacity(0.11) : SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 24))
                }
            }
        }
        .padding(11)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }

    private var summaryAndOptionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("交接上下文摘要（可选，自动脱敏）", text: $summaryDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))

            Toggle("交接打包完成后休眠本地 Worktree（非破坏性，可原地唤醒）", isOn: $store.suspendLocalOnHandoff)
                .toggleStyle(.checkbox)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text)
        }
    }

    private func handoffReceiptCard(_ pkg: HandoffPackage) -> some View {
        noticeCard(
            icon: "checkmark.seal.fill",
            tint: MonitorColor.mint,
            text: "已生成交接包 \(pkg.id) → @\(pkg.targetNode) · 分支 \(pkg.tempBranch) · 基线 \(pkg.baseCommit.prefix(7)) · 补丁 \(pkg.patchBytes) B · \(pkg.envHints.count) 个白名单变量名\(pkg.localSuspended ? " · 本地已休眠" : "")"
        )
    }

    private func noticeCard(icon: String, tint: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)
            Text(verbatim: text).font(.system(size: 11)).monospacedDigit().foregroundStyle(MonitorColor.text)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.35), lineWidth: 0.75) }
    }

    private var sheetFooter: some View {
        HStack {
            Text(verbatim: defaultRepoRoot)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                guard let target = activeTargetNode else { return }
                Task {
                    _ = await store.prepareHandoff(
                        repoRoot: defaultRepoRoot,
                        targetNodeId: target.nodeId,
                        branch: defaultBranch,
                        summary: summaryDraft.isEmpty ? nil : summaryDraft
                    )
                }
            } label: {
                HStack(spacing: 5) {
                    if store.isPreparingHandoff { ProgressView().controlSize(.mini) }
                    Text(verbatim: activeTargetNode.map { "准备交接 → \($0.label.isEmpty ? $0.nodeId : $0.label)" } ?? "准备交接")
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(SettingsPalette.onAccent)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .controlSize(.regular)
            .disabled(activeTargetNode == nil || store.isPreparingHandoff || store.isMASBuild)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(SettingsPalette.headerBar)
    }
}
