import SSHMonCore
import SwiftUI

/// Compact 3-entity macOS Workbench sidebar (`Bots` / `终端` / `节点`) + `44pt` bottom-left account & Settings footer.
///
/// Architectural invariants:
/// - Total resting height (~`478pt` with 3 Bots, 2 terminals, 5 nodes) fits comfortably inside a 13" MacBook viewport.
/// - Pending-approvals Inbox renders ONLY when `pendingApprovals.count > 0`; hidden at `0`.
/// - `编排与触发` (`OrchestrationSidebarSectionView`) is permanently removed from the sidebar.
/// - Bot-owned terminal sessions are excluded from `终端` unless explicitly promoted/detached.
/// - Chunky colorful `12×12` pixel sprites appear EXCLUSIVELY on `Bots` rows.
struct WorkbenchSidebarView: View {
    let bots: [WorkbenchBot]
    let ownedSessionIDs: Set<UUID>
    let globalAutonomyDefaults: GlobalAutonomyDefaults
    let nodes: [WorkbenchNodeItem]
    let pendingApprovals: [WorkbenchPendingApproval]
    let selectedBotID: UUID?
    let selectedNodeID: UUID
    let selectedSessionID: UUID?
    let meshController: MeshDaemonController
    @Binding var sessionSortMode: WorkbenchSessionSortMode
    @Binding var inboxExpanded: Bool

    let foregroundCommandForBot: (WorkbenchBot) -> String?
    let onSelectApproval: (WorkbenchPendingApproval) -> Void
    let onCreateBot: (UUID?) -> Void
    let onSelectBot: (UUID) -> Void
    let onRetryBotNow: (UUID) -> Void
    let onSwitchBotEngine: (UUID, String) -> Void
    let onChangeBotApprovalMode: (UUID, ApprovalMode?) -> Void
    let onChangeBotQuotaStrategy: (UUID, QuotaExhaustedStrategy?) -> Void
    let onChangeBotSprite: (UUID, PixelSpriteID) -> Void
    let onDetachBotSession: (UUID) -> Void
    let onRenameBot: (UUID) -> Void
    let onArchiveBot: (UUID) -> Void
    let onDeleteBot: (UUID) -> Void

    let onSelectSession: (UUID, UUID) -> Void
    let onCloseSession: (UUID, UUID) -> Void
    let onToggleSortMode: () -> Void

    let onSelectNode: (UUID) -> Void
    let onInstantNewShellForNode: (UUID) -> Void
    let onOpenSFTPForNode: (UUID) -> Void
    let onEditNode: (UUID) -> Void
    let onOpenNodeInNewWindow: (UUID) -> Void
    let onAddRemoteServer: () -> Void

    let onOpenAccount: () -> Void
    let onOpenSettings: () -> Void

    private var standaloneSessions: [WorkbenchSidebarSessionEntry] {
        WorkbenchSidebarOrdering.sortedSessions(
            from: nodes,
            excludingSessionIDs: ownedSessionIDs,
            mode: sessionSortMode
        )
    }

    private func nodeName(for id: UUID) -> String? {
        nodes.first(where: { $0.id == id })?.name
    }

    private func standaloneCount(for node: WorkbenchNodeItem) -> Int {
        node.sessions.filter { !ownedSessionIDs.contains($0.id) }.count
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

                AirTTYPalette.Border.divider.frame(height: 0.75)
            }

            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 1.5) {
                    // Section 1 — Bots
                    botsHeader
                        .padding(.horizontal, 7)
                        .padding(.top, pendingApprovals.isEmpty ? 9 : 7)
                        .padding(.bottom, 2)

                    if bots.isEmpty {
                        emptyBotsHintRow
                    } else {
                        ForEach(bots) { bot in
                            WorkbenchSidebarBotRow(
                                bot: bot,
                                isSelected: selectedBotID == bot.id,
                                machineSummary: bot.machineSummary(nodeNameResolver: nodeName(for:)),
                                activeForegroundCommand: foregroundCommandForBot(bot),
                                globalDefaults: globalAutonomyDefaults,
                                onSelect: { onSelectBot(bot.id) },
                                onRetryNow: { onRetryBotNow(bot.id) },
                                onSwitchEngine: { onSwitchBotEngine(bot.id, $0) },
                                onChangeApprovalMode: { onChangeBotApprovalMode(bot.id, $0) },
                                onChangeQuotaStrategy: { onChangeBotQuotaStrategy(bot.id, $0) },
                                onChangeSprite: { onChangeBotSprite(bot.id, $0) },
                                onDetachActiveSession: { onDetachBotSession(bot.id) },
                                onRequestRename: { onRenameBot(bot.id) },
                                onArchive: { onArchiveBot(bot.id) },
                                onDelete: { onDeleteBot(bot.id) }
                            )
                        }
                    }

                    // Section 2 — Standalone Terminals (`终端`)
                    terminalsHeader
                        .padding(.horizontal, 7)
                        .padding(.top, 12)
                        .padding(.bottom, 2)

                    if standaloneSessions.isEmpty {
                        emptyTerminalsHintRow
                    } else {
                        ForEach(standaloneSessions) { entry in
                            WorkbenchSidebarSessionRow(
                                entry: entry,
                                isSelected: selectedBotID == nil && selectedSessionID == entry.id,
                                onSelect: { onSelectSession(entry.node.id, entry.id) },
                                onClose: { onCloseSession(entry.node.id, entry.id) }
                            )
                        }
                    }

                    // Section 3 — Infrastructure Nodes (`节点`)
                    nodesHeader
                        .padding(.horizontal, 7)
                        .padding(.top, 12)
                        .padding(.bottom, 2)

                    ForEach(nodes) { node in
                        let count = standaloneCount(for: node)
                        WorkbenchSidebarNodeRow(
                            node: node,
                            standaloneSessionCount: count,
                            isSelected: selectedBotID == nil && selectedNodeID == node.id && (selectedSessionID == nil || count == 0),
                            onSelectNode: { onSelectNode(node.id) },
                            onInstantNewShell: { onInstantNewShellForNode(node.id) },
                            onDispatchBot: { onCreateBot(node.id) },
                            onOpenSFTP: { onOpenSFTPForNode(node.id) },
                            onEditNode: { onEditNode(node.id) },
                            onOpenInNewWindow: { onOpenNodeInNewWindow(node.id) }
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 10)
            }

            bottomAccountFooter
        }
        .background(AirTTYPalette.Surface.sidebar)
    }

    // MARK: - Section Headers

    private var botsHeader: some View {
        HStack(spacing: 5) {
            Text(verbatim: "Bots")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)

            if !bots.isEmpty {
                Text("\(bots.count)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }

            Spacer(minLength: 4)

            Button {
                onCreateBot(nil)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(MonitorControlStyle(icon: true, compact: true))
            .help("新建 Bot 并派发任务 (⇧⌘B)")
            .accessibilityLabel("新建 Bot")
        }
    }

    private var emptyBotsHintRow: some View {
        Button {
            onCreateBot(nil)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                Text("一句话派给 Bot (⌘K)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 28))
        .help("创建一个 Bot 并用一句话指派任务 (⇧⌘B)")
    }

    private var terminalsHeader: some View {
        HStack(spacing: 5) {
            Text("终端")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)

            if !standaloneSessions.isEmpty {
                Text("\(standaloneSessions.count)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }

            Spacer(minLength: 4)

            if standaloneSessions.count >= 2 {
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
                .accessibilityLabel("切换终端排序方式，当前\(sessionSortMode.title)")
            }
        }
    }

    private var emptyTerminalsHintRow: some View {
        Button {
            onInstantNewShellForNode(selectedNodeID)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                Text("⌘T 打开终端")
                    .font(.system(size: 11))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 26))
        .help("在当前节点打开纯终端 (⌘T)")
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

    // MARK: - Bottom-Left Footer (`44pt`: Account + Single `[⚙]` Settings Button)

    private var bottomAccountFooter: some View {
        VStack(spacing: 0) {
            AirTTYPalette.Border.divider.frame(height: 0.75)

            HStack(spacing: 4) {
                SidebarAccountFooter(
                    mesh: meshController,
                    compact: true,
                    onOpenAccount: onOpenAccount
                )
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("设置 (⌘,)")
                .accessibilityLabel("设置")
            }
            .padding(.horizontal, 6)
            .frame(height: WorkbenchLayoutMetrics.sidebarFooterHeight)
        }
    }
}
