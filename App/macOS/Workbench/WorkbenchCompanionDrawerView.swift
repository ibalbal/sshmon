import SwiftUI
import SSHMonCore

/// Right-hand collapsible `CompanionDrawer` hosting `文件` (SFTP / local FS),
/// `Diff` (M3 native review scaffold), and `遥测` (existing `PanelView` host metrics).
struct WorkbenchCompanionDrawerView: View {
    var model: AppModel
    @Binding var selectedTab: WorkbenchCompanionTab
    let activeNode: WorkbenchNodeItem
    let activeHostState: HostState?
    let activeRemoteTerminal: SSHTerminalSession?
    let onCollapse: () -> Void

    private var activeSFTPTaskHostID: UUID? {
        selectedTab == .files ? activeNode.serverID : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(WorkbenchCompanionTab.allCases) { tab in
                    let active = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        Label(tab.title, systemImage: tab.symbolName)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                active ? SettingsPalette.segmentThumb : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            .background(SettingsPalette.toolbar)

            SettingsPalette.divider.frame(height: 0.75)

            switch selectedTab {
            case .files:
                filesContent
            case .diff:
                emptyCard(
                    icon: "doc.text.magnifyingglass",
                    title: "原生 Diff 审查",
                    subtitle: "M3 阶段接入 \(activeNode.name) 的虚拟化 Git Diff 与行级批注，直接回传当前终端。"
                )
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
        .onDisappear {
            model.syncWorkbenchPresentedSFTP(for: nil)
        }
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
                    Text("正在准备 SFTP 会话…")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            emptyCard(
                icon: "folder",
                title: "本地文件系统",
                subtitle: "M2 将通过统一 WorkspaceFileProvider 挂载 \(activeNode.name) 工作区目录与远程 SFTP 断点续传。"
            )
        }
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
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
