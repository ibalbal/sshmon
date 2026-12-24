import SwiftUI
import SSHMonCore

/// Contextual right-hand collapsible inspector drawer.
///
/// Strictly filters tabs by active node capability (zero unavailable placeholders, zero 8pt squeeze):
/// - Remote SSH / Direct nodes: `[ 文件 | 遥测 | 时间线 ]` (3 tabs, `⌥⌘1`–`⌥⌘3`)
/// - Local `This Mac` node: `[ Diff | Git | CI | 时间线 ]` (4 tabs, `⌥⌘1`–`⌥⌘4`)
///
/// Every tab is lazily loaded so hidden tabs never open SFTP, parse diffs, or poll CI.
struct WorkbenchCompanionDrawerView: View {
    var model: AppModel
    var state: WorkbenchState
    @Binding var selectedTab: WorkbenchCompanionTab
    let activeNode: WorkbenchNodeItem
    let activeHostState: HostState?
    let activeRemoteTerminal: SSHTerminalSession?
    /// What the stage shows; the timeline follows its displayed pane.
    let stage: WorkbenchStageContent
    let onOpenRemoteTerminal: (UUID) -> Void
    let onCollapse: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var tabThumbNamespace

    private var visibleTabs: [WorkbenchCompanionTab] {
        WorkbenchCompanionTab.visibleTabs(isLocal: activeNode.isLocal)
    }

    private var effectiveTab: WorkbenchCompanionTab {
        WorkbenchCompanionTab.normalizedTab(selectedTab, isLocal: activeNode.isLocal)
    }

    private var activeSFTPTaskHostID: UUID? {
        effectiveTab == .files ? activeNode.serverID : nil
    }

    private var activeLocalRepoPath: String? {
        model.activeWorkbenchLocalRepoPath(for: activeNode, in: state)
    }

    private var activeDiffTaskKey: String? {
        guard effectiveTab == .diff, activeNode.isLocal else { return nil }
        return "\(activeNode.id.uuidString):\(activeLocalRepoPath ?? "")"
    }

    private var activeSourceControlTaskKey: String? {
        guard (effectiveTab == .sourceControl || effectiveTab == .checks), activeNode.isLocal else { return nil }
        return "\(activeNode.id.uuidString):\(activeLocalRepoPath ?? "")"
    }

    private var activeTimelineSessionID: String {
        Self.timelineSessionID(for: stage, isDemo: model.isDemo)
    }

    /// Agent events name the pane that produced them (its PTY's `AIRTTY_SESSION_ID`), so
    /// the timeline follows the pane the stage displays, and switching panes switches it.
    static func timelineSessionID(for stage: WorkbenchStageContent, isDemo: Bool) -> String {
        if let pane = stage.terminalSessionID { return pane.uuidString }
        return isDemo ? "session-demo-m5" : ""
    }

    private var activeTimelineTaskKey: String? {
        guard effectiveTab == .timeline else { return nil }
        return "\(activeNode.id.uuidString):\(activeTimelineSessionID)"
    }

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            AirTTYPalette.Border.divider.frame(height: 1)

            switch effectiveTab {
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
            case .timeline:
                timelineContent
            }
        }
        .background(AirTTYPalette.Surface.inspector)
        .onChange(of: activeNode.isLocal, initial: true) { _, isLocal in
            let normalized = WorkbenchCompanionTab.normalizedTab(selectedTab, isLocal: isLocal)
            if selectedTab != normalized {
                selectedTab = normalized
            }
        }
        .task(id: activeSFTPTaskHostID) {
            if let hostID = activeSFTPTaskHostID {
                model.ensureWorkbenchSFTPSessionPresented(for: hostID, in: state)
            } else {
                model.syncWorkbenchPresentedSFTP(for: nil, in: state)
            }
        }
        .task(id: activeDiffTaskKey) {
            guard activeDiffTaskKey != nil else { return }
            let store = model.diffReviewPanel(for: state)
            let repo = activeLocalRepoPath
            store.configure(repoPath: repo, workspaceID: repo.map { "\(activeNode.id.uuidString):\($0)" })
            if repo != nil, !store.hasLoaded {
                await store.reload()
            }
        }
        .task(id: activeSourceControlTaskKey) {
            guard activeSourceControlTaskKey != nil else { return }
            model.sourceControlPanel(for: state).configure(repoPath: activeLocalRepoPath)
        }
        .task(id: activeTimelineTaskKey) {
            guard activeTimelineTaskKey != nil else { return }
            let store = model.ecosystemPanel(for: state)
            await store.refreshTranscript(sessionId: activeTimelineSessionID)
        }
        .onChange(of: selectedTab) { _, next in
            if next != .checks {
                state.sourceControlPanel?.setChecksPanelVisible(false)
            }
        }
        .onDisappear {
            model.syncWorkbenchPresentedSFTP(for: nil, in: state)
            state.sourceControlPanel?.setChecksPanelVisible(false)
        }
    }

    private var tabStrip: some View {
        let tabs = visibleTabs
        let current = effectiveTab
        return HStack(spacing: 3) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                let active = current == tab
                let shortcut = index + 1
                Button {
                    selectedTab = tab
                } label: {
                    Text(verbatim: tab.title)
                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(AirTTYPalette.Surface.segmentThumb)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(AirTTYPalette.Border.card, lineWidth: 0.75)
                                    }
                                    .modifier(EcosystemMatchedGeometryModifier(
                                        id: "companionTabThumb",
                                        namespace: tabThumbNamespace,
                                        reduceMotion: reduceMotion
                                    ))
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 28))
                .help(Text(verbatim: "\(tab.title) (⌥⌘\(shortcut))"))
                .accessibilityLabel(Text(verbatim: "\(tab.title)，第 \(shortcut) 个标签，共 \(tabs.count) 个"))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(AirTTYPalette.Surface.inspector)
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
                    embeddedInInspector: true,
                    openTerminal: { onOpenRemoteTerminal(serverID) },
                    sendPathToTerminal: { path in
                        activeRemoteTerminal?.splitContainer.displaySession.insertEscapedPath(path)
                    },
                    collapse: onCollapse
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: "正在准备 SFTP 会话…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var diffContent: some View {
        DiffReviewView(
            store: model.diffReviewPanel(for: state),
            emptyHint: "请先在 This Mac 打开位于 Git 仓库中的终端会话。"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sourceControlContent: some View {
        SourceControlPanelView(
            store: model.sourceControlPanel(for: state),
            emptyHint: "请先在 This Mac 打开位于 Git 仓库中的终端会话。"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var checksContent: some View {
        ChecksPanelView(
            store: model.sourceControlPanel(for: state),
            emptyHint: "请先在 This Mac 打开位于 Git 仓库中的终端会话。"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var telemetryContent: some View {
        if let hostState = activeHostState {
            PanelView(
                model: hostState,
                isStandardWindow: true,
                embeddedInInspector: true
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var timelineContent: some View {
        StructuredTranscriptDrawerView(
            store: model.ecosystemPanel(for: state),
            sessionId: activeTimelineSessionID,
            nodeName: activeNode.name,
            onOpenSandboxPlanner: { model.openWorkbenchSandboxPlanner(in: model.workbenchWindow(for: state)) },
            onOpenTeamGovernance: { model.openWorkbenchTeamGovernance(.members, in: model.workbenchWindow(for: state)) }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
