import SwiftUI

/// Clean Worktree manager sheet listing active & grayed-out sleeping worktrees (1-click wake),
/// inline validated creation form (with APFS clone toggle on `This Mac`), and hard delete protection
/// for dirty / unpushed / archive-hook-blocked directories.
struct WorktreeManagerSheet: View {
    @Bindable var panel: WorktreePanelState
    private var store: WorktreeWorkbenchStore { panel.data }
    let nodes: [WorkbenchNodeItem]
    var defaultAPFSCloneDirs: [String] = ["node_modules", ".venv"]
    let onCloseSheet: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showCreateForm = false
    @State private var branchName = ""
    @State private var baseRef = "main"
    @State private var selectedNodeID = WorkbenchNodeItem.localMacNodeID
    @State private var enableAPFSClone = true
    @State private var selectedAgent: WorkbenchAgentKind? = .claude

    private var resolvedNodes: [WorkbenchNodeItem] {
        if !nodes.isEmpty { return nodes }
        return [
            WorkbenchNodeItem(
                id: WorkbenchNodeItem.localMacNodeID,
                serverID: nil,
                name: "This Mac",
                subtitle: "本地节点",
                isLocal: true,
                isOnline: true,
                cpuPercent: nil,
                sessions: []
            )
        ]
    }

    private var selectedNode: WorkbenchNodeItem {
        resolvedNodes.first { $0.id == selectedNodeID } ?? resolvedNodes[0]
    }

    private var branchValidation: Result<String, WorktreeBranchValidationError> {
        WorktreeBranchValidator.validate(branchName)
    }

    private var baseRefValidation: Result<String, WorktreeBranchValidationError> {
        WorktreeBranchValidator.validateBaseRef(baseRef)
    }

    private var branchErrorText: String? {
        if !branchName.isEmpty, case let .failure(error) = branchValidation {
            return error.localizedDescription
        }
        if case let .failure(error) = baseRefValidation {
            return error.localizedDescription
        }
        return nil
    }

    private var canCreate: Bool {
        if case .success = branchValidation, case .success = baseRefValidation {
            return !store.isBusy
        }
        return false
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header
                SettingsPalette.divider.frame(height: 0.75)
                if let error = panel.lastError ?? store.lastError, !error.isEmpty {
                    errorBanner(error)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if showCreateForm {
                            createFormCard
                                .transition(WorkbenchMotion.slideTransition(edge: .top, reduceMotion: reduceMotion))
                        }
                        worktreeSection(title: "活跃 Worktree", items: store.activeEntries, sleeping: false)
                        if !store.sleepingEntries.isEmpty {
                            worktreeSection(title: "已休眠（点击原地唤醒）", items: store.sleepingEntries, sleeping: true)
                        }
                    }
                    .padding(16)
                    .animation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion), value: showCreateForm)
                }
            }
            .frame(minWidth: 560, idealWidth: 640, minHeight: 420, idealHeight: 500)
            .background(SettingsPalette.canvas)

            if let target = panel.pendingDeleteEntry {
                WorktreeDeleteProtectionOverlay(
                    entry: target,
                    forceConfirmed: $panel.forceConfirmDelete,
                    isBusy: store.isBusy,
                    onCancel: { panel.cancelPendingClose() },
                    onForceDelete: { Task { _ = await panel.confirmPendingClose() } }
                )
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
                .frame(width: 28, height: 28)
                .background(MonitorColor.mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text("Worktree 生命周期管理")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text("活跃 \(store.activeEntries.count) · 休眠 \(store.sleepingEntries.count) · This Mac 与远端节点统一托管")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            Button {
                withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                    showCreateForm.toggle()
                }
            } label: {
                Label(showCreateForm ? "收起表单" : "新建 Worktree", systemImage: showCreateForm ? "chevron.up" : "plus")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(action: onCloseSheet) {
                Text("完成").foregroundStyle(SettingsPalette.onAccent)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .controlSize(.small)
            .keyboardShortcut(panel.pendingDeleteEntry == nil ? .cancelAction : nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(SettingsPalette.headerBar)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.coral)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.coral)
            Spacer()
            Button("忽略") {
                panel.lastError = nil
                store.lastError = nil
            }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(MonitorColor.coral.opacity(0.10))
    }

    private var createFormCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("创建新 Worktree")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MonitorColor.text)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("分支名称").font(.system(size: 10.5, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                    TextField("例如 feat/autopilot-lite", text: $branchName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("基线 Ref").font(.system(size: 10.5, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                    TextField("main", text: $baseRef)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }
                .frame(width: 140)
            }

            if let branchErrorText {
                Label(branchErrorText, systemImage: "xmark.octagon.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.coral)
            }

            HStack(spacing: 12) {
                Picker("节点", selection: $selectedNodeID) {
                    ForEach(resolvedNodes) { node in
                        Text("\(node.name) (\(node.tier.badgeLabel))").tag(node.id)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 210)

                Picker("默认启动", selection: $selectedAgent) {
                    Text("Plain Shell").tag(WorkbenchAgentKind?.none)
                    ForEach(RaceSlotConfig.supportedAgents, id: \.self) { agent in
                        Text(agent.displayName).tag(WorkbenchAgentKind?.some(agent))
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 185)
                Spacer()
            }

            if selectedNode.isLocal {
                Toggle(isOn: $enableAPFSClone) {
                    Text("APFS clonefile 零拷贝加速（\(defaultAPFSCloneDirs.joined(separator: ", "))）")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .toggleStyle(.checkbox)
            }

            HStack {
                Spacer()
                Button("取消") {
                    showCreateForm = false
                    branchName = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button { submitCreate() } label: {
                    Text("创建 Worktree").foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.small)
                .disabled(!canCreate)
            }
        }
        .padding(12)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(MonitorColor.mint.opacity(0.32), lineWidth: 0.9)
        }
    }

    private func worktreeSection(title: String, items: [WorktreeEntry], sleeping: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("\(title) · \(items.count)")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(MonitorColor.secondary)

            if items.isEmpty {
                Text("暂无活跃 Worktree，点击右上角「新建 Worktree」创建。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 26)
                    .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else {
                ForEach(items) { entry in
                    WorktreeRowView(
                        entry: entry,
                        sleeping: sleeping,
                        onSleep: { Task { await store.sleepWorktree(entry) } },
                        onWake: { Task { await store.wakeWorktree(entry) } },
                        onClose: { Task { _ = await panel.requestClose(entry) } }
                    )
                }
            }
        }
    }

    private func submitCreate() {
        let req = WorktreeCreateRequest(
            branch: branchName,
            baseRef: baseRef,
            nodeLabel: selectedNode.name,
            nodeTier: selectedNode.tier,
            isThisMac: selectedNode.isLocal,
            enableAPFSClone: selectedNode.isLocal && enableAPFSClone,
            apfsCloneDirs: defaultAPFSCloneDirs,
            agentKind: selectedAgent
        )
        Task {
            if await store.createWorktree(req) {
                branchName = ""
                showCreateForm = false
            }
        }
    }
}
