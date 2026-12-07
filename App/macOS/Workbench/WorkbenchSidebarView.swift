import SwiftUI
import SSHMonCore

/// Unified Workbench sidebar: collapsible compact `Inbox` header (auto-collapses to 1 quiet row
/// when `0` pending approvals) + unified `Nodes & Sessions` tree (`This Mac` pinned first,
/// remote hosts below, `+` quick launcher on every node row).
///
/// Strictly NO AI/Terminal split, NO "hide AI" toggle, and NO `编排与触发` block in M1–M3.
struct WorkbenchSidebarView: View {
    let nodes: [WorkbenchNodeItem]
    let pendingApprovals: [WorkbenchPendingApproval]
    let selectedNodeID: UUID
    let selectedSessionID: UUID?
    @Binding var inboxExpanded: Bool
    @Binding var expandedNodeIDs: Set<UUID>
    let onSelectApproval: (WorkbenchPendingApproval) -> Void
    let onSelectNode: (UUID) -> Void
    let onSelectSession: (UUID, UUID) -> Void
    let onQuickLaunchForNode: (UUID) -> Void
    let onAddRemoteServer: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WorkbenchInboxSection(
                pendingApprovals: pendingApprovals,
                inboxExpanded: $inboxExpanded,
                onSelectApproval: onSelectApproval
            )
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 6)

            SettingsPalette.divider.frame(height: 0.75)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    sectionHeader("节点与会话")
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                        .padding(.bottom, 2)

                    ForEach(nodes) { node in
                        nodeSection(node)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 12)
            }

            SettingsPalette.divider.frame(height: 0.75)

            bottomBar
        }
        .background(SettingsPalette.sidebar)
    }

    // MARK: - Unified Nodes & Sessions Tree

    private func nodeSection(_ node: WorkbenchNodeItem) -> some View {
        let isExpanded = expandedNodeIDs.contains(node.id)
        let isSelected = selectedNodeID == node.id && selectedSessionID == nil

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Button {
                    if isExpanded { expandedNodeIDs.remove(node.id) } else { expandedNodeIDs.insert(node.id) }
                } label: {
                    Image(systemName: node.sessions.isEmpty ? "circle.fill" : (isExpanded ? "chevron.down" : "chevron.right"))
                        .font(.system(size: node.sessions.isEmpty ? 4 : 8.5, weight: .semibold))
                        .foregroundStyle(node.isOnline ? MonitorColor.mint : SettingsPalette.tertiaryText)
                        .frame(width: 14, height: 18)
                }
                .buttonStyle(.plain)

                Button {
                    onSelectNode(node.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: node.tier.symbolName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(node.isLocal ? MonitorColor.mint : MonitorColor.secondary)

                        Text(node.name)
                            .font(.system(size: 12, weight: node.isLocal ? .semibold : .medium))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)

                        Text(node.tier.badgeLabel)
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(node.isLocal ? MonitorColor.mint : MonitorColor.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 3))

                        Spacer(minLength: 2)

                        if let cpu = node.cpuPercent {
                            Text(MetricFormat.percent(cpu))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(cpu >= 85 ? MonitorColor.copper : SettingsPalette.tertiaryText)
                        } else if let rtt = node.rttMillis, !node.isLocal {
                            Text("\(rtt)ms")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    onQuickLaunchForNode(node.id)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("在 \(node.name) 上新建终端 (⌘T)")
                .accessibilityLabel("在 \(node.name) 新建终端")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(isSelected ? SettingsPalette.selectedSidebar : Color.clear, in: RoundedRectangle(cornerRadius: 6))

            if isExpanded && !node.sessions.isEmpty {
                ForEach(node.sessions) { session in
                    sessionRow(session, nodeID: node.id)
                }
            }
        }
    }

    private func sessionRow(_ session: WorkbenchSessionItem, nodeID: UUID) -> some View {
        let active = selectedSessionID == session.id
        return Button {
            onSelectSession(nodeID, session.id)
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(sessionDotColor(session))
                    .frame(width: 6, height: 6)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(session.title)
                            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)
                        if let agent = session.agentKind {
                            Text(agent.shortName)
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(MonitorColor.blue)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(MonitorColor.blue.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(session.directory.isEmpty ? session.statusText : session.directory)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if session.pendingApproval != nil || session.turnState == .waitingApproval {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(MonitorColor.coral)
                } else if session.isDetached {
                    Text("后台")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                } else if session.hasUnreadOutput {
                    Circle()
                        .fill(MonitorColor.blue)
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .background(active ? SettingsPalette.selectedSidebar : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sessionDotColor(_ session: WorkbenchSessionItem) -> Color {
        if session.pendingApproval != nil || session.turnState == .waitingApproval {
            return MonitorColor.coral
        }
        switch session.turnState {
        case .working: return MonitorColor.blue
        case .failed: return MonitorColor.coral
        case .completed: return MonitorColor.mint
        case .waitingInput: return MonitorColor.copper
        case .waitingApproval: return MonitorColor.coral
        case .idle:
            return session.isConnected ? MonitorColor.mint : SettingsPalette.tertiaryText
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(SettingsPalette.tertiaryText)
            .textCase(.uppercase)
    }

    private var bottomBar: some View {
        HStack(spacing: 6) {
            Button(action: onAddRemoteServer) {
                Label("添加节点", systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(MonitorColor.secondary)
            .help("添加远端 SSH / Mesh 节点")

            Spacer()

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("偏好设置 (⌘,)")
            .accessibilityLabel("偏好设置")
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
    }
}
