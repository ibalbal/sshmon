import SwiftUI
import SSHMonCore

/// Unified Workbench sidebar: collapsible compact `Inbox` header (auto-collapses to 1 quiet row
/// when `0` pending approvals) + unified `Nodes & Sessions` tree (`This Mac` pinned first,
/// remote hosts below, `+` quick launcher on every node row) + N4 default-collapsed
/// `编排与触发` section pinned cleanly at the bottom (toggleable to topbar Popover).
struct WorkbenchSidebarView: View {
    let nodes: [WorkbenchNodeItem]
    let pendingApprovals: [WorkbenchPendingApproval]
    let selectedNodeID: UUID
    let selectedSessionID: UUID?
    @Binding var inboxExpanded: Bool
    @Binding var expandedNodeIDs: Set<UUID>
    var orchestrationStore: OrchestrationWorkbenchStore? = nil
    let onSelectApproval: (WorkbenchPendingApproval) -> Void
    let onSelectNode: (UUID) -> Void
    let onSelectSession: (UUID, UUID) -> Void
    let onQuickLaunchForNode: (UUID) -> Void
    let onAddRemoteServer: () -> Void
    let onOpenSettings: () -> Void
    var onOpenSandboxPlanner: (() -> Void)? = nil
    var onOpenTeamGovernance: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                .padding(.bottom, 10)
            }

            if let orchestrationStore, orchestrationStore.entryPlacement == .sidebarBottomCollapsed {
                SettingsPalette.divider.frame(height: 0.75)
                OrchestrationSidebarSectionView(store: orchestrationStore)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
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
        let tierTint = WorkbenchTierPalette.tint(for: node.tier)
        let approvalText = node.pendingApprovalCount > 0 ? "，\(node.pendingApprovalCount) 项待审批" : ""

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        if isExpanded { expandedNodeIDs.remove(node.id) } else { expandedNodeIDs.insert(node.id) }
                    }
                } label: {
                    Group {
                        if node.sessions.isEmpty {
                            Circle()
                                .fill(node.isOnline ? MonitorColor.mint : SettingsPalette.tertiaryText)
                                .frame(width: 6, height: 6)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(node.isOnline ? MonitorColor.mint : SettingsPalette.tertiaryText)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minWidth: 24, minHeight: 24))
                .accessibilityLabel(node.sessions.isEmpty ? "\(node.name) 状态" : (isExpanded ? "折叠 \(node.name) 会话" : "展开 \(node.name) 会话"))

                Button {
                    onSelectNode(node.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: node.tier.symbolName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(tierTint)

                        Text(node.name)
                            .font(.system(size: 12, weight: node.isLocal ? .semibold : .medium))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)

                        Text(node.tier.badgeLabel)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(tierTint)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(tierTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))

                        Spacer(minLength: 2)

                        if let cpu = node.cpuPercent {
                            Text(MetricFormat.percent(cpu))
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(cpu >= 85 ? MonitorColor.copper : SettingsPalette.tertiaryText)
                        } else if let rtt = node.rttMillis, !node.isLocal {
                            Text("\(rtt)ms")
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(SettingsPalette.tertiaryText)
                        }
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 24))
                .accessibilityValue((node.isOnline ? "在线" : "离线") + approvalText)

                Button {
                    onQuickLaunchForNode(node.id)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("在 \(node.name) 上新建终端 (⌘T)")
                .accessibilityLabel("在 \(node.name) 新建终端")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(isSelected ? SettingsPalette.selectedSidebar : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            if isExpanded && !node.sessions.isEmpty {
                ForEach(node.sessions) { session in
                    sessionRow(session, nodeID: node.id)
                }
            }
        }
    }

    private func sessionRow(_ session: WorkbenchSessionItem, nodeID: UUID) -> some View {
        let active = selectedSessionID == session.id
        let waiting = session.pendingApproval != nil || session.turnState == .waitingApproval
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
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(MonitorColor.blue)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 0.5)
                                .background(MonitorColor.blue.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(session.directory.isEmpty ? session.statusText : session.directory)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if waiting {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(session.pendingApproval?.riskTier == .tierC ? MonitorColor.coral : MonitorColor.copper)
                } else if session.isDetached {
                    Text("后台")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 0.5)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                } else if session.hasUnreadOutput {
                    Circle()
                        .fill(MonitorColor.blue)
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.leading, 26)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(
            cornerRadius: 6,
            selectedFill: active ? SettingsPalette.selectedSidebar : nil,
            minHeight: 28
        ))
        .accessibilityValue(waiting ? "等待审批" : (session.isConnected ? "已连接" : "未连接"))
    }

    private func sessionDotColor(_ session: WorkbenchSessionItem) -> Color {
        if let pending = session.pendingApproval {
            return pending.riskTier == .tierC ? MonitorColor.coral : MonitorColor.copper
        }
        switch session.turnState {
        case .working: return MonitorColor.blue
        case .failed: return MonitorColor.coral
        case .completed: return MonitorColor.mint
        case .waitingInput, .waitingApproval: return MonitorColor.copper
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
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 24))
            .help("添加远端 SSH / Mesh 节点")

            Spacer()

            if let onOpenSandboxPlanner {
                Button(action: onOpenSandboxPlanner) {
                    Image(systemName: "shippingbox.and.arrow.backward")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("沙盒隔离计划与审计…")
                .accessibilityLabel("沙盒隔离计划与审计")
            }

            if let onOpenTeamGovernance {
                Button(action: onOpenTeamGovernance) {
                    Image(systemName: "person.2.badge.key")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("团队治理与审计哈希链…")
                .accessibilityLabel("团队治理与审计哈希链")
            }

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("偏好设置 (⌘,)")
            .accessibilityLabel("偏好设置")
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
    }
}
