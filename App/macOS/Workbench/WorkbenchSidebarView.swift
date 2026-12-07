import SwiftUI
import SSHMonCore

/// Dual-group macOS Workbench sidebar (`会话` flat active list on top + `节点` flat directory below).
///
/// Follows Apple HIG (`sidebars.md › Desktop`, `settings.md › Desktop`):
/// - Zero nested tree indentation beneath machines.
/// - Pending-approvals Inbox completely hidden when `pendingApprovals.isEmpty`.
/// - Zero bottom action bar crammed against the bottom window edge (`+` Add Node lives in `节点` header).
/// - `编排与触发` disclosure stays collapsed by default when placed in the sidebar.
struct WorkbenchSidebarView: View {
    let nodes: [WorkbenchNodeItem]
    let pendingApprovals: [WorkbenchPendingApproval]
    let selectedNodeID: UUID
    let selectedSessionID: UUID?
    @Binding var sessionSortMode: WorkbenchSessionSortMode
    @Binding var inboxExpanded: Bool
    var orchestrationStore: OrchestrationWorkbenchStore? = nil
    let onSelectApproval: (WorkbenchPendingApproval) -> Void
    let onSelectSession: (UUID, UUID) -> Void
    let onCloseSession: (UUID, UUID) -> Void
    let onSelectNode: (UUID) -> Void
    let onInstantNewShellForNode: (UUID) -> Void
    let onQuickLaunchForNode: (UUID) -> Void
    let onOpenSFTPForNode: (UUID) -> Void
    let onChangeNodeSprite: (UUID, String?) -> Void
    let onEditNode: (UUID) -> Void
    let onOpenNodeInNewWindow: (UUID) -> Void
    let onAddRemoteServer: () -> Void
    let onToggleSortMode: () -> Void

    private var sortedSessions: [WorkbenchSidebarSessionEntry] {
        WorkbenchSidebarOrdering.sortedSessions(from: nodes, mode: sessionSortMode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !pendingApprovals.isEmpty {
                WorkbenchInboxSection(
                    pendingApprovals: pendingApprovals,
                    inboxExpanded: $inboxExpanded,
                    onSelectApproval: onSelectApproval
                )
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 6)

                AirTTYPalette.Border.divider.frame(height: 1)
            }

            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    sessionsHeader
                        .padding(.horizontal, 8)
                        .padding(.top, pendingApprovals.isEmpty ? 10 : 8)
                        .padding(.bottom, 3)

                    if sortedSessions.isEmpty {
                        emptySessionsHintRow
                    } else {
                        ForEach(sortedSessions) { entry in
                            WorkbenchSidebarSessionRow(
                                entry: entry,
                                isSelected: selectedSessionID == entry.id,
                                onSelect: { onSelectSession(entry.node.id, entry.id) },
                                onClose: { onCloseSession(entry.node.id, entry.id) }
                            )
                        }
                    }

                    nodesHeader
                        .padding(.horizontal, 8)
                        .padding(.top, 14)
                        .padding(.bottom, 3)

                    ForEach(nodes) { node in
                        WorkbenchSidebarNodeRow(
                            node: node,
                            isSelected: selectedNodeID == node.id && (selectedSessionID == nil || node.sessions.isEmpty),
                            onSelectNode: { onSelectNode(node.id) },
                            onInstantNewShell: { onInstantNewShellForNode(node.id) },
                            onOpenQuickLauncher: { onQuickLaunchForNode(node.id) },
                            onOpenSFTP: { onOpenSFTPForNode(node.id) },
                            onChangeSprite: { onChangeNodeSprite(node.id, $0) },
                            onEditNode: { onEditNode(node.id) },
                            onOpenInNewWindow: { onOpenNodeInNewWindow(node.id) }
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 12)
            }

            if let orchestrationStore, orchestrationStore.entryPlacement == .sidebarBottomCollapsed {
                AirTTYPalette.Border.divider.frame(height: 1)
                OrchestrationSidebarSectionView(store: orchestrationStore)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
            }
        }
        .background(AirTTYPalette.Surface.sidebar)
    }

    // MARK: - Section Headers

    private var sessionsHeader: some View {
        HStack(spacing: 5) {
            Text("会话")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)

            if !sortedSessions.isEmpty {
                Text("\(sortedSessions.count)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }

            Spacer(minLength: 4)

            Button(action: onToggleSortMode) {
                HStack(spacing: 3) {
                    Image(systemName: sessionSortMode.symbolName)
                        .font(.system(size: 10, weight: .medium))
                    Text(verbatim: sessionSortMode.title)
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                .padding(.horizontal, 5)
                .frame(height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minHeight: 20))
            .help("当前：\(sessionSortMode.title)（点击切换为\(sessionSortMode.next.title)）")
            .accessibilityLabel("切换会话排序方式，当前\(sessionSortMode.title)")
        }
    }

    private var emptySessionsHintRow: some View {
        Button {
            onInstantNewShellForNode(selectedNodeID)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                Text("⌘T 打开终端")
                    .font(.system(size: 11.5))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 28))
        .help("在当前选中节点打开新终端 (⌘T)")
    }

    private var nodesHeader: some View {
        HStack(spacing: 5) {
            Text("节点")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)

            Spacer(minLength: 4)

            Button(action: onAddRemoteServer) {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(MonitorControlStyle(icon: true, compact: true))
            .help("添加远端节点…")
            .accessibilityLabel("添加节点")
        }
    }
}
