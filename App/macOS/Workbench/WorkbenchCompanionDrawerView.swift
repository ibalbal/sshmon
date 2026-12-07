import SwiftUI
import SSHMonCore

/// Right-hand collapsible `CompanionDrawer` hosting `文件` (SFTP / local FS),
/// `Diff` (native virtualized review), `Git / PR`, `CI 检查`, and `遥测` (`PanelView`).
/// Every tab is strictly lazy-loaded so hidden tabs never open SFTP, parse diffs, or poll CI.
struct WorkbenchCompanionDrawerView: View {
    var model: AppModel
    @Binding var selectedTab: WorkbenchCompanionTab
    let activeNode: WorkbenchNodeItem
    let activeHostState: HostState?
    let activeRemoteTerminal: SSHTerminalSession?
    let onCollapse: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var tabThumbNamespace

    private var activeSFTPTaskHostID: UUID? {
        selectedTab == .files ? activeNode.serverID : nil
    }

    private var activeLocalRepoPath: String? {
        model.activeWorkbenchLocalRepoPath(for: activeNode)
    }

    private var activeDiffTaskKey: String? {
        guard selectedTab == .diff else { return nil }
        return "\(activeNode.id.uuidString):\(activeLocalRepoPath ?? "")"
    }

    private var activeSourceControlTaskKey: String? {
        guard selectedTab == .sourceControl || selectedTab == .checks else { return nil }
        return "\(activeNode.id.uuidString):\(activeLocalRepoPath ?? "")"
    }

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            SettingsPalette.divider.frame(height: 0.75)

            switch selectedTab {
            case .files:
                filesContent
            case .diff:
                diffContent
            case .sourceControl:
                sourceControlContent
            case .checks:
                checksContent
            case .telemetry:
                telemetryContent
            }
        }
        .background(SettingsPalette.inspector)
        .task(id: activeSFTPTaskHostID) {
            if let hostID = activeSFTPTaskHostID {
                model.ensureWorkbenchSFTPSessionPresented(for: hostID)
            } else {
                model.syncWorkbenchPresentedSFTP(for: nil)
            }
        }
        .task(id: activeDiffTaskKey) {
            guard activeDiffTaskKey != nil else { return }
            let store = model.workbenchDiffReviewStore
            let repo = activeLocalRepoPath
            store.configure(repoPath: repo, workspaceID: repo.map { "\(activeNode.id.uuidString):\($0)" })
            if repo != nil, !store.hasLoaded {
                await store.reload()
            }
        }
        .task(id: activeSourceControlTaskKey) {
            guard activeSourceControlTaskKey != nil else { return }
            model.workbenchSourceControlStore.configure(repoPath: activeLocalRepoPath)
        }
        .onChange(of: selectedTab) { _, next in
            if next != .checks {
                model.workbenchState.sourceControlStore?.setChecksPanelVisible(false)
            }
        }
        .onDisappear {
            model.syncWorkbenchPresentedSFTP(for: nil)
            model.workbenchState.sourceControlStore?.setChecksPanelVisible(false)
        }
    }

    private var tabStrip: some View {
        HStack(spacing: 3) {
            ForEach(WorkbenchCompanionTab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                        Text(verbatim: tab.title)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 3)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(SettingsPalette.segmentThumb)
                                .matchedGeometryEffect(id: "companionTabThumb", in: tabThumbNamespace)
                        }
                    }
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 24))
                .help(Text(verbatim: "\(tab.title) (\(tab.shortcutDigit)/5)"))
                .accessibilityLabel(Text(verbatim: "\(tab.title)，第 \(tab.shortcutDigit) 个标签，共 5 个"))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(6)
        .background(SettingsPalette.toolbar)
    }

    @ViewBuilder
    private var filesContent: some View {
        if let serverID = activeNode.serverID, let hostState = activeHostState {
            if let sftp = model.existingSFTPSession(for: serverID) {
                SSHSFTPPane(
                    session: sftp,
                    hostState: hostState,
                    visibleColumns: [.sftp],
                    terminalOpen: activeRemoteTerminal != nil,
                    openTerminal: { _ = model.openWorkspaceTerminal(for: serverID) },
                    sendPathToTerminal: { path in activeRemoteTerminal?.sendShellCommand(path, execute: false) },
                    collapse: onCollapse
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: "正在准备 SFTP 会话…")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            emptyCard(
                icon: "folder",
                title: "本地文件系统",
                subtitle: "可在 \(activeNode.name) 中使用 Diff / Git 标签审查本地仓库，或在远端节点打开 SFTP。"
            )
        }
    }

    private var diffContent: some View {
        DiffReviewView(
            store: model.workbenchDiffReviewStore,
            emptyHint: activeNode.isLocal
                ? "请先在 This Mac 打开位于 Git 仓库中的终端会话。"
                : "当前远端节点 \(activeNode.name) 的 Diff 审查需通过 airtty-netd 节点接入。"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sourceControlContent: some View {
        SourceControlPanelView(
            store: model.workbenchSourceControlStore,
            emptyHint: activeNode.isLocal
                ? "请先在 This Mac 打开位于 Git 仓库中的终端会话。"
                : "Git / PR 面板目前支持 This Mac 本地仓库。"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var checksContent: some View {
        ChecksPanelView(
            store: model.workbenchSourceControlStore,
            emptyHint: activeNode.isLocal
                ? "请先在 This Mac 打开位于 Git 仓库中的终端会话。"
                : "CI 检查面板目前支持 This Mac 本地仓库。"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var telemetryContent: some View {
        if let hostState = activeHostState {
            PanelView(model: hostState, isStandardWindow: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            emptyCard(
                icon: "waveform.path.ecg",
                title: "This Mac 伴生遥测",
                subtitle: "本地 CPU / RAM / 磁盘与自动审批计数已在底部状态条常驻显示；远端主机可在此展开实时曲线。"
            )
        }
    }

    private func emptyCard(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(MonitorColor.secondary)
            Text(verbatim: title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
            Text(verbatim: subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
